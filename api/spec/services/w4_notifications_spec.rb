# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W-4 renewal and lapse notifications" do
  include ActiveSupport::Testing::TimeHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company, subdomain_slug: "form-renewal-test") }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "org_admin", clerk_id: "clerk_w45_reminders") }
  let!(:employee) do
    create(:employee, company: company, first_name: "Example", last_name: "Alder", hire_date: "2026-01-01",
      ssn_encrypted: "900-70-0421", email: "example.alder@example.test", email_verified_at: Time.utc(2026, 1, 1))
  end

  def email(event)
    rendered(event).text
  end

  def rendered(event)
    PortalNotifications::Email.new(audience: event.audience, delivery_mode: "immediate", events: [ event ])
  end

  it "deduplicates the January and one-week reminders and records the lapse with no tax values or identifiers" do
    travel_to(Time.iso8601("2027-01-04T07:00:00+10:00")) do
      enable_w4_review!(company, actor)
      employee.employee_w4_elections.create!(company: company, source: "paper",
        effective_on: "2026-02-01", w4_signed_on: "2026-01-31", received_on: "2026-01-31",
        withholding_exempt: true, exempt_tax_year: 2026, filing_status: "single", reason: "Synthetic exemption")
      2.times { RemindW4ExemptRenewalsJob.perform_now }
      expect(PortalNotificationEvent.where(subject: employee).pluck(:event_type)).to contain_exactly(
        "w4_renewal_reminder", "w4_renewal_client", "w4_renewal_staff"
      )
      # States the real deadline (Feb 15, 2027 is a holiday, so the IRS date is Feb 16) and what happens,
      # without telling the employee to claim exemption again.
      reminder = rendered(PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_renewal_reminder"))
      expect(reminder.subject).to include("Form W-4 exemption ending")
      expect(reminder.text).to include(
        "Your exemption from withholding ends after Feb 16, 2027. If your employer does not receive a new Form W-4 " \
        "by Feb 16, 2027, income tax withholding will be figured with the standard calculation, and the amount depends on your pay."
      )
      expect(reminder.text).not_to include("Renew your", "renew your exemption", "withholding will start")
    end

    travel_to(Time.iso8601("2027-02-09T07:00:00+10:00")) do
      2.times { RemindW4ExemptRenewalsJob.perform_now }
      expect(PortalNotificationEvent.where(subject: employee, event_type: "w4_renewal_reminder").count).to eq(2)
    end

    travel_to(Time.iso8601("2027-02-17T07:00:00+10:00")) do
      LapseExpiredW4ExemptionsJob.perform_now
      employee_notice = PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_lapsed")
      lapsed = rendered(employee_notice)
      expect(lapsed.subject).to include("Form W-4 exemption ended")
      expect(lapsed.text).to include("Your exemption from withholding ended. Starting Feb 17, 2027, income tax withholding is figured with the standard calculation, " \
        "and the amount depends on your pay.")
      expect(lapsed.text).not_to include("renewal missed", "because no new Form W-4 arrived")
      expect(PortalNotificationEvent.where(subject: employee, event_type: %w[w4_lapsed_client w4_lapsed_staff]).count).to eq(2)
    end

    PortalNotificationEvent.where(subject: employee).find_each do |event|
      expect(email(event)).not_to include("900-70-0421", "Single", "$")
    end

    # Without a date in the event, both emails fall back to the same neutral wording.
    undated_reminder = PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_renewal_reminder")
    undated_reminder.metadata = undated_reminder.metadata.except("deadline")
    expect(rendered(undated_reminder).subject).to include("Form W-4 exemption ending")
    expect(email(undated_reminder)).to include(
      "Your exemption from withholding is ending. If your employer does not receive a new Form W-4 by the deadline, " \
      "income tax withholding will be figured with the standard calculation, and the amount depends on your pay."
    )
    undated_lapse = PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_lapsed")
    undated_lapse.metadata = undated_lapse.metadata.except("effective_on")
    expect(rendered(undated_lapse).subject).to include("Form W-4 exemption ended")
    expect(email(undated_lapse)).to include(
      "Your exemption from withholding ended. Income tax withholding is now figured with the standard calculation, " \
      "and the amount depends on your pay."
    )
  end
  it "catches up missed reminder runs without repeating the employee reminder" do
    travel_to(Time.iso8601("2027-01-04T07:00:00+10:00")) do
      enable_w4_review!(company, actor)
      employee.employee_w4_elections.create!(company: company, source: "paper",
        effective_on: "2026-02-01", w4_signed_on: "2026-01-31", received_on: "2026-01-31",
        withholding_exempt: true, exempt_tax_year: 2026, filing_status: "single", reason: "Synthetic exemption")
    end

    travel_to(Time.iso8601("2027-02-10T07:00:00+10:00")) do
      2.times { RemindW4ExemptRenewalsJob.perform_now }
      events = PortalNotificationEvent.where(subject: employee)
      expect(events.pluck(:event_type)).to contain_exactly("w4_renewal_reminder", "w4_renewal_client", "w4_renewal_staff")
      expect(events.find_by!(event_type: "w4_renewal_reminder").dedupe_key).to end_with(":2026:week_before")
    end
  end

  it "allows a verified accountless recipient and suppresses delivery after employee app access is revoked" do
    enable_w4_review!(company, actor)
    allow(PortalNotifications::Email).to receive(:employee_portal_url).and_return("https://form-renewal.example.test")
    election = employee.employee_w4_elections.create!(company: company, source: "system_exempt_lapse",
      reason: "Synthetic test lapse", filing_status: "single", effective_on: PayrollBusinessClock.today)
    PortalNotifications.w4_lapsed!(employee, election)
    event = PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_lapsed")
    delivery = event.deliveries.sole
    expect(delivery.recipient_email).to eq(employee.email)

    user = create(:user, company: company, organization: company.organization, role: :portal_employee)
    link = EmployeeAccountLink.create!(company: company, employee: employee, user: user, status: "active")
    expect(PortalNotifications::Recipients.revocation_reason(delivery)).to be_nil
    link.update!(status: "revoked")
    expect(PortalNotifications::Recipients.revocation_reason(delivery)).to eq("access_revoked")
  end
end
