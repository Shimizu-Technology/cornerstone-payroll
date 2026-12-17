# frozen_string_literal: true

# Emails the operations alert list (OpsAlertMail) when a company's web address
# is turned on before it opens the employee app, because DNS, hosting and
# sign-in are still set up by hand (docs/CLIENT_SUBDOMAIN_ACTIVATION.md).
# EmployeeAppSwitch::Update queues one job per turn-on, after it's saved; the
# activation's ID is also the email's idempotency key, so a retry never sends
# a second one. Never sent for demo companies.
class NewWebAddressAlertJob < ApplicationJob
  self.rls_mode = :company

  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  # Called once the switch is saved: a queue that's down is reported, never raised.
  def self.enqueue_for(activation)
    perform_later(activation.company_id, activation.id)
  rescue StandardError => error
    Rails.logger.error("[NewWebAddressAlertJob] Couldn't queue the alert for company #{activation.company_id}: #{error.class}")
    Rails.error.report(error, handled: true, severity: :error, context: { job_class: name })
  end

  # checked_at is set only on a retry.
  def perform(company_id, activation_id, checked_at = nil)
    company = Company.find_by(id: company_id)
    return unless company&.live_payroll?

    # Turned off again, or the company closed, before this ran: nothing to set up.
    activation = EmployeeAppActivation.open.find_by(id: activation_id, company_id: company_id, part: EmployeeAppSwitch::SUBDOMAIN)
    return unless activation && EmployeeLinks::AppUrl.address_ready(company) == false

    # A retry says the same time: the same idempotency key needs the same text.
    checked_at ||= Time.current
    self.arguments = [ company_id, activation_id, checked_at ]

    recipients = OpsAlertMail.recipients
    from = OpsAlertMail.from_email
    if recipients.empty? || from.empty? || !StagingMailTransport.available?
      return Rails.logger.warn("[NewWebAddressAlertJob] Operations alerts aren't set up; no email for company #{company_id}")
    end

    StagingMailTransport.deliver({ from: from, to: recipients, **message(company, activation, checked_at) },
      options: { idempotency_key: "new-web-address-#{activation.id}" })
  end

  private

  def message(company, activation, checked_at)
    name = plain(company.name)
    host = TenantSubdomainRegistry.tenant_host(company.subdomain_slug)
    {
      subject: "Web address to check: #{name}".truncate(160),
      text: <<~TEXT
        A company's web address was turned on at #{guam_time(activation.activated_at)}.
        It wasn't responding when we checked at #{guam_time(checked_at)}.

        Company: #{name}
        Address: #{host}
        Turned on by: #{plain(activation.activated_by&.name).presence || "Unknown"}

        Before setting it up, check that it's still turned on and still not responding.

        Employee app invites and sign-up codes for this company wait until the address is live.
        The setup steps are in docs/CLIENT_SUBDOMAIN_ACTIVATION.md.
      TEXT
    }
  end

  def guam_time(time) = time.in_time_zone(PayrollBusinessClock::TIME_ZONE).strftime("%b %-d, %Y %-I:%M %p Guam time")

  def plain(value) = value.to_s.gsub(/[[:cntrl:]]+/, " ").squish
end
