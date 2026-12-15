# frozen_string_literal: true

# Emails a site's office that a public Website form arrived (#988), without
# any of the visitor's details. Enters its own Website and Payroll scopes.
class WebsiteFormSubmissionAlertJob < ApplicationJob
  # Network trouble reaching the mail service. Each attempt rechecks that the
  # submission is still new and not purged before sending.
  TRANSIENT_DELIVERY_ERRORS = [
    Resend::Error, Timeout::Error, Net::OpenTimeout, Net::ReadTimeout, SocketError, EOFError,
    Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, OpenSSL::SSL::SSLError
  ].freeze

  queue_as :default
  # Fails closed while the isolated Website runtime isn't ready, and tries again later.
  retry_on RlsDatabase::IsolatedRuntimeNotReadyError, wait: :polynomially_longer, attempts: 5
  retry_on(*TRANSIENT_DELIVERY_ERRORS, wait: :polynomially_longer, attempts: 3)

  def perform(organization_id, company_id, tenant_site_id, reference_uuid)
    WebsiteNotifications::SubmissionAlert.deliver(
      organization_id: organization_id,
      company_id: company_id,
      tenant_site_id: tenant_site_id,
      reference_uuid: reference_uuid
    )
  end
end
