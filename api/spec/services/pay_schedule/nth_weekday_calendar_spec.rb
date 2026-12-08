# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaySchedule::NthWeekdayCalendar do
  def build_schedule(weekday: 3, first: 2, second: 4, offset: 0, period_rule: "semimonthly_nth_weekdays", pay_date_rule: "days_after_period_end")
    CompanyPaySchedule.new(
      frequency: "semimonthly",
      period_rule: period_rule,
      pay_date_rule: pay_date_rule,
      pay_date_offset_days: offset,
      semimonthly_weekday: weekday,
      semimonthly_first_ordinal: first,
      semimonthly_second_ordinal: second
    )
  end

  describe "exhaustive 2025-2045 invariants across all 7 weekdays and 5 allowed ordinal pairs" do
    let(:allowed_pairs) { [ [ 1, 3 ], [ 2, 4 ], [ 2, -1 ], [ 1, 4 ], [ 1, -1 ] ] }

    it "produces strictly 2 nominal paydays/month (24/year), contiguous gap-free periods, and 7-day multiples" do
      (0..6).each do |weekday|
        allowed_pairs.each do |first_ord, second_ord|
          schedule = build_schedule(weekday: weekday, first: first_ord, second: second_ord, offset: 0)
          allowed_lengths = described_class.allowed_period_lengths(first_ord, second_ord)

          (2025..2045).each do |year|
            month_paydays = (1..12).map do |month|
              dates = described_class.nominal_paydays_for_month(year, month, weekday: weekday,
                first_ordinal: first_ord, second_ordinal: second_ord)
              expect(dates.size).to eq(2)
              expect(dates.first.month).to eq(month)
              expect(dates.last.month).to eq(month)
              expect(dates.first.wday).to eq(weekday)
              expect(dates.last.wday).to eq(weekday)
              expect(dates.last - dates.first).to be >= 14
              dates
            end
            expect(month_paydays.flatten.size).to eq(24)
          end

          ends = described_class.period_ends(schedule, from: Date.new(2025, 1, 1), to: Date.new(2045, 12, 31))
          expect(ends.size).to eq(21 * 24)
          ends.each_cons(2) do |prev_end, next_end|
            next_start = described_class.period_start_for(schedule, next_end)
            expect(next_start).to eq(prev_end + 1)
            span = (next_end - next_start).to_i + 1
            expect(span % 7).to eq(0)
            expect(allowed_lengths).to include(span)
          end
        end
      end
    end
  end

  describe "golden 2026-2027 table for synthetic 2nd & 4th Wednesday lag-0 schedule" do
    let(:schedule) { build_schedule(weekday: 3, first: 2, second: 4, offset: 0) }

    let(:expected_2026_periods) do
      [
        [ Date.new(2025, 12, 25), Date.new(2026, 1, 14), 21 ],
        [ Date.new(2026, 1, 15), Date.new(2026, 1, 28), 14 ],
        [ Date.new(2026, 1, 29), Date.new(2026, 2, 11), 14 ],
        [ Date.new(2026, 2, 12), Date.new(2026, 2, 25), 14 ],
        [ Date.new(2026, 2, 26), Date.new(2026, 3, 11), 14 ],
        [ Date.new(2026, 3, 12), Date.new(2026, 3, 25), 14 ],
        [ Date.new(2026, 3, 26), Date.new(2026, 4, 8), 14 ],
        [ Date.new(2026, 4, 9), Date.new(2026, 4, 22), 14 ],
        # Apr has 5 Wednesdays (Apr 29) -> folded into May's 1st period (21 days)
        [ Date.new(2026, 4, 23), Date.new(2026, 5, 13), 21 ],
        [ Date.new(2026, 5, 14), Date.new(2026, 5, 27), 14 ],
        [ Date.new(2026, 5, 28), Date.new(2026, 6, 10), 14 ],
        [ Date.new(2026, 6, 11), Date.new(2026, 6, 24), 14 ],
        [ Date.new(2026, 6, 25), Date.new(2026, 7, 8), 14 ],
        [ Date.new(2026, 7, 9), Date.new(2026, 7, 22), 14 ],
        # Jul has 5 Wednesdays (Jul 29) -> folded into Aug's 1st period (21 days)
        [ Date.new(2026, 7, 23), Date.new(2026, 8, 12), 21 ],
        [ Date.new(2026, 8, 13), Date.new(2026, 8, 26), 14 ],
        [ Date.new(2026, 8, 27), Date.new(2026, 9, 9), 14 ],
        [ Date.new(2026, 9, 10), Date.new(2026, 9, 23), 14 ],
        # Sep has 5 Wednesdays (Sep 30) -> folded into Oct's 1st period (21 days)
        [ Date.new(2026, 9, 24), Date.new(2026, 10, 14), 21 ],
        [ Date.new(2026, 10, 15), Date.new(2026, 10, 28), 14 ],
        [ Date.new(2026, 10, 29), Date.new(2026, 11, 11), 14 ],
        [ Date.new(2026, 11, 12), Date.new(2026, 11, 25), 14 ],
        [ Date.new(2026, 11, 26), Date.new(2026, 12, 9), 14 ],
        [ Date.new(2026, 12, 10), Date.new(2026, 12, 23), 14 ]
      ]
    end

    it "matches all 24 periods of 2026 and handles 5-Wednesday months and Dec->Jan 2027 rollover" do
      ends_2026 = described_class.period_ends(schedule, from: Date.new(2026, 1, 1), to: Date.new(2026, 12, 31))
      expect(ends_2026.size).to eq(24)

      actual_2026 = ends_2026.map do |end_date|
        start_date = described_class.period_start_for(schedule, end_date)
        [ start_date, end_date, (end_date - start_date).to_i + 1 ]
      end
      expect(actual_2026).to eq(expected_2026_periods)

      # Dec 2026 has 5 Wednesdays (Dec 30) -> Jan 2027 1st period is 21 days crossing year boundary
      ends_2027 = described_class.period_ends(schedule, from: Date.new(2027, 1, 1), to: Date.new(2027, 12, 31))
      expect(ends_2027.size).to eq(24)
      expect(ends_2027.first).to eq(Date.new(2027, 1, 13))
      expect(described_class.period_start_for(schedule, Date.new(2027, 1, 13))).to eq(Date.new(2026, 12, 24))
      expect(ends_2027.second).to eq(Date.new(2027, 1, 27))
      expect(described_class.period_start_for(schedule, Date.new(2027, 1, 27))).to eq(Date.new(2027, 1, 14))
    end

    it "maps a 5th Wednesday via period_containing into next month's 21-day period" do
      expect(described_class.period_containing(schedule, Date.new(2026, 4, 29)))
        .to eq([ Date.new(2026, 4, 23), Date.new(2026, 5, 13) ])
      expect(described_class.period_containing(schedule, Date.new(2026, 12, 30)))
        .to eq([ Date.new(2026, 12, 24), Date.new(2027, 1, 13) ])
    end
  end

  describe "non-zero lag (offset = 5, 2nd & 4th Friday paid 5 days after Sunday period end)" do
    let(:schedule) { build_schedule(weekday: 5, first: 2, second: 4, offset: 5) }

    it "derives Sunday period ends so scheduled_pay_date_for returns the exact 2nd/4th Friday" do
      # Jan 2026: 2nd Fri = Jan 9, 4th Fri = Jan 23 -> period ends Jan 4 and Jan 18
      ends = described_class.period_ends(schedule, from: Date.new(2026, 1, 1), to: Date.new(2026, 1, 31))
      expect(ends).to eq([ Date.new(2026, 1, 4), Date.new(2026, 1, 18) ])
      ends.each do |period_end|
        expect(period_end.wday).to eq(0)
        nominal = schedule.scheduled_pay_date_for(period_end)
        expect(nominal.wday).to eq(5)
      end
      expect(schedule.scheduled_pay_date_for(Date.new(2026, 1, 4))).to eq(Date.new(2026, 1, 9))
      expect(described_class.period_start_for(schedule, Date.new(2026, 1, 4))).to eq(Date.new(2025, 12, 22))
    end

    it "handles a Dec period_end whose nominal payday lands in January (1st & 3rd Friday, offset 5)" do
      # Jan 2026 1st Friday = Jan 2, 2026 -> period_end = Dec 28, 2025
      first_third_fri = build_schedule(weekday: 5, first: 1, second: 3, offset: 5)
      expect(described_class.period_ends(first_third_fri, from: Date.new(2025, 12, 1), to: Date.new(2026, 1, 31)))
        .to include(Date.new(2025, 12, 28))
      expect(first_third_fri.scheduled_pay_date_for(Date.new(2025, 12, 28))).to eq(Date.new(2026, 1, 2))
      expect(described_class.period_start_for(first_third_fri, Date.new(2025, 12, 28))).to eq(Date.new(2025, 12, 15))
      expect(described_class.period_containing(first_third_fri, Date.new(2025, 12, 25)))
        .to eq([ Date.new(2025, 12, 15), Date.new(2025, 12, 28) ])
    end
  end

  it "returns nil from period_start_for for off-grid dates" do
    schedule = build_schedule(weekday: 3, first: 2, second: 4, offset: 0)
    # 1st Wednesday of Oct 2026 (off-grid) and 5th Wednesday of Apr 2026 (off-grid)
    expect(described_class.period_start_for(schedule, Date.new(2026, 10, 7))).to be_nil
    expect(described_class.period_start_for(schedule, Date.new(2026, 4, 29))).to be_nil
    expect(described_class.period_start_for(schedule, Date.new(2026, 10, 15))).to be_nil
  end

  it "formats plain rule descriptions" do
    expect(described_class.describe_rule(build_schedule(weekday: 3, first: 2, second: 4))).to eq("2nd and 4th Wednesday")
    expect(described_class.describe_rule(build_schedule(weekday: 5, first: 2, second: -1))).to eq("2nd and last Friday")
  end
end
