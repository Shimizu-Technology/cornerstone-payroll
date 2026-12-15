# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaydayRule do
  def d(value) = Date.iso8601(value)

  def set_payday_settings(company, rule: nil, calendar: nil)
    options = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: d("2020-01-01")).fetch(:options)
    options["payday"] = { "non_business_day_rule" => rule, "calendar" => calendar }.compact
    ClientOperatingProfile.create!(
      ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: d("2020-01-01")).merge(options: options)
    )
  end

  # Spike: biweekly, periods Sunday–Saturday, paid the following Friday
  # (6 days). The period ending Sat Dec 26, 2026 is paid Fri Jan 1, 2027.
  let(:spike) { create(:company, pay_frequency: "biweekly") }
  let(:spike_schedule) do
    create(:company_pay_schedule, company: spike, frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: d("2026-12-13"), pay_date_offset_days: 6, effective_on: d("2024-01-01"))
  end

  # Sweep (memo assumption): semimonthly, periods end the 15th and month end,
  # paid the next day, so the period ending Thu Dec 31, 2026 is paid Fri Jan 1.
  let(:sweep) { create(:company, pay_frequency: "semimonthly") }
  let(:sweep_schedule) do
    create(:company_pay_schedule, company: sweep, frequency: "semimonthly", period_rule: "semimonthly",
      pay_date_offset_days: 1, effective_on: d("2024-01-01"))
  end

  describe "settings" do
    def firm_default(company, rule)
      OrganizationConfigDefault.new(organization: company.organization, effective_on: d("2020-01-01"), version: 1,
        options: { "payday.non_business_day_rule" => rule }, reason: "Firm default", allow_historical_effective_on: true).save!
    end

    it "keeps scheduled dates for a company that predates the rule, even on firm defaults" do
      spike.update!(payday_rule_baseline: "no_shift")
      expect(described_class.settings_for(spike, on: d("2026-12-26"))).to eq([ "no_shift", "fed_and_guam" ])
      decision = described_class.decide_for(spike_schedule, d("2026-12-26"))
      expect(decision).to have_attributes(status: "kept", pay_on: d("2027-01-01"))
      expect(decision.reason).to include("New Year's Day", "keeps scheduled paydays")

      set_payday_settings(spike).update_columns(legacy_pinned: false)
      firm_default(spike, "next_business_day")
      expect(described_class.settings_for(spike, on: d("2026-12-26")).first).to eq("no_shift")
    end

    it "gives a new company the researched default, or the firm default when one is set" do
      expect(spike.payday_rule_baseline).to be_nil
      expect(described_class.settings_for(spike, on: d("2026-12-26")).first).to eq("keep_in_calendar_year")
      firm_default(spike, "previous_business_day")
      expect(described_class.settings_for(spike, on: d("2026-12-26")).first).to eq("previous_business_day")
      # A legacy-pinned profile that never stored the rule follows the firm default too.
      set_payday_settings(spike)
      expect(described_class.settings_for(spike, on: d("2026-12-26")).first).to eq("previous_business_day")
    end

    it "reads the company override over the baseline and the firm default" do
      spike.update!(payday_rule_baseline: "no_shift")
      firm_default(spike, "next_business_day")
      set_payday_settings(spike, rule: "previous_business_day", calendar: "fed_only")
      expect(described_class.settings_for(spike, on: d("2026-12-26"))).to eq([ "previous_business_day", "fed_only" ])
    end

    it "shows the baseline in the operating profile and keeps it unset through an unrelated save" do
      spike.update!(payday_rule_baseline: "no_shift")
      profile = set_payday_settings(spike)
      expect(profile.resolved_options.dig("payday", "non_business_day_rule")).to eq("no_shift")
      values = OperatingProfileCatalog.values_for(profile)
      expect(values.fetch("payday.non_business_day_rule")).to eq("no_shift")
      attributes = OperatingProfileCatalog.attributes_from(values.merge("payday.calendar" => "fed_only"), previous: profile, before: values)
      expect(attributes.fetch(:options).dig("payday", "non_business_day_rule")).to be_nil
      chosen = OperatingProfileCatalog.attributes_from(values.merge("payday.non_business_day_rule" => "keep_in_calendar_year"),
        previous: profile, before: values)
      expect(chosen.fetch(:options).dig("payday", "non_business_day_rule")).to eq("keep_in_calendar_year")
    end
  end

  describe "Spike, Fri Jan 1, 2027 (keep_in_calendar_year)" do
    subject(:decision) { described_class.decide_for(spike_schedule, d("2026-12-26"), rule: "keep_in_calendar_year", calendar: "fed_and_guam") }

    it "proposes Thu Dec 31, 2026 and requires confirmation because Jan 4 is 9 days after the period" do
      expect(decision).to have_attributes(
        scheduled_on: d("2027-01-01"), pay_on: d("2026-12-31"), status: "needs_decision",
        previous_on: d("2026-12-31"), next_on: d("2027-01-04"), limit_on: d("2027-01-02")
      )
      expect(decision.year_change?).to be(true)
      expect(decision.as_json).to include(requires_confirmation: true, year_change: true)
      expect(decision.reason).to include("New Year's Day", "9 days after the period ended", "22 GCA § 3201",
        "moves these wages into 2026", "Confirm the year change")
    end

    it "counts 27 pay dates in 2026 and 26 in 2027 with the proposal, and flags the 27th check" do
      y2026 = described_class.year_calendar(spike_schedule, 2026, rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      y2027 = described_class.year_calendar(spike_schedule, 2027, rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect([ y2026[:count], y2027[:count] ]).to eq([ 27, 26 ])
      flag = y2026[:flags].sole
      expect(flag).to include(code: "extra_payday", count: 27, expected: 26)
      expect(flag[:salary_choice]).to include("not changed automatically", "annual salary ÷ 26", "divide by 27")
      expect(y2027[:flags]).to eq([])
      # Dec 31, 2027 is Guam's observed New Year's Day 2028: it moves to Thu Dec 30, still 2027.
      dec31 = y2027[:pay_dates].find { |row| row[:scheduled_on] == "2027-12-31" }
      expect(dec31).to include(pay_on: "2027-12-30", status: "shifted")
    end

    it "keeps Jan 1 in 2027 under no_shift: 26 in 2026 and 27 in 2027" do
      counts = (2025..2031).map { |year| described_class.year_calendar(spike_schedule, year, rule: "no_shift", calendar: "fed_and_guam")[:count] }
      expect(counts).to eq([ 26, 26, 27, 26, 26, 26, 26 ])
      expect(described_class.year_calendar(spike_schedule, 2027, rule: "no_shift", calendar: "fed_and_guam")[:flags].sole)
        .to include(code: "extra_payday", count: 27)
    end

    it "leaves Dec 31, 2027 alone on fed_only (the Federal Reserve is open that Friday)" do
      decision = described_class.decide_for(spike_schedule, d("2027-12-25"), rule: "keep_in_calendar_year", calendar: "fed_only")
      expect(decision).to have_attributes(status: "on_schedule", pay_on: d("2027-12-31"))
    end

    it "does not move Fri Jun 18, 2027 on either calendar" do
      %w[fed_and_guam fed_only].each do |calendar|
        decision = described_class.decide_for(spike_schedule, d("2027-06-12"), rule: "keep_in_calendar_year", calendar: calendar)
        expect(decision).to have_attributes(status: "on_schedule", pay_on: d("2027-06-18"))
      end
    end

    it "proposes Dec 31 under next_business_day too, because Jan 4 is late" do
      decision = described_class.decide_for(spike_schedule, d("2026-12-26"), rule: "next_business_day", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "needs_decision", pay_on: d("2026-12-31"))
    end

    it "asks to confirm the year change under previous_business_day" do
      decision = described_class.decide_for(spike_schedule, d("2026-12-26"), rule: "previous_business_day", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "needs_decision", pay_on: d("2026-12-31"))
    end
  end

  describe "Sweep, Fri Jan 1, 2027 (period ends Dec 31)" do
    it "moves forward to Mon Jan 4 under keep_in_calendar_year and keeps 24 and 24" do
      decision = described_class.decide_for(sweep_schedule, d("2026-12-31"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "shifted", pay_on: d("2027-01-04"))
      expect(decision.reason).to include("is in 2026", "4 days after the period ended", "keeping these wages in 2027")
      counts = [ 2026, 2027 ].map { |year| described_class.year_calendar(sweep_schedule, year, rule: "keep_in_calendar_year", calendar: "fed_and_guam") }
      expect(counts.map { |c| c[:count] }).to eq([ 24, 24 ])
      expect(counts.flat_map { |c| c[:flags] }).to eq([])
    end

    it "needs a decision under previous_business_day, because Dec 31 is the period end itself" do
      decision = described_class.decide_for(sweep_schedule, d("2026-12-31"), rule: "previous_business_day", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "needs_decision", pay_on: d("2027-01-04"), previous_on: d("2026-12-31"))
      expect(decision.reason).to include("on or before the period end")
    end

    it "flags 25 and 23 once staff confirm paying Dec 31, 2026" do
      period = PayPeriod.create!(company: sweep, start_date: d("2026-12-16"), end_date: d("2026-12-31"), pay_date: d("2026-12-31"))
      y2026, y2027 = [ 2026, 2027 ].map { |year| described_class.year_calendar(sweep_schedule, year, rule: "keep_in_calendar_year", calendar: "fed_and_guam") }
      expect([ y2026[:count], y2027[:count] ]).to eq([ 25, 23 ])
      expect(y2026[:flags].sole).to include(code: "extra_payday", count: 25, expected: 24)
      expect(y2026[:flags].sole).not_to have_key(:salary_choice)
      expect(y2027[:flags].sole).to include(code: "short_payday_year", count: 23)
      expect(y2027[:pay_dates].find { |row| row[:scheduled_on] == "2027-01-01" })
        .to include(status: "recorded", pay_on: "2026-12-31", pay_period_id: period.id, year_change: true)
    end
  end

  describe "weekends and Guam-only holidays" do
    it "moves a Saturday payday back to Friday" do
      # Weekly Monday–Sunday, paid 6 days later on Saturday.
      weekly = create(:company_pay_schedule, company: spike, frequency: "weekly", period_rule: "weekly", period_start_weekday: 1,
        pay_date_offset_days: 6, effective_on: d("2026-07-01"))
      decision = described_class.decide_for(weekly, d("2027-01-10"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(decision).to have_attributes(scheduled_on: d("2027-01-16"), status: "shifted", pay_on: d("2027-01-15"))
      expect(decision.reason).to include("a Saturday", "previous business day")
    end

    it "moves a Liberation Day payday only when Guam-only holidays count" do
      # Weekly Sunday–Saturday, paid 3 days later: the period ending Sat Jul 18, 2026 pays Tue Jul 21.
      weekly = create(:company_pay_schedule, company: spike, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_offset_days: 3, effective_on: d("2026-07-01"))
      on = described_class.decide_for(weekly, d("2026-07-18"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      off = described_class.decide_for(weekly, d("2026-07-18"), rule: "keep_in_calendar_year", calendar: "fed_only")
      expect(on).to have_attributes(status: "shifted", pay_on: d("2026-07-20"))
      expect(on.reason).to include("Liberation Day")
      expect(off).to have_attributes(status: "on_schedule", pay_on: d("2026-07-21"))
    end

    it "needs a decision instead of paying on the period end, and proposes the next business day" do
      # Sweep-style next-day pay: Saturday Jan 16, 2027 for the period ending Fri Jan 15.
      decision = described_class.decide_for(sweep_schedule, d("2027-01-15"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(decision).to have_attributes(scheduled_on: d("2027-01-16"), status: "needs_decision", pay_on: d("2027-01-19"))
      expect(decision.reason).to include("on or before the period end", "Confirm this pay date")
    end

    it "treats Fri Jul 3, 2026 as closed only on fed_and_guam" do
      decision = described_class.decide_for(spike_schedule, d("2026-06-27"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(decision).to have_attributes(scheduled_on: d("2026-07-03"), status: "shifted", pay_on: d("2026-07-02"))
      fed = described_class.decide_for(spike_schedule, d("2026-06-27"), rule: "keep_in_calendar_year", calendar: "fed_only")
      expect(fed).to have_attributes(status: "on_schedule", pay_on: d("2026-07-03"))
    end
  end

  describe "floors and limits" do
    it "needs a decision when moving back would break AIRE's two-day minimum, and proposes the next business day" do
      create(:time_tracking_source, company: spike, source_type: "aire_services")
      # Weekly Thursday–Wednesday, paid 2 days later: the period ending Wed
      # Dec 30, 2026 is paid Fri Jan 1, 2027. Thu Dec 31 is only 1 day after.
      schedule = create(:company_pay_schedule, company: spike, frequency: "weekly", period_rule: "weekly", period_start_weekday: 4,
        pay_date_offset_days: 2, time_tracking_cutoff_days: 1, effective_on: d("2026-06-01"))
      decision = described_class.decide_for(schedule, d("2026-12-30"), rule: "previous_business_day", calendar: "fed_and_guam")
      # Mon Jan 4 is 5 days after Dec 30, inside the 7-day limit, so it's the proposal.
      expect(decision).to have_attributes(status: "needs_decision", pay_on: d("2027-01-04"))
      expect(decision.reason).to include("leaves only 1 day")
    end

    it "keeps a backward shift after a lock set from the previous regular payday" do
      create(:time_tracking_source, company: spike)
      # Weekly Sunday–Saturday paid 7 days later: the period ending Sat Jun 27, 2026 pays Sat Jul 4.
      # The previous payday Jun 27 plus a 6-day lock puts the lock on Fri Jul 3.
      schedule = create(:company_pay_schedule, company: spike, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_offset_days: 7, time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 6,
        effective_on: d("2026-06-01"))
      PayPeriod.create!(company: spike, start_date: d("2026-06-14"), end_date: d("2026-06-20"), pay_date: d("2026-06-27"))
      decision = described_class.decide_for(schedule, d("2026-06-27"), rule: "previous_business_day", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "needs_decision", previous_on: d("2026-07-02"), floor_on: d("2026-07-04"))
      expect(decision.reason).to include("time-tracking lock")
    end

    it "uses an approved payday exception's longer limit only until it expires" do
      approver = create(:user, company: spike, role: "super_admin")
      schedule = persist_legacy_configuration(CompanyPaySchedule, company: spike, frequency: "biweekly", period_rule: "biweekly",
        period_start_weekday: 0, period_anchor_date: d("2026-12-13"), pay_date_rule: "days_after_period_end", pay_date_offset_days: 10,
        payday_exception_reason: "Approved funding delay", payday_exception_ends_on: d("2027-01-31"), timezone: "Pacific/Guam",
        source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: approver, confirmed_at: Time.current,
        notes: "Synthetic confirmation", effective_on: d("2026-01-01"))
      # Tue Jul 21, 2026 (Liberation Day) is 10 days after Sat Jul 11, inside the exception.
      active = described_class.decide_for(schedule, d("2026-07-11"), rule: "next_business_day", calendar: "fed_and_guam")
      expect(active).to have_attributes(limit_on: d("2026-07-21"), status: "needs_decision")
      expect(active.reason).to include("approved 10-day payday exception")
      # Tue Nov 2, 2027 (All Souls' Day) falls after the exception ended: back to 7 days.
      expired = described_class.decide_for(schedule, d("2027-10-23"), rule: "next_business_day", calendar: "fed_and_guam")
      expect(expired).to have_attributes(limit_on: d("2027-10-30"))
      expect(expired.reason).to include("7-day limit (22 GCA § 3201)")
    end

    it "reports calendar_unavailable instead of silently not shifting outside the supported years" do
      decision = described_class.decide_for(spike_schedule, d("2046-01-06"), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(decision).to have_attributes(status: "calendar_unavailable", pay_on: decision.scheduled_on)
      expect(decision.reason).to include("isn't supported", "Check this pay date by hand")
    end
  end

  describe ".proposed_pay_date and .recorded_payday" do
    it "never offers an unconfirmed year change to non-interactive callers" do
      set_payday_settings(spike, rule: "keep_in_calendar_year")
      expect(described_class.proposed_pay_date(spike_schedule, d("2026-12-26"))).to eq(d("2027-01-01"))
      expect(described_class.proposed_pay_date(spike_schedule, d("2026-06-27"))).to eq(d("2026-07-02"))
    end

    it "keeps a period's recorded payday when the rule changes later" do
      period = PayPeriod.create!(company: spike, start_date: d("2026-06-14"), end_date: d("2026-06-27"), pay_date: d("2026-07-03"))
      set_payday_settings(spike, rule: "keep_in_calendar_year")
      expect(described_class.recorded_payday(spike_schedule, period)).to eq(d("2026-07-03"))
      period.update_columns(pay_date: d("2026-07-02"), scheduled_pay_date: d("2026-07-03"), pay_date_shift_reason: "Moved.")
      expect(described_class.recorded_payday(spike_schedule, period)).to eq(d("2026-07-02"))
    end
  end

  describe ".year_calendar settings" do
    it "keeps a rule passed without a calendar, and resolves each period on its own date otherwise" do
      expect(described_class.year_calendar(spike_schedule, 2026, rule: "keep_in_calendar_year")[:count]).to eq(27)
      spike.update!(payday_rule_baseline: "no_shift")
      profile = set_payday_settings(spike, rule: "keep_in_calendar_year")
      profile.update_columns(effective_on: d("2026-12-13"))
      calendar = described_class.year_calendar(spike_schedule, 2026)
      expect(calendar[:count]).to eq(27)
      rows = calendar[:pay_dates].index_by { |row| row[:scheduled_on] }
      # Before the profile takes effect the baseline keeps Fri Jul 3; after it, Jan 1 moves to Dec 31.
      expect(rows.fetch("2026-07-03")).to include(pay_on: "2026-07-03", status: "kept", rule: "no_shift")
      expect(rows.fetch("2027-01-01")).to include(pay_on: "2026-12-31", status: "needs_decision", rule: "keep_in_calendar_year")
    end

    it "counts saved runs off the projection grid instead of projected periods for the same dates" do
      # A run saved on Monday–Sunday dates replaces the projected Sunday–Saturday period it overlaps.
      PayPeriod.create!(company: spike, start_date: d("2026-06-15"), end_date: d("2026-06-28"), pay_date: d("2026-07-02"))
      calendar = described_class.year_calendar(spike_schedule, 2026, rule: "no_shift", calendar: "fed_and_guam")
      expect(calendar[:pay_dates].pluck(:pay_on)).to include("2026-07-02")
      expect(calendar[:pay_dates].pluck(:scheduled_on)).not_to include("2026-07-03")
      expect(calendar[:count]).to eq(26)
    end

    it "uses the scheduled date stored on a saved run" do
      run = PayPeriod.create!(company: spike, start_date: d("2026-12-13"), end_date: d("2026-12-26"), pay_date: d("2026-12-31"))
      run.update_columns(scheduled_pay_date: d("2027-01-01"), pay_date_shift_reason: "Confirmed by staff.")
      spike_schedule.update_columns(pay_date_offset_days: 5)
      row = described_class.year_calendar(spike_schedule, 2027, rule: "no_shift", calendar: "fed_and_guam")[:pay_dates]
        .find { |r| r[:pay_period_id] == run.id }
      expect(row).to include(scheduled_on: "2027-01-01", pay_on: "2026-12-31", year_change: true)
    end

    it "counts a void-and-redo replacement run's pay date" do
      voided = PayPeriod.create!(company: spike, start_date: d("2026-12-13"), end_date: d("2026-12-26"), pay_date: d("2027-01-01"))
      voided.update_columns(correction_status: "voided")
      replacement = PayPeriod.create!(company: spike, start_date: d("2026-12-13"), end_date: d("2026-12-26"), pay_date: d("2026-12-31"))
      replacement.update_columns(correction_status: "correction")
      expect(described_class.year_calendar(spike_schedule, 2026, rule: "no_shift", calendar: "fed_and_guam")[:count]).to eq(27)
    end
  end

  describe ".pay_date_follows_schedule?" do
    before { set_payday_settings(sweep, rule: "keep_in_calendar_year") }

    it "accepts the scheduled date and the rule's shifted date, not other dates" do
      expect(described_class.pay_date_follows_schedule?(sweep_schedule, d("2026-12-31"), d("2027-01-01"))).to be(true)
      expect(described_class.pay_date_follows_schedule?(sweep_schedule, d("2026-12-31"), d("2027-01-04"))).to be(true)
      expect(described_class.pay_date_follows_schedule?(sweep_schedule, d("2026-12-31"), d("2027-01-05"))).to be(false)
    end

    it "accepts an unconfirmed proposal only when the period recorded it" do
      set_payday_settings(spike, rule: "keep_in_calendar_year")
      expect(described_class.pay_date_follows_schedule?(spike_schedule, d("2026-12-26"), d("2026-12-31"))).to be(false)
      period = PayPeriod.new(scheduled_pay_date: d("2027-01-01"), pay_date: d("2026-12-31"), pay_date_shift_reason: "Confirmed by staff.")
      expect(described_class.pay_date_follows_schedule?(spike_schedule, d("2026-12-26"), d("2026-12-31"), pay_period: period)).to be(true)
      # A confirmed date the rule could never have chosen stays off-schedule.
      period.pay_date = d("2026-12-29")
      expect(described_class.pay_date_follows_schedule?(spike_schedule, d("2026-12-26"), d("2026-12-29"), pay_period: period)).to be(false)
    end
  end
end
