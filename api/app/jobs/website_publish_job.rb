# frozen_string_literal: true

# Deploys one Website release to the static host (#989). Only an admin's
# Publish queues it, never a code push. Fails closed while the isolated
# Website runtime isn't ready or writes are paused, and retries; a release
# that still can't deploy after its retries is marked failed.
class WebsitePublishJob < ApplicationJob
  queue_as :default

  retry_on RlsDatabase::IsolatedRuntimeNotReadyError, WebsiteReleaseService::MaintenanceActive, WebsitePublisher::Transient,
    wait: :polynomially_longer, attempts: 5 do |job, error|
    job.mark_failed(error)
  end

  def perform(release_id, organization_id, company_id, requested_by_id = nil)
    WebsiteReleaseService.deploy!(
      release_id: release_id, organization_id: organization_id, company_id: company_id, requested_by_id: requested_by_id
    )
  end

  def self.give_up_reason(error)
    case error
    when WebsiteReleaseService::MaintenanceActive then "Writes stayed paused for maintenance through every retry"
    when RlsDatabase::IsolatedRuntimeNotReadyError then "Website data isolation wasn't ready through every retry"
    else "The static host didn't accept the deploy after several tries"
    end
  end

  def mark_failed(error)
    release_id, organization_id, company_id, requested_by_id = arguments
    PayrollTelemetry.log(:error, "website_publish_gave_up", release_id: release_id, error_class: error.class.name)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    WebsiteReleaseService.in_system_scope(release_id, { organization_id: organization_id, company_id: company_id, requested_by_id: requested_by_id },
      "Mark a Website release failed after retries") do |release, site|
      WebsiteReleaseService.fail_release!(release, site, self.class.give_up_reason(error), requested_by_id)
    end
  rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => failure
    PayrollTelemetry.log(:error, "website_publish_mark_failed_error", release_id: release_id, error_class: failure.class.name)
  end
end
