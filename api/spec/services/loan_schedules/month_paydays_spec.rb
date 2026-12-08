# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.2, §4.4, §4.5: which payday of
# its month a run is. Synthetic companies only.
RSpec.describe LoanSchedules::MonthPaydays do
  def d(value) = Date.iso8601(value)

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }

  def choose_payday(rule:, calendar: "fed_and_guam")
    attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: d("2020-01-01"))
    attributes[:options] = attributes.fetch(:options).merge("payday" => { "non_business_day_rule" => rule, "calendar" => calendar })
    ClientOperatingProfile.create!(attributes)
  end

  def semimonthly!(offset: 0, effective_on: "2026-01-01", **attributes)
    create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: d(effective_on),
      frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "days_after_period_end",
      pay_date_offset_days: offset, **attributes)
  end

  def run!(start_date, end_date, pay_date, **attributes)
    create(:pay_period, company: company, start_date: d(start_date), end_date: d(end_date), pay_date: d(pay_date), **attributes)
  end

  def status_for(run)
    described_class.calendar(run).status
  end

  describe "§4.4 case A: paid on the period end, no_shift" do
    before do
      choose_payday(rule: "no_shift")
      semimonthly!
    end

    it "deducts on the last day and not on the 15th" do
      fifteenth = run!("2026-11-01", "2026-11-15", "2026-11-15")
      month_end = run!("2026-11-16", "2026-11-30", "2026-11-30")
      expect(status_for(fifteenth)).to eq("not_scheduled")
      expect(described_class.calendar(month_end)).to have_attributes(status: "scheduled", position: 2)
    end

    it "answers the month-end run before the 15th run exists (case D, out of order)" do
      month_end = run!("2026-12-16", "2026-12-31", "2026-12-31")
      expect(described_class.calendar(month_end)).to have_attributes(status: "scheduled", position: 2)
    end
  end

  describe "§4.4 case B: paid on the period end, next_business_day on fed_and_guam" do
    before do
      choose_payday(rule: "next_business_day")
      semimonthly!
    end

    it "gives the 2026-27 table, with Jan 2027's only payday and the Mar 2027 three-payday month" do
      # Sat Oct 31, 2026 moves to Mon Nov 2, so November 2026 has three
      # paydays (Nov 2, 16 and 30) and Nov 16 is the second. Revision 4's
      # §4.4 table listed two; corrected in this PR.
      expect(described_class.calendar(run!("2026-11-01", "2026-11-15", "2026-11-16"))).to have_attributes(status: "scheduled", position: 2)
      expect(described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30"))).to have_attributes(status: "not_scheduled", position: 3)
      expect(status_for(run!("2026-12-01", "2026-12-15", "2026-12-15"))).to eq("not_scheduled")
      expect(status_for(run!("2026-12-16", "2026-12-31", "2026-12-31"))).to eq("scheduled")
      jan15 = run!("2027-01-01", "2027-01-15", "2027-01-15")
      expect(described_class.calendar(jan15)).to have_attributes(status: "scheduled", position: 1)
      expect(status_for(run!("2027-01-16", "2027-01-31", "2027-02-01"))).to eq("not_scheduled")
      expect(status_for(run!("2027-02-01", "2027-02-15", "2027-02-16"))).to eq("scheduled")
      # Feb 28 is a Sunday and Mon Mar 1, 2027 a Guam bank holiday.
      expect(status_for(run!("2027-02-16", "2027-02-28", "2027-03-02"))).to eq("not_scheduled")
      expect(described_class.calendar(run!("2027-03-01", "2027-03-15", "2027-03-15"))).to have_attributes(status: "scheduled", position: 2)
      expect(status_for(run!("2027-03-16", "2027-03-31", "2027-03-31"))).to eq("not_scheduled")
      expect(status_for(run!("2027-04-01", "2027-04-15", "2027-04-15"))).to eq("not_scheduled")
      expect(status_for(run!("2027-04-16", "2027-04-30", "2027-04-30"))).to eq("scheduled")
    end

    it "projects Feb 28, 2027 to Tue Mar 2 for a run that doesn't exist yet" do
      feb16 = run!("2027-02-01", "2027-02-15", "2027-02-16")
      result = described_class.calendar(feb16)
      expect(result.status).to eq("scheduled")
      expect(result.rows.map { |row| row[:pay_on] }).to eq(%w[2027-02-01 2027-02-16])
    end
  end

  describe "§4.4 case B′: the same schedule under keep_in_calendar_year" do
    before do
      choose_payday(rule: "keep_in_calendar_year")
      semimonthly!
    end

    it "gives the same answers, each moved date proposed once" do
      jan15 = run!("2027-01-01", "2027-01-15", "2027-01-15")
      expect(status_for(jan15)).to eq("scheduled")
      feb16 = run!("2027-02-01", "2027-02-15", "2027-02-16")
      expect(status_for(feb16)).to eq("scheduled")
      mar15 = run!("2027-03-01", "2027-03-15", "2027-03-15")
      expect(status_for(mar15)).to eq("scheduled")
    end

    it "asks at a closed Dec 31, 2027 until that payroll is created, with the year-end question" do
      dec15 = run!("2027-12-01", "2027-12-15", "2027-12-15")
      result = described_class.calendar(dec15)
      expect(result.status).to eq("needs_review")
      expect(result.detail[:year_end]).to include(period_start: "2027-12-16", period_end: "2027-12-31",
        scheduled_on: "2027-12-31", proposed_on: "2028-01-03")

      run!("2027-12-16", "2027-12-31", "2027-12-31", scheduled_pay_date: d("2027-12-31"),
        pay_date_shift_reason: "Staff confirmed 2027-12-31.")
      expect(status_for(dec15)).to eq("not_scheduled")
    end

    it "doesn't ask at Dec 31, 2027 on fed_only, where it is a business day" do
      ClientOperatingProfile.where(company: company).delete_all
      choose_payday(rule: "keep_in_calendar_year", calendar: "fed_only")
      expect(status_for(run!("2027-12-01", "2027-12-15", "2027-12-15"))).to eq("not_scheduled")
    end
  end

  describe "a month left with one payday (§4.0)" do
    before do
      choose_payday(rule: "no_shift")
      semimonthly!
    end

    it "makes the 15th the only payday when the month-end payroll is dated the 1st, and the next month's 15th its second of three" do
      nov15 = run!("2026-11-01", "2026-11-15", "2026-11-15")
      dec1 = run!("2026-11-16", "2026-11-30", "2026-12-01")
      dec15 = run!("2026-12-01", "2026-12-15", "2026-12-15")
      dec31 = run!("2026-12-16", "2026-12-31", "2026-12-31")
      expect(described_class.calendar(nov15)).to have_attributes(status: "scheduled", position: 1)
      expect(described_class.calendar(dec1)).to have_attributes(status: "not_scheduled", position: 1)
      expect(described_class.calendar(dec15)).to have_attributes(status: "scheduled", position: 2)
      expect(described_class.calendar(dec31)).to have_attributes(status: "not_scheduled", position: 3)
    end
  end

  describe "schedule segments (§4.2 step 2)" do
    before { choose_payday(rule: "no_shift") }

    it "merges a deadline edit: equal payday columns are one segment" do
      first = semimonthly!
      first.update_columns(ends_on: d("2026-11-20"))
      semimonthly!(effective_on: "2026-11-21", client_files_due_days_before_payday: 3)
      run!("2026-11-01", "2026-11-15", "2026-11-15")
      expect(status_for(run!("2026-11-16", "2026-11-30", "2026-11-30"))).to eq("scheduled")
    end

    it "uses a newly confirmed automatic schedule over a seeded manual row when the earlier periods are recorded (R2-S1)" do
      create(:company_pay_schedule, company: company, effective_on: d("2025-01-01"), ends_on: d("2026-11-15"),
        pay_date_rule: "manual", period_rule: "manual", pay_date_offset_days: nil, confirmation_status: "needs_confirmation",
        confirmed_by: nil, confirmed_at: nil, source: "legacy_system_default")
      semimonthly!(effective_on: "2026-11-16")
      run!("2026-10-16", "2026-10-31", "2026-10-31")
      run!("2026-11-01", "2026-11-15", "2026-11-15")
      expect(status_for(run!("2026-11-16", "2026-11-30", "2026-11-30"))).to eq("scheduled")
      expect(status_for(run!("2026-12-01", "2026-12-15", "2026-12-15"))).to eq("not_scheduled")
    end

    it "asks when a period before the new segment that could land in the month wasn't created" do
      create(:company_pay_schedule, company: company, effective_on: d("2025-01-01"), ends_on: d("2026-11-15"),
        pay_date_rule: "manual", period_rule: "manual", pay_date_offset_days: nil, confirmation_status: "needs_confirmation",
        confirmed_by: nil, confirmed_at: nil, source: "legacy_system_default")
      semimonthly!(effective_on: "2026-11-16")
      result = described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30"))
      expect(result).to have_attributes(status: "needs_review", reason: "uncreated_period_before_schedule_change")
    end

    it "asks for every run on a manual or unconfirmed schedule" do
      semimonthly!(confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil, notes: nil)
      expect(described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30")))
        .to have_attributes(status: "needs_review", reason: "schedule_not_automatic")
    end

    it "uses the company's first schedule row from its start, dropping projected periods before it" do
      semimonthly!(effective_on: "2026-11-16")
      expect(described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30")))
        .to have_attributes(status: "scheduled", position: 1)
    end

    it "asks when the frequency changes later in the month" do
      first = semimonthly!
      first.update_columns(ends_on: d("2026-11-20"))
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: d("2026-11-21"), frequency: "biweekly",
        period_rule: "biweekly", period_start_weekday: 0, period_anchor_date: d("2026-11-22"), pay_date_offset_days: 6)
      expect(described_class.calendar(run!("2026-11-01", "2026-11-15", "2026-11-15")))
        .to have_attributes(status: "needs_review", reason: "schedule_changes_later_in_month")
    end
  end

  describe "recorded runs (§4.2 step 3)" do
    before do
      choose_payday(rule: "no_shift")
      semimonthly!
    end

    it "blocks every run in the month on two regular runs for one period" do
      run!("2026-11-01", "2026-11-15", "2026-11-15")
      run!("2026-11-01", "2026-11-15", "2026-11-15")
      result = described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30"))
      expect(result.status).to eq("duplicate_period")
      expect(result.detail[:duplicates].first).to include(period_end: "2026-11-15")
    end

    it "asks on an on-grid run when a recorded run partly overlaps a projected period" do
      # Nov 1–10 overlaps the projected Nov 1–15 period without containing its
      # end, so the Nov 16–30 run under test reaches the overlap check.
      run!("2026-11-01", "2026-11-10", "2026-11-10")
      result = described_class.calendar(run!("2026-11-16", "2026-11-30", "2026-11-30"))
      expect(result).to have_attributes(status: "needs_review", reason: "off_schedule_overlap")
      expect(result.detail).to include(period_end: "2026-11-15")
    end

    it "blocks an off-grid duplicate with duplicate_period before asking about the grid" do
      first = run!("2026-11-01", "2026-11-20", "2026-11-20")
      run!("2026-11-01", "2026-11-20", "2026-11-21")
      result = described_class.calendar(first)
      expect(result).to have_attributes(status: "duplicate_period", reason: "duplicate_period")
      expect(result.detail[:duplicates].first).to include(period_end: "2026-11-20")
      # Every run in the month is blocked, as for on-grid duplicates.
      expect(status_for(run!("2026-11-21", "2026-11-30", "2026-11-30"))).to eq("duplicate_period")
    end

    it "asks about an off-grid run with no duplicate" do
      expect(described_class.calendar(run!("2026-11-01", "2026-11-20", "2026-11-20")))
        .to have_attributes(status: "needs_review", reason: "run_off_schedule")
    end

    it "lets a non-voided correction run stand in for its voided source, but never a voided correction run" do
      source = run!("2026-11-16", "2026-11-30", "2026-12-01", status: "committed", committed_at: Time.current,
        correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")
      correction = run!("2026-11-16", "2026-11-30", "2026-12-01", correction_status: "correction", run_purpose: "correction",
        source_pay_period: source)
      nov15 = run!("2026-11-01", "2026-11-15", "2026-11-15")
      expect(status_for(nov15)).to eq("scheduled")
      expect(described_class.calendar(correction)).to have_attributes(status: "not_scheduled")
      expect(described_class.payday_run?(correction)).to be(false)
      expect(described_class.stand_in_run?(correction)).to be(true)

      correction.update_columns(correction_status: "voided")
      expect(described_class.stand_in_run?(correction.reload)).to be(false)
      # The Nov 30 period is projected again, on Nov 30.
      expect(status_for(nov15)).to eq("not_scheduled")
    end

    it "never treats an off-cycle, parallel or practice run as a scheduled payday" do
      bonus = run!("2026-11-16", "2026-11-30", "2026-12-04", run_purpose: "bonus", includes_recurring_items: false)
      expect(described_class.payday_run?(bonus)).to be(false)
      expect(described_class.payday_run?(run!("2026-11-16", "2026-11-30", "2026-11-30", parallel_run: true))).to be(false)
    end
  end

  describe "biweekly (§4.5)" do
    before do
      choose_payday(rule: "no_shift")
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: d("2026-01-01"), frequency: "biweekly",
        period_rule: "biweekly", period_start_weekday: 6, period_anchor_date: d("2027-03-20"), pay_date_offset_days: 0)
    end

    it "deducts only on the second of three Friday paydays (Apr 2, 16 and 30, 2027)" do
      apr2 = run!("2027-03-20", "2027-04-02", "2027-04-02")
      apr16 = run!("2027-04-03", "2027-04-16", "2027-04-16")
      apr30 = run!("2027-04-17", "2027-04-30", "2027-04-30")
      expect(described_class.calendar(apr2)).to have_attributes(status: "not_scheduled", position: 1)
      expect(described_class.calendar(apr16)).to have_attributes(status: "scheduled", position: 2)
      expect(described_class.calendar(apr30)).to have_attributes(status: "not_scheduled", position: 3)
    end
  end
end
