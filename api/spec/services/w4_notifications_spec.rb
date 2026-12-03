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
    PortalNotifications::Email.new(audience: event.audience, delivery_mode: "immediate", events: [ event ]).text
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
    end

    travel_to(Time.iso8601("2027-02-09T07:00:00+10:00")) do
      2.times { RemindW4ExemptRenewalsJob.perform_now }
      expect(PortalNotificationEvent.where(subject: employee, event_type: "w4_renewal_reminder").count).to eq(2)
    end

    travel_to(Time.iso8601("2027-02-17T07:00:00+10:00")) do
      LapseExpiredW4ExemptionsJob.perform_now
      employee_notice = PortalNotificationEvent.find_by!(subject: employee, event_type: "w4_lapsed")
      expect(email(employee_notice)).to include("Withholding started on Feb 17, 2027")
      expect(PortalNotificationEvent.where(subject: employee, event_type: %w[w4_lapsed_client w4_lapsed_staff]).count).to eq(2)
    end

    PortalNotificationEvent.where(subject: employee).find_each do |event|
      expect(email(event)).not_to include("900-70-0421", "Single", "$")
    end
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
