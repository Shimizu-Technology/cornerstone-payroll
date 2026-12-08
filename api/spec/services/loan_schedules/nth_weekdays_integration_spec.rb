# frozen_string_literal: true

require "rails_helper"

# docs/payroll/PAY_SCHEDULE_NTH_WEEKDAYS.md §6.2:
# Loan-schedule and prior-provider history integration for a synthetic company
# paid on the 2nd & 4th Wednesday of each month (lag 0, 2026-2027).
RSpec.describe "Loan schedules with semimonthly_nth_weekdays and prior-provider history" do
  before { ensure_verified_test_tax_years(2026) }

  let(:company) { create(:company, name: "Synthetic Mariana Logistics", pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin", name: "Synthetic Admin") }
  let(:employee) { sample_employee!(company, "Malia") }

  def d(value) = Date.iso8601(value)

  def choose_payday!(rule: "next_business_day", calendar: "fed_and_guam")
    attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: d("2020-01-01"))
    attributes[:options] = attributes.fetch(:options).merge("payday" => { "non_business_day_rule" => rule, "calendar" => calendar })
    ClientOperatingProfile.create!(attributes)
  end

  def confirm_nth_schedule!(effective_on:, weekday: 3, first: 2, second: 4, offset: 0, ends_on: nil, **extra)
    create(:company_pay_schedule,
      company: company,
      confirmed_by: actor,
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: weekday,
      semimonthly_first_ordinal: first,
      semimonthly_second_ordinal: second,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: offset,
      effective_on: d(effective_on),
      ends_on: ends_on && d(ends_on),
      **extra)
  end

  # Synthetic 2026 prior-provider history: Jan 14 through Oct 28 (with an
  # off-grid Oct 7 run), missing November, and a Dec 9 calculated run.
  def seed_prior_provider_calculated_history!
    [
      %w[2025-12-25 2026-01-14 2026-01-14],
      %w[2026-01-15 2026-01-28 2026-01-28],
      %w[2026-01-29 2026-02-11 2026-02-11],
      %w[2026-02-12 2026-02-25 2026-02-25],
      %w[2026-02-26 2026-03-11 2026-03-11],
      %w[2026-03-12 2026-03-25 2026-03-25],
      %w[2026-03-26 2026-04-08 2026-04-08],
      %w[2026-04-09 2026-04-22 2026-04-22],
      %w[2026-04-23 2026-05-13 2026-05-13],
      %w[2026-05-14 2026-05-27 2026-05-27],
      %w[2026-05-28 2026-06-10 2026-06-10],
      %w[2026-06-11 2026-06-24 2026-06-24],
      %w[2026-06-25 2026-07-08 2026-07-08],
      %w[2026-07-09 2026-07-22 2026-07-22],
      %w[2026-07-23 2026-08-12 2026-08-12],
      %w[2026-08-13 2026-08-26 2026-08-26],
      %w[2026-08-27 2026-09-09 2026-09-09],
      %w[2026-09-10 2026-09-23 2026-09-23],
      # Off-grid Oct 7 run followed by Oct 8..Oct 28
      %w[2026-09-24 2026-10-07 2026-10-07],
      %w[2026-10-08 2026-10-28 2026-10-28],
      # Missing November; Dec 9 calculated run
      %w[2026-11-26 2026-12-09 2026-12-09]
    ].map do |start_date, end_date, pay_date|
      regular_run!(company, start_date, end_date, pay_date, status: "calculated")
    end
  end

  def retire_prior_provider_history!(runs, through_date:)
    batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current)
    bootstrap = HistoricalClientBootstrap.create!(
      company: company, historical_import_batch: batch, status: "applied",
      plan_digest: "synthetic-bootstrap", applied_at: Time.current, applied_by: actor
    )
    HistoricalYtdBridge.create!(
      company: company, historical_import_batch: batch, historical_client_bootstrap: bootstrap,
      status: "applied", plan_digest: "synthetic-bridge", applied_at: Time.current, applied_by: actor,
      preview_summary: { "through_period_end" => through_date, "through_pay_date" => through_date },
      apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
    )
    runs.each { |run| run.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id) }
    batch
  end

  describe "loan schedule activation blocker before vs. after confirmation" do
    it "blocks enabling scheduled loans before confirmation and unblocks cleanly once semimonthly_nth_weekdays is confirmed" do
      expect(ModuleSwitch.loan_schedules_activation_blocker(company)).to eq(ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)

      confirm_nth_schedule!(effective_on: PayrollBusinessClock.today.iso8601)
      expect(ModuleSwitch.loan_schedules_activation_blocker(company)).to be_nil

      expect { turn_on_loan_schedules!(company, actor) }.not_to raise_error
      expect(ModuleSwitch.on?(company, LoanSchedules::SCHEDULE_KEY)).to be(true)
    end
  end

  describe "canonical first live month after retiring prior-provider calculated runs" do
    include ActiveSupport::Testing::TimeHelpers

    before { choose_payday!(rule: "next_business_day") }

    it "handles a mid-month go-live (effective_on 2026-12-10, first live run Dec 23) with zero needs_review and clean deduction" do
      history = seed_prior_provider_calculated_history!
      retire_prior_provider_history!(history, through_date: "2026-12-09")

      confirm_nth_schedule!(effective_on: "2026-12-10")
      travel_to(Time.utc(2026, 12, 11, 0, 0, 0)) do
        turn_on_loan_schedules!(company, actor)
        loan = legacy_scheduled_loan!(employee, actor: actor, first_deduction_date: d("2026-12-01"))

        dec23 = regular_run!(company, "2026-12-10", "2026-12-23", "2026-12-23")
        result = LoanSchedules::MonthPaydays.calendar(dec23)
        expect(result).to have_attributes(status: "scheduled", position: 1, reason: nil)

        calculate_run!(dec23, [ employee ])
        expect(loan_row(dec23, employee, loan)).to eq(100)
        expect(schedule_line(dec23, loan)).to have_attributes(target: 100, taken: 100)
      end
    end

    it "handles a full-month go-live (effective_on 2026-12-24, first live runs Jan 13 & Jan 27, 2027) and NextPayday projection" do
      history = seed_prior_provider_calculated_history!
      retire_prior_provider_history!(history, through_date: "2026-12-09")

      confirm_nth_schedule!(effective_on: "2026-12-24")
      travel_to(Time.utc(2026, 12, 25, 0, 0, 0)) do
        turn_on_loan_schedules!(company, actor)
        loan = legacy_scheduled_loan!(employee, actor: actor, first_deduction_date: d("2027-01-01"))

        jan13 = regular_run!(company, "2026-12-24", "2027-01-13", "2027-01-13")
        jan27 = regular_run!(company, "2027-01-14", "2027-01-27", "2027-01-27")

        expect(LoanSchedules::MonthPaydays.calendar(jan13)).to have_attributes(status: "not_scheduled", position: 1, reason: nil)
        expect(LoanSchedules::MonthPaydays.calendar(jan27)).to have_attributes(status: "scheduled", position: 2, reason: nil)

        expect(LoanSchedules::NextPayday.for(loan, after: jan13)).to eq(d("2027-01-27"))
        expect(LoanSchedules::NextPayday.for(loan, after: jan27)).to eq(d("2027-02-24"))
      end
    end
  end

  describe "three-way MonthPaydays#segment_problem narrowing regression tests" do
    before do
      choose_payday!(rule: "next_business_day")
      confirm_nth_schedule!(effective_on: "2026-10-29")
    end

    it "does not false-trigger recorded_run_off_new_schedule from prior-month non-straddling off-grid calculated runs" do
      # Unretired off-grid October history ending before g = 2026-10-29 and paid in October (outside November)
      regular_run!(company, "2026-09-24", "2026-10-07", "2026-10-07", status: "calculated")
      regular_run!(company, "2026-10-08", "2026-10-28", "2026-10-28", status: "calculated")

      # Nov 11 is Veterans Day -> shifted to Thu Nov 12 under next_business_day; Nov 25 is 4th Wed
      nov12 = regular_run!(company, "2026-10-29", "2026-11-11", "2026-11-12")
      nov25 = regular_run!(company, "2026-11-12", "2026-11-25", "2026-11-25")

      expect(LoanSchedules::MonthPaydays.calendar(nov12)).to have_attributes(status: "not_scheduled", position: 1, reason: nil)
      expect(LoanSchedules::MonthPaydays.calendar(nov25)).to have_attributes(status: "scheduled", position: 2, reason: nil)
    end

    it "never hides an off-grid run whose pay_date falls inside the target month" do
      regular_run!(company, "2026-10-10", "2026-10-28", "2026-11-02", status: "calculated")
      nov25 = regular_run!(company, "2026-11-12", "2026-11-25", "2026-11-25")

      result = LoanSchedules::MonthPaydays.calendar(nov25)
      expect(result).to have_attributes(status: "needs_review", reason: "recorded_run_off_new_schedule")
    end

    it "never hides an off-grid run that straddles the schedule effective date g" do
      regular_run!(company, "2026-10-15", "2026-10-31", "2026-10-31", status: "calculated")
      nov25 = regular_run!(company, "2026-11-12", "2026-11-25", "2026-11-25")

      result = LoanSchedules::MonthPaydays.calendar(nov25)
      expect(result).to have_attributes(status: "needs_review", reason: "recorded_run_off_new_schedule")
    end

    context "with a classic 1st–15th / 16th–EOM semimonthly schedule" do
      let(:classic_company) { create(:company, name: "Synthetic Classic Semimonthly Co", pay_frequency: "semimonthly") }
      let(:classic_actor) { create(:user, company: classic_company, role: "admin", name: "Synthetic Classic Admin") }

      before do
        attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(classic_company, effective_on: d("2020-01-01"))
        attributes[:options] = attributes.fetch(:options).merge("payday" => { "non_business_day_rule" => "next_business_day", "calendar" => "fed_and_guam" })
        ClientOperatingProfile.create!(attributes)
        create(:company_pay_schedule,
          company: classic_company,
          confirmed_by: classic_actor,
          frequency: "semimonthly",
          period_rule: "semimonthly",
          pay_date_rule: "days_after_period_end",
          pay_date_offset_days: 0,
          effective_on: d("2026-11-01"))
      end

      it "does not storm on prior-month non-straddling off-grid history" do
        # Unretired off-grid October run ending in [window_begin=Oct 25, g=Nov 1) and paid in October
        regular_run!(classic_company, "2026-10-10", "2026-10-28", "2026-10-28", status: "calculated")

        # Nov 15 is Sunday -> shifted to Mon Nov 16 under next_business_day; Nov 30 is Monday
        nov16 = regular_run!(classic_company, "2026-11-01", "2026-11-15", "2026-11-16")
        nov30 = regular_run!(classic_company, "2026-11-16", "2026-11-30", "2026-11-30")

        expect(LoanSchedules::MonthPaydays.calendar(nov16)).to have_attributes(status: "not_scheduled", position: 1, reason: nil)
        expect(LoanSchedules::MonthPaydays.calendar(nov30)).to have_attributes(status: "scheduled", position: 2, reason: nil)
      end

      it "still flags an off-grid run whose pay_date falls inside the target month" do
        regular_run!(classic_company, "2026-10-10", "2026-10-28", "2026-11-03", status: "calculated")
        nov30 = regular_run!(classic_company, "2026-11-16", "2026-11-30", "2026-11-30")

        result = LoanSchedules::MonthPaydays.calendar(nov30)
        expect(result).to have_attributes(status: "needs_review", reason: "recorded_run_off_new_schedule")
      end
    end
  end

  describe "schedule version edits with and without payday column changes" do
    before { choose_payday!(rule: "next_business_day") }

    it "merges a mid-month notes/cutoff edit seamlessly with zero needs_review" do
      confirm_nth_schedule!(effective_on: "2026-01-01", ends_on: "2026-06-14", notes: "Original schedule")
      confirm_nth_schedule!(effective_on: "2026-06-15", notes: "Updated notes and cutoff", time_tracking_cutoff_days: 3)

      jun10 = regular_run!(company, "2026-05-28", "2026-06-10", "2026-06-10")
      jun24 = regular_run!(company, "2026-06-11", "2026-06-24", "2026-06-24")

      expect(LoanSchedules::MonthPaydays.calendar(jun10)).to have_attributes(status: "not_scheduled", position: 1, reason: nil)
      expect(LoanSchedules::MonthPaydays.calendar(jun24)).to have_attributes(status: "scheduled", position: 2, reason: nil)
    end

    it "detects a mid-month semimonthly_weekday or ordinal edit via PAYDAY_COLUMNS and triggers schedule_changes_later_in_month" do
      confirm_nth_schedule!(effective_on: "2026-01-01", ends_on: "2026-06-14", weekday: 3, first: 2, second: 4)
      confirm_nth_schedule!(effective_on: "2026-06-15", weekday: 5, first: 2, second: 4, notes: "Changed payday weekday to Friday")

      jun10 = regular_run!(company, "2026-05-28", "2026-06-10", "2026-06-10")
      result = LoanSchedules::MonthPaydays.calendar(jun10)
      expect(result).to have_attributes(status: "needs_review", reason: "schedule_changes_later_in_month")
    end

    it "detects a mid-month ordinal change via PAYDAY_COLUMNS" do
      confirm_nth_schedule!(effective_on: "2026-01-01", ends_on: "2026-06-14", weekday: 3, first: 2, second: 4)
      confirm_nth_schedule!(effective_on: "2026-06-15", weekday: 3, first: 1, second: 3, notes: "Changed ordinals to 1st and 3rd")

      jun10 = regular_run!(company, "2026-05-28", "2026-06-10", "2026-06-10")
      result = LoanSchedules::MonthPaydays.calendar(jun10)
      expect(result).to have_attributes(status: "needs_review", reason: "schedule_changes_later_in_month")
    end
  end
end
