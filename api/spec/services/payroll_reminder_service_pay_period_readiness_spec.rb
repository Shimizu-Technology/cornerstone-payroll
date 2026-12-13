# frozen_string_literal: true

require "rails_helper"

# "Next pay period not ready" reminders: one email per period once a period
# that is not ready has its cutoff inside PayPeriodReadiness::Check::LEAD_TIME.
RSpec.describe PayrollReminderService do
  include_context "pay period readiness fixture"

  let!(:config) do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "payroll-team@example.com" ],
      days_before_due: 1, send_overdue_alerts: false)
  end
  let(:sent) { [] }

  before do
    ensure_verified_test_tax_years(2026)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
    allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return(nil)
    allow(ENV).to receive(:fetch).with("FRONTEND_URL").and_return("https://app.test.com")
    allow(Resend::Emails).to receive(:send) { |payload, **options| sent << payload.merge(options) }
  end

  def run_at(time)
    travel_to(time) { described_class.run_all! }
  end

  def cutoff_emails
    sent.select { |email| email[:subject].start_with?("Next pay period") }
  end

  it "sends one reminder per period once the cutoff is inside the lead window" do
    run_at(guam.local(2026, 12, 1, 8))
    expect(cutoff_emails).to be_empty

    run_at(guam.local(2026, 12, 3, 8))
    email = cutoff_emails.sole
    expect(email[:subject]).to eq("Next pay period not ready for Coral Reef Cleaning: cutoff Dec 7")
    expect(email[:html]).to include("has no pay run yet", "publish its cutoff to AIRE time tracking", "December 7, 2026 at 5:00 PM Guam time",
      "https://app.test.com/companies/#{company.id}/pay-runs")
    expect(PayrollReminderLog.where(reminder_type: "pay_period_not_ready").sole).to have_attributes(
      company_id: company.id, pay_period_id: nil, expected_pay_date: Date.new(2026, 12, 15),
      cycle_start_date: Date.new(2026, 11, 16), cycle_end_date: Date.new(2026, 11, 30)
    )

    second_half_run
    run_at(guam.local(2026, 12, 4, 8))
    run_at(guam.local(2026, 12, 8, 8))
    expect(cutoff_emails.size).to eq(1)
  end

  it "says the cutoff was missed and names the recovery when that is the first notice" do
    run = second_half_run
    run_at(guam.local(2026, 12, 8, 8))

    email = cutoff_emails.sole
    expect(email[:subject]).to eq("Next pay period missed its time cutoff for Coral Reef Cleaning")
    expect(email[:html]).to include("Lock without a published period", "import the finalized batch",
      "https://app.test.com/companies/#{company.id}/pay-runs/#{run.id}")
  end

  it "reminds a native timekeeping client to create the pay period" do
    allow(PayPeriodReadiness::NativeTimekeeping).to receive(:applies?).and_return(true)
    source.update_columns(active: false)
    run_at(guam.local(2026, 12, 3, 8))

    expect(cutoff_emails.sole[:html]).to include("has no pay run yet", "Timekeeping can apply the cutoff and remind workers")
  end

  it "sends nothing for a published period or a client without time tracking" do
    publish!(second_half_run)
    run_at(guam.local(2026, 12, 3, 8))
    expect(cutoff_emails).to be_empty

    other = create(:company, organization: org)
    create(:payroll_reminder_config, company: other, enabled: true, recipients: [ "other@example.com" ], days_before_due: 1)
    run_at(guam.local(2026, 12, 3, 8))
    expect(cutoff_emails).to be_empty
  end
end
