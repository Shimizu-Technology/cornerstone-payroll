# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PayrollReminderService with semimonthly_nth_weekdays" do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Synthetic Island Supply", pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin") }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
    allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return(nil)
    allow(ENV).to receive(:fetch).with("FRONTEND_URL").and_return("https://app.test.com")

    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic 2nd & 4th Wednesday",
      effective_on: Date.new(2026, 1, 1)
    )

    create(:payroll_reminder_config, company: company, enabled: true,
      recipients: [ "office@synthetic.example" ], days_before_due: 3, send_overdue_alerts: false)
  end

  it "computes the 21-day next cycle from the nth-weekday schedule in check_create_payroll when firm_ops is off" do
    # Last committed run ended Apr 22 (4th Wed of Apr). Apr has a 5th Wed (Apr 29),
    # so the next cycle is Apr 23..May 13 (paid May 13), NOT Apr 23..Apr 30.
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 4, 9), end_date: Date.new(2026, 4, 22), pay_date: Date.new(2026, 4, 22))

    sent = []
    allow(Resend::Emails).to receive(:send) { |payload| sent << payload }

    # On Apr 28 (would have triggered 1st-15th/16th-EOM Apr 30 reminder under old fallback): must NOT fire yet
    travel_to(Time.utc(2026, 4, 28, 12)) { PayrollReminderService.run_all! }
    expect(sent).to be_empty

    # On May 10 (3 days before May 13 payday): fires with exact Apr 23..May 13 dates
    travel_to(Time.utc(2026, 5, 10, 12)) { PayrollReminderService.run_all! }
    expect(sent.size).to eq(1)
    expect(sent.first[:html]).to include("04/23/2026 – 05/13/2026", "May 13, 2026")
    expect(PayrollReminderLog.find_by!(company_id: company.id, reminder_type: "create_payroll").expected_pay_date)
      .to eq(Date.new(2026, 5, 13))
  end

  it "derives expected_firm_cycles from the nth-weekday schedule when firm_ops is on" do
    ModuleSwitch.turn_on!(company, ModuleSwitch::FIRM_OPS_KEY, actor: actor, expected_id: nil)
    sent = []
    allow(Resend::Emails).to receive(:send) { |payload| sent << payload }

    # Next cycle is Apr 23..May 13, 2026 (pay_date May 13).
    # With lag 0, files_due clamps to May 13; on May 11 (within 3 days of due_on) the files reminder fires.
    # Approve by waits for a payroll sent to the client, so none goes before the pay period exists.
    travel_to(Time.utc(2026, 5, 11, 12)) { PayrollReminderService.run_all! }

    logs = PayrollReminderLog.where(company_id: company.id, cycle_start_date: Date.new(2026, 4, 23),
      cycle_end_date: Date.new(2026, 5, 13))
    expect(logs.pluck(:reminder_type)).to match_array(%w[files_due])
    expect(logs.pluck(:scheduled_pay_date).uniq).to eq([ Date.new(2026, 5, 13) ])
  end
end
