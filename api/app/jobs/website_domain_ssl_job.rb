# frozen_string_literal: true

# Waits for the static host to issue a custom domain's certificate (#989),
# checking every few minutes until it's issued, fails, or the claim expires.
# See WebsiteDomainVerifier.poll_ssl!. Fails closed while the isolated
# Website runtime isn't ready.
class WebsiteDomainSslJob < ApplicationJob
  MAX_CHECKS = (WebsiteDomainVerifier::SSL_CLAIM_WINDOW / WebsiteDomainVerifier::SSL_POLL_INTERVAL).ceil + 1

  queue_as :default

  retry_on RlsDatabase::IsolatedRuntimeNotReadyError, WebsitePublisher::Transient, wait: :polynomially_longer, attempts: 5

  def perform(tenant_domain_id, organization_id, company_id, check = 1)
    status = WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: tenant_domain_id, organization_id: organization_id, company_id: company_id)
    return status unless status == :pending && check < MAX_CHECKS

    self.class.set(wait: WebsiteDomainVerifier::SSL_POLL_INTERVAL).perform_later(tenant_domain_id, organization_id, company_id, check + 1)
    status
  end
end
