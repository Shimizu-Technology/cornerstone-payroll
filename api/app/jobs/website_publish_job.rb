# frozen_string_literal: true

# Deploys one Website release to the static host (#989). Only an admin's
# Publish queues it, never a code push. It makes one attempt and never
# retries on its own (#1332): every host deploy spends shared credits, and a
# deploy the host accepted may still go live. Whatever stops the publish
# (writes paused, a host failure, an unexpected error) marks the release
# failed with the reason, and publishing again is the admin's call. While
# the isolated runtime isn't ready nothing can be written, so the release
# stays building until request_publish! expires it.
class WebsitePublishJob < ApplicationJob
  queue_as :default
  # A second job for the same release, queued while one runs, is dropped.
  # WebsiteReleaseService.deploy!'s claim covers every other way in.
  limits_concurrency to: 1, key: ->(release_id, *) { "website-publish:#{release_id}" }, duration: 10.minutes, on_conflict: :discard

  EXPECTED_STOPS = [ RlsDatabase::IsolatedRuntimeNotReadyError, WebsiteReleaseService::MaintenanceActive, WebsitePublisher::Error ].freeze

  def perform(release_id, organization_id, company_id, requested_by_id = nil)
    WebsiteReleaseService.deploy!(
      release_id: release_id, organization_id: organization_id, company_id: company_id, requested_by_id: requested_by_id
    )
  rescue StandardError => error
    mark_failed(error)
    # An unexpected error still reaches the queue's failed list; nothing
    # retries it.
    raise unless EXPECTED_STOPS.any? { |stop| error.is_a?(stop) }
  end

  def self.failure_reason(error)
    case error
    when WebsiteReleaseService::MaintenanceActive
      "Writes were paused for maintenance, so nothing was sent to the static host. Publish again once maintenance ends"
    when RlsDatabase::IsolatedRuntimeNotReadyError
      "Website data isolation wasn't ready, so nothing was sent to the static host. Publish again once it's ready"
    when WebsitePublisher::Error then error.message
    else "The publish stopped unexpectedly (#{error.class.name}). Check the static host before publishing again"
    end
  end

  # Marks a still-building release failed. A release the run already
  # finished (live, failed, or superseded) is left alone.
  def mark_failed(error)
    release_id, organization_id, company_id, requested_by_id = arguments
    PayrollTelemetry.log(:error, "website_publish_stopped", release_id: release_id, error_class: error.class.name)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    WebsiteReleaseService.in_system_scope(release_id, { organization_id: organization_id, company_id: company_id, requested_by_id: requested_by_id },
      "Mark a Website release failed") do |release, site|
      WebsiteReleaseService.fail_release!(release, site, self.class.failure_reason(error), requested_by_id)
    end
  rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => failure
    PayrollTelemetry.log(:error, "website_publish_mark_failed_error", release_id: release_id, error_class: failure.class.name)
  end
end
