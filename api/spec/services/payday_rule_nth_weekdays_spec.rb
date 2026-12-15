# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PaydayRule with semimonthly_nth_weekdays" do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin") }

  def build_nth_schedule(weekday: 3, first: 2, second: 4, offset: 0, effective_on: Date.new(2026, 1, 1), **extra)
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: weekday,
      semimonthly_first_ordinal: first,
      semimonthly_second_ordinal: second,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: offset,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic nth-weekday schedule",
      effective_on: effective_on,
      **extra
    )
  end

  describe "year_calendar for synthetic 2nd & 4th Wednesday lag-0 company" do
    let!(:schedule) { build_nth_schedule(weekday: 3, first: 2, second: 4, offset: 0) }

    it "produces 24 pay dates in 2026 and 2027 with zero count flags and handles holidays per rule" do
      cal_2026_next = PaydayRule.year_calendar(schedule, 2026, rule: "next_business_day", calendar: "fed_and_guam")
      expect(cal_2026_next[:count]).to eq(24)
      expect(cal_2026_next[:expected_count]).to eq(24)
      expect(cal_2026_next[:flags]).to eq([])

      # Wed Nov 11, 2026 = Veterans Day (bank holiday)
      nov11_next = cal_2026_next[:pay_dates].find { |row| row[:scheduled_on] == "2026-11-11" }
      expect(nov11_next).to include(status: "shifted", pay_on: "2026-11-12", requires_confirmation: false)

      nov11_keep = PaydayRule.decide_for(schedule, Date.new(2026, 11, 11), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(nov11_keep).to have_attributes(status: "needs_decision", pay_on: Date.new(2026, 11, 12))

      nov11_no_shift = PaydayRule.decide_for(schedule, Date.new(2026, 11, 11), rule: "no_shift", calendar: "fed_and_guam")
      expect(nov11_no_shift).to have_attributes(status: "kept", pay_on: Date.new(2026, 11, 11))

      # 2027: Wed Dec 8, 2027 = Our Lady of Camarin Day (Guam bank holiday)
      cal_2027_next = PaydayRule.year_calendar(schedule, 2027, rule: "next_business_day", calendar: "fed_and_guam")
      expect(cal_2027_next[:count]).to eq(24)
      expect(cal_2027_next[:flags]).to eq([])
      dec8_next = cal_2027_next[:pay_dates].find { |row| row[:scheduled_on] == "2027-12-08" }
      expect(dec8_next).to include(status: "shifted", pay_on: "2027-12-09", requires_confirmation: false)

      dec8_keep = PaydayRule.decide_for(schedule, Date.new(2027, 12, 8), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
      expect(dec8_keep).to have_attributes(status: "needs_decision", pay_on: Date.new(2027, 12, 9))

      dec8_no_shift = PaydayRule.decide_for(schedule, Date.new(2027, 12, 8), rule: "no_shift", calendar: "fed_and_guam")
      expect(dec8_no_shift).to have_attributes(status: "kept", pay_on: Date.new(2027, 12, 8))
    end
  end

  it "auto-shifts backward cleanly on a lag-3 holiday under keep_in_calendar_year" do
    # Period ends Sunday Nov 8, 2026; nominal payday Wed Nov 11, 2026 (Veterans Day)
    schedule = build_nth_schedule(weekday: 3, first: 2, second: 4, offset: 3)
    decision = PaydayRule.decide_for(schedule, Date.new(2026, 11, 8), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
    expect(decision).to have_attributes(
      scheduled_on: Date.new(2026, 11, 11),
      pay_on: Date.new(2026, 11, 10),
      status: "shifted"
    )
  end

  it "drops year-end Dec 31, 2027 lag-0 holiday to needs_decision with year_change: true and shifts Jan 1, 2029 forward" do
    # (2, -1) Friday lag 0: Fri Dec 31, 2027 = New Year's Day 2028 observed
    fri_schedule = build_nth_schedule(weekday: 5, first: 2, second: -1, offset: 0)
    dec31 = PaydayRule.decide_for(fri_schedule, Date.new(2027, 12, 31), rule: "next_business_day", calendar: "fed_and_guam")
    expect(dec31).to have_attributes(status: "needs_decision", pay_on: Date.new(2028, 1, 3), year_change?: true)

    # (1, 3) Monday lag 0: Mon Jan 1, 2029 = New Year's Day -> shifts forward to Tue Jan 2, 2029
    company2 = create(:company, pay_frequency: "semimonthly")
    actor2 = create(:user, company: company2, role: "admin")
    mon_schedule = company2.company_pay_schedules.create!(
      frequency: "semimonthly", period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 1, semimonthly_first_ordinal: 1, semimonthly_second_ordinal: 3,
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: actor2, confirmed_at: Time.current, notes: "Synthetic 1st & 3rd Monday",
      effective_on: Date.new(2028, 1, 1)
    )
    jan1 = PaydayRule.decide_for(mon_schedule, Date.new(2029, 1, 1), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
    expect(jan1).to have_attributes(status: "shifted", pay_on: Date.new(2029, 1, 2), year_change?: false)
  end

  it "applies after_previous_regular_payday lock floor on semimonthly_nth_weekdays and safely ignores off-grid dates" do
    create(:time_tracking_source, company: company, source_type: "custom")
    schedule = build_nth_schedule(
      weekday: 3, first: 2, second: 4, offset: 3,
      time_tracking_cutoff_rule: "after_previous_regular_payday",
      time_tracking_cutoff_days: 13
    )
    # Previous regular period: Oct 12..Oct 25, 2026 (paid Oct 28, 2026) -> lock day = Oct 28 + 13 = Nov 10 -> floor = Nov 11
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 12), end_date: Date.new(2026, 10, 25),
      pay_date: Date.new(2026, 10, 28))

    # Next period ends Sun Nov 8, 2026; nominal payday Wed Nov 11 (Veterans Day); prev Tue Nov 10 < lock floor Nov 11
    decision = PaydayRule.decide_for(schedule, Date.new(2026, 11, 8), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
    expect(decision.status).to eq("needs_decision")
    expect(decision.floor_on).to eq(Date.new(2026, 11, 11))

    # Off-grid period_end does not crash when period_start returns nil
    expect {
      PaydayRule.decide_for(schedule, Date.new(2026, 11, 7), rule: "keep_in_calendar_year", calendar: "fed_and_guam")
    }.not_to raise_error
  end
end
