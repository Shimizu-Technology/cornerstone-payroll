# frozen_string_literal: true

require "rails_helper"

# C-01 cycle reminders. Next expected cycle: Nov 29 - Dec 12, 2026, paid
# Dec 18 (six days after period end, like the last committed run). Files due
# Mon Dec 14 (4 days before), Approve by Wed Dec 16 (2 days before). With
# days_before_due 3 the files reminder opens Dec 11 and the approval one Dec 13.
RSpec.describe PayrollReminderService do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Test Corp", pay_frequency: "biweekly") }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  # A firm staff login, so the address gets the full email.
  let!(:boss) { create(:user, company: company, organization: company.organization, role: "admin", email: "boss@test.com") }
  let!(:config) do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "boss@test.com" ],
      days_before_due: 3, send_overdue_alerts: true)
  end
  let!(:last_run) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
      pay_date: Date.new(2026, 12, 4), status: "committed")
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

  # 08:00 in Guam on the given date.
  def run_on(date)
    travel_to(Time.find_zone!("Pacific/Guam").local(date.year, date.month, date.day, 8)) { described_class.run_all! }
  end

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: actor)
  end

  # "approval_due" reads the per-run approval reminder (client_approval_due).
  def logs(type)
    types = Array(type).map { |name| name == "approval_due" ? described_class::APPROVAL_TYPE : name }
    PayrollReminderLog.where(company: company, reminder_type: types).order(:id)
  end

  # Staff approved the run and shared it: the payroll waits on the client.
  def send_to_client!(period)
    company.update!(client_payroll_approval_required: true)
    period.update!(status: "approved")
    PayrollReviewPackage.create!(company: company, pay_period: period, revision: 1, schema_version: "v1",
      calculation_checksum: PayrollReview::CalculationSnapshot.new(pay_period: period).call.fetch(:checksum), generated_at: Time.current, status: "pending",
      published_at: Time.current, sent_for_client_approval_at: Time.current)
  end

  context "when payroll.firm_ops is off" do
    it "keeps the legacy create_payroll and upcoming reminders and never sends cycle reminders" do
      run_on(Date.new(2026, 12, 15))
      expect(logs("create_payroll").sole).to have_attributes(expected_pay_date: Date.new(2026, 12, 18), pay_period_id: nil,
        cycle_start_date: nil, cycle_end_date: nil, scheduled_pay_date: nil)

      period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      run_on(Date.new(2026, 12, 16))
      expect(logs("upcoming").sole).to have_attributes(pay_period_id: period.id, scheduled_pay_date: nil)
      expect(logs(%w[files_due approval_due])).to be_empty
    end
  end

  context "when payroll.firm_ops is on" do
    before { turn_on_firm_ops! }

    it "replaces create_payroll and upcoming with one files_due and one approval_due per cycle" do
      run_on(Date.new(2026, 12, 10))
      expect(PayrollReminderLog.where(company: company)).to be_empty

      run_on(Date.new(2026, 12, 11))
      files_due = logs("files_due").sole
      expect(files_due).to have_attributes(pay_period_id: nil, expected_pay_date: nil, cycle_start_date: Date.new(2026, 11, 29),
        cycle_end_date: Date.new(2026, 12, 12), scheduled_pay_date: Date.new(2026, 12, 18), delivered_recipients: [ "boss@test.com" ])
      expect(sent.last[:subject]).to eq("📁 Payroll files due Dec 14 for Test Corp")
      expect(sent.last[:html]).to include("Files due:", "December 14, 2026", "Approve by:", "December 16, 2026",
        "not tax deposit due dates")

      # The pay period is created after the files reminder went out.
      period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").count).to eq(1)
      # Approve by waits until the payroll is sent to the client.
      expect(logs("approval_due")).to be_empty
      send_to_client!(period)
      run_on(Date.new(2026, 12, 13))
      approval_due = logs("approval_due").sole
      expect(approval_due).to have_attributes(reminded_pay_period_id: period.id, expected_pay_date: nil, scheduled_pay_date: Date.new(2026, 12, 18))

      # Editing the payday never re-sends, and the logs keep the send-time
      # payday. The edit also changes the shared payroll, so the client can't
      # approve it until staff share it again: no Approve by for the new date.
      period.update!(pay_date: Date.new(2026, 12, 17))
      run_on(Date.new(2026, 12, 14))
      run_on(Date.new(2026, 12, 15))
      expect(logs(%w[files_due approval_due]).count).to eq(2)
      expect(logs(%w[files_due approval_due]).pluck(:scheduled_pay_date).uniq).to eq([ Date.new(2026, 12, 18) ])
      expect(logs(%w[create_payroll upcoming])).to be_empty
      expect(sent.size).to eq(2)
    end

    it "uses the same idempotency key before and after the pay period exists" do
      run_on(Date.new(2026, 12, 11))
      key = sent.last[:options][:idempotency_key]
      expect(key).to eq(described_class.idempotency_key(company_id: company.id, config_id: config.id, pay_period_id: nil,
        reminder_type: "files_due", reminder_date: "2026-11-29_2026-12-12", recipient: "boss@test.com"))
    end

    it "sends to two distinct cycles that share a payday" do
      first = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 5),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      second = create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "calculated")

      run_on(Date.new(2026, 12, 11))
      run_on(Date.new(2026, 12, 12))

      expect(logs("files_due").pluck(:pay_period_id)).to contain_exactly(first.id, second.id)
      expect(logs("files_due").pluck(:expected_pay_date).uniq).to eq([ nil ])
      expect(logs("files_due").pluck(:scheduled_pay_date).uniq).to eq([ Date.new(2026, 12, 18) ])
    end

    it "uses per-period overrides from the submission period" do
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), source: "pay_period", files_due_on: Date.new(2026, 12, 17), approval_due_on: Date.new(2026, 12, 17))

      run_on(Date.new(2026, 12, 13))
      expect(logs(%w[files_due approval_due])).to be_empty
      run_on(Date.new(2026, 12, 14))
      expect(logs(%w[files_due approval_due]).pluck(:reminder_type)).to contain_exactly("files_due")
      send_to_client!(PayPeriod.find_by!(company: company, start_date: Date.new(2026, 11, 29)))
      run_on(Date.new(2026, 12, 14))
      expect(logs(%w[files_due approval_due]).pluck(:reminder_type)).to contain_exactly("files_due", described_class::APPROVAL_TYPE)
    end

    it "skips a missed deadline and committed cycles" do
      run_on(Date.new(2026, 12, 15))
      expect(logs("files_due")).to be_empty
      # No pay period yet, so nothing waits on the client's approval.
      expect(logs("approval_due")).to be_empty

      create(:pay_period, company: company, start_date: Date.new(2026, 12, 13), end_date: Date.new(2026, 12, 26),
        pay_date: Date.new(2027, 1, 1), status: "committed")
      run_on(Date.new(2026, 12, 28))
      expect(logs("files_due").count).to eq(0)
    end

    it "keeps overdue alerts deduplicated per pay period" do
      first = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      correction = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft", correction_status: "correction", source_pay_period: last_run)

      run_on(Date.new(2026, 12, 21))
      run_on(Date.new(2026, 12, 22))

      expect(logs("overdue").pluck(:pay_period_id)).to contain_exactly(first.id, correction.id)
      expect(logs("overdue").pluck(:cycle_start_date, :scheduled_pay_date).uniq).to eq([ [ nil, nil ] ])
    end
  end

  describe "cycle uniqueness in the database" do
    def cycle_log(**attrs)
      PayrollReminderLog.new({ company: company, reminder_type: "files_due", cycle_start_date: Date.new(2026, 11, 29),
        cycle_end_date: Date.new(2026, 12, 12), scheduled_pay_date: Date.new(2026, 12, 18), recipients_snapshot: [],
        sent_at: Time.current }.merge(attrs))
    end

    it "allows distinct cycles sharing a payday and rejects a second log for the same cycle with or without a pay period" do
      cycle_log.save!
      cycle_log(cycle_start_date: Date.new(2026, 11, 15), cycle_end_date: Date.new(2026, 11, 28)).save!
      cycle_log(reminder_type: "approval_due").save!

      period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      expect { cycle_log(pay_period: period).save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(cycle_log(pay_period: period)).not_to be_valid
      expect(cycle_log(expected_pay_date: Date.new(2026, 12, 18))).not_to be_valid
    end
  end

  describe "schedule-backed expected cycle and edited period dates" do
    it "uses CompanyPaySchedule via PayrollSubmissions::Catalog for pre-period cycles and skips already-sent periods after date edits" do
      turn_on_firm_ops!
      company.update!(pay_frequency: "semimonthly")
      create(:company_pay_schedule, company: company, frequency: "semimonthly", period_rule: "semimonthly",
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 7,
        effective_on: Date.new(2026, 1, 1), confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
        notes: "Confirmed semimonthly schedule")

      # For Oct 1-15, 2026 with a 7-day payday offset, payday is Thu Oct 22; files due Fri Oct 16, approval due Tue Oct 20.
      # On Fri Oct 16 (the files due day, before any pay period exists), files_due sends using the schedule's exact
      # semimonthly cycle.
      run_on(Date.new(2026, 10, 16))
      pre_log = logs("files_due").sole
      expect(pre_log).to have_attributes(
        cycle_start_date: Date.new(2026, 10, 1),
        cycle_end_date: Date.new(2026, 10, 15),
        scheduled_pay_date: Date.new(2026, 10, 22)
      )

      # If a draft period already had a reminder logged and its start/end dates are edited,
      # re-running reminders skips cleanly via already_sent_for_period? without logging errors.
      draft = create(:pay_period, company: company, start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31),
        pay_date: Date.new(2026, 11, 6), status: "draft")
      PayrollReminderLog.create!(company: company, pay_period: draft, reminder_type: "files_due",
        cycle_start_date: Date.new(2026, 10, 16), cycle_end_date: Date.new(2026, 10, 31),
        scheduled_pay_date: Date.new(2026, 11, 6), recipients_snapshot: [ "boss@test.com" ], sent_at: Time.current)
      draft.update!(start_date: Date.new(2026, 10, 17))

      expect(Rails.logger).not_to receive(:error)
      run_on(Date.new(2026, 11, 2))
      expect(PayrollReminderLog.where(company: company, pay_period: draft, reminder_type: "files_due").count).to eq(1)
    end

    it "falls back to last-period payday heuristic when schedule uses manual paydays" do
      turn_on_firm_ops!
      create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "biweekly",
        period_start_weekday: 0, period_anchor_date: Date.new(2026, 11, 1),
        pay_date_rule: "manual", effective_on: Date.new(2026, 11, 1),
        confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
        notes: "Manual payday schedule")
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
        pay_date: Date.new(2026, 12, 4), status: "committed")

      # Next cycle inferred from last committed run is Nov 29 - Dec 12 paid Dec 18 -> files due Mon Dec 14.
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").sole).to have_attributes(
        cycle_start_date: Date.new(2026, 11, 29),
        cycle_end_date: Date.new(2026, 12, 12),
        scheduled_pay_date: Date.new(2026, 12, 18)
      )
    end

    it "finds unanchored weekly cycles with a 31-day payday exception beyond Catalog's 4-week history" do
      turn_on_firm_ops!
      super_admin = create(:user, company: company, organization: company.organization, role: "super_admin")
      company.update!(pay_frequency: "weekly")
      create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly",
        period_start_weekday: 1, period_anchor_date: nil,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 31,
        payday_exception_reason: "Approved 31-day payroll funding window",
        client_files_due_days_before_payday: 0, client_approval_due_days_before_payday: 0,
        effective_on: Date.new(2026, 11, 2), confirmation_status: "confirmed", confirmed_by: super_admin, confirmed_at: Time.current,
        notes: "Weekly with 31-day exception")

      # Nov 2 - Nov 8, 2026 pays Dec 9; with 0-day offsets and days_before_due=1, reminders fire on Dec 8.
      run_on(Date.new(2026, 12, 8))
      expect(logs("files_due").sole).to have_attributes(
        cycle_start_date: Date.new(2026, 11, 2),
        cycle_end_date: Date.new(2026, 11, 8),
        scheduled_pay_date: Date.new(2026, 12, 9)
      )
    end
  end
end
