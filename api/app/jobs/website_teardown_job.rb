# frozen_string_literal: true

# Tears a Website down after its publishing switch turns off, its Website
# entitlement is revoked, or an admin removes a custom domain (#989). See
# WebsiteTeardownService. Fails closed while the isolated Website runtime
# isn't ready, and retries host failures; every attempt is audited.
class WebsiteTeardownJob < ApplicationJob
  queue_as :default

  retry_on RlsDatabase::IsolatedRuntimeNotReadyError, WebsitePublisher::Transient, wait: :polynomially_longer, attempts: 8
  retry_on WebsitePublisher::NotConfigured, WebsitePublisher::DeployFailed, wait: 10.minutes, attempts: 3

  # A company switch hook passes only the company ID; its organization is
  # read here, in the company's own scope.
  def perform(organization_id, company_id, trigger, requested_by_id = nil, tenant_domain_id = nil)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    organization_id ||= TenantScope.with_company(company_id) { Company.where(id: company_id).pick(:organization_id) } if company_id
    return :skipped unless organization_id

    if tenant_domain_id
      WebsiteTeardownService.teardown_domain!(
        organization_id: organization_id, company_id: company_id, tenant_domain_id: tenant_domain_id, requested_by_id: requested_by_id
      )
    else
      WebsiteTeardownService.teardown_site!(
        organization_id: organization_id, company_id: company_id, trigger: trigger, requested_by_id: requested_by_id
      )
    end
  end
end
