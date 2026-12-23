# frozen_string_literal: true

require "rails_helper"

# Step 1a of docs/design/CORRECTIVE_PAYCHECK_MULTI_RATE_2026-12-21.md. The
# preview-parity checks run on the preview's own fixtures through the
# :workweek_regular_rate_parity hook (spec/support/workweek_regular_rate_parity.rb);
# the examples here pin the design's worked examples to the cent and the exact
# Rational handling of exact_seconds.
RSpec.describe Timekeeping::WorkweekRegularRate do
  # Sunday Jan 10 2027 starts the workweek; Jan 10-16 are Sunday-Saturday.
  let(:ww_start) { Date.new(2027, 1, 10) }
  let(:whole_week) { Date.new(2027, 1, 1)..Date.new(2027, 1, 31) }
  let(:rate_ids) { { 20 => 101, 30 => 102 } }

  def hours(value) = (value.to_r * 3600).to_i

  # days: [[date, [[rate, hours], ...]], ...]. Allocates the workweek, then
  # apportions each day across its rates by the hours worked at each.
  def resolve(days, period:, ww: ww_start, weekly_threshold_hours: 40)
    alloc = described_class.allocate(
      day_entries: days.map do |date, parts|
        seconds = parts.sum { |_rate, h| hours(h) }
        { work_date: date, exact_seconds: "#{seconds}/1", reported_seconds: seconds, exempt: false }
      end,
      weekly_threshold_seconds: weekly_threshold_hours * 3600
    )
    days.flat_map do |date, parts|
      day = alloc[:days].fetch(date)
      described_class.apportion_day(
        work_date: date, workweek_started_on: ww, in_period: period.cover?(date),
        worked_seconds: day[:worked_seconds], overtime_seconds: day[:overtime_seconds],
        day_rates: parts.map { |rate, h| [ rate.to_d, "$#{rate}", rate_ids.fetch(rate), hours(h) ] }
      )
    end
  end

  def price(entries, period:, ww: ww_start)
    described_class.price_workweek(
      workweek_started_on: ww, entries: entries, period_start_date: period.begin,
      mixed: described_class.mixed_workweek?(entries)
    )
  end

  def on(day) = Date.new(2027, 1, day)

  def by_rate(entries, field)
    entries.group_by { |e| e[:rate].to_i }.transform_values { |list| Rational(list.sum { |e| e[field] }, 3600) }
  end

  describe "§5 Case A: no overtime on the original, late +8 h at $20" do
    let(:original) do
      [ [ on(11), [ [ 20, 8 ] ] ], [ on(12), [ [ 20, 8 ] ] ], [ on(13), [ [ 20, 8 ] ] ], [ on(14), [ [ 20, 8 ] ] ],
        [ on(15), [ [ 30, 8 ] ] ] ]
    end

    it "prices the original at $880.00 with no premium" do
      priced = price(resolve(original, period: whole_week), period: whole_week)
      expect(priced[:gross_pay]).to eq(BigDecimal("880.00"))
      expect(priced[:overtime_premium_pay]).to eq(0)
      expect(priced[:calculation]["calculation_method"]).to eq("weighted_average_29_cfr_778_115")
    end

    it "owes $1,126.67 with the late shift last in the week: all overtime at $20" do
      entries = resolve(original + [ [ on(16), [ [ 20, 8 ] ] ] ], period: whole_week)
      priced = price(entries, period: whole_week)

      expect(described_class.weighted_regular_rate(entries)).to eq(Rational(1040, 48))
      expect(priced[:calculation]["effective_regular_rate"]).to eq(21.6667)
      expect(priced[:straight_time_pay]).to eq(BigDecimal("1040.00"))
      expect(priced[:overtime_premium_pay]).to eq(BigDecimal("86.67"))
      expect(priced[:gross_pay]).to eq(BigDecimal("1126.67"))
      expect(priced[:gross_pay] - BigDecimal("880.00")).to eq(BigDecimal("246.67"))
      expect(by_rate(entries, :overtime_seconds)).to eq(20 => 8, 30 => 0)
      expect(priced[:overtime_pay]).to eq(BigDecimal("246.67"))
    end

    it "moves the overtime onto the $30 shift when that shift is last" do
      days = [ [ on(10), [ [ 20, 8 ] ] ] ] + original.reject { |date, _| date == on(15) } + [ [ on(16), [ [ 30, 8 ] ] ] ]
      entries = resolve(days, period: whole_week)
      priced = price(entries, period: whole_week)

      expect(priced[:gross_pay]).to eq(BigDecimal("1126.67"))
      expect(by_rate(entries, :regular_seconds)).to eq(20 => 40, 30 => 0)
      expect(by_rate(entries, :overtime_seconds)).to eq(20 => 0, 30 => 8)
      # Regular @ $20 +$160.00, regular @ $30 -$240.00, overtime @ $30 +$326.67.
      expect(priced[:regular_pay]).to eq(BigDecimal("800.00"))
      expect(priced[:overtime_pay]).to eq(BigDecimal("326.67"))
    end

    it "is not the flat fallback ($20 x 1.5 on 8 h = $240.00, $6.67 short)" do
      priced = price(resolve(original + [ [ on(16), [ [ 20, 8 ] ] ] ], period: whole_week), period: whole_week)
      expect(priced[:gross_pay] - BigDecimal("880.00") - BigDecimal("240.00")).to eq(BigDecimal("6.67"))
    end
  end

  describe "§5 Case B: overtime already paid on the original" do
    let(:original) do
      [ [ on(10), [ [ 20, 4 ] ] ], [ on(11), [ [ 20, 8 ] ] ], [ on(12), [ [ 20, 8 ] ] ], [ on(13), [ [ 20, 8 ] ] ],
        [ on(14), [ [ 20, 8 ] ] ], [ on(15), [ [ 30, 8 ] ] ] ]
    end

    it "prices 44 h at $1,003.64 and 52 h at $1,249.23: a $245.59 correction" do
      before_priced = price(resolve(original, period: whole_week), period: whole_week)
      after_priced = price(resolve(original + [ [ on(16), [ [ 20, 8 ] ] ] ], period: whole_week), period: whole_week)

      expect(before_priced[:calculation]["effective_regular_rate"]).to eq(21.8182)
      expect(before_priced[:overtime_premium_pay]).to eq(BigDecimal("43.64"))
      expect(before_priced[:gross_pay]).to eq(BigDecimal("1003.64"))
      expect(after_priced[:calculation]["effective_regular_rate"]).to eq(21.5385)
      expect(after_priced[:overtime_premium_pay]).to eq(BigDecimal("129.23"))
      expect(after_priced[:gross_pay]).to eq(BigDecimal("1249.23"))
      expect(after_priced[:gross_pay] - before_priced[:gross_pay]).to eq(BigDecimal("245.59"))
    end

    it "includes the -$0.56 retro change on the 4 overtime hours already paid" do
      new_hours_only = described_class.overtime_premium(Rational(1120, 52), hours(8)).to_d(12).round(2)
      expect(new_hours_only).to eq(BigDecimal("86.15"))
      expect(BigDecimal("160.00") + new_hours_only - BigDecimal("245.59")).to eq(BigDecimal("0.56"))
    end
  end

  describe "§4.4: a workweek spanning two pay periods" do
    let(:period_one) { Date.new(2027, 1, 1)..Date.new(2027, 1, 15) }
    let(:period_two) { Date.new(2027, 1, 16)..Date.new(2027, 1, 31) }
    # Workweek Jan 12-18 (Tuesday start).
    let(:ww) { Date.new(2027, 1, 12) }
    let(:paid) do
      [ [ on(12), [ [ 20, 8 ] ] ], [ on(13), [ [ 20, 8 ] ] ], [ on(14), [ [ 20, 8 ] ] ], [ on(15), [ [ 20, 8 ] ] ],
        [ on(16), [ [ 30, 8 ] ] ], [ on(17), [ [ 30, 8 ] ] ] ]
    end
    let(:with_late_day) { paid.map { |date, parts| date == on(13) ? [ date, [ [ 20, 16 ] ] ] : [ date, parts ] } }

    it "prices Period 2 at $573.33 before the late day and $662.86 after it" do
      before_p2 = price(resolve(paid, period: period_two, ww: ww), period: period_two, ww: ww)
      after_p2 = price(resolve(with_late_day, period: period_two, ww: ww), period: period_two, ww: ww)

      expect(before_p2[:calculation]["period_overtime_seconds"]).to eq(hours(8))
      expect(before_p2[:gross_pay]).to eq(BigDecimal("573.33"))
      expect(after_p2[:calculation]["period_overtime_seconds"]).to eq(hours(16))
      expect(after_p2[:overtime_premium_pay]).to eq(BigDecimal("182.86"))
      expect(after_p2[:gross_pay]).to eq(BigDecimal("662.86"))
      expect(after_p2[:gross_pay] - before_p2[:gross_pay]).to eq(BigDecimal("89.53"))
    end

    it "conserves cents: Period 1 plus Period 2 equals the whole workweek" do
      [ paid, with_late_day ].each do |days|
        p1 = price(resolve(days, period: period_one, ww: ww), period: period_one, ww: ww)
        p2 = price(resolve(days, period: period_two, ww: ww), period: period_two, ww: ww)
        whole = price(resolve(days, period: whole_week, ww: ww), period: whole_week, ww: ww)
        expect(p1[:gross_pay] + p2[:gross_pay]).to eq(whole[:gross_pay])
      end
      whole_after = price(resolve(with_late_day, period: whole_week, ww: ww), period: whole_week, ww: ww)
      expect(whole_after[:gross_pay]).to eq(BigDecimal("1462.86"))
    end

    it "reports a prior-period true-up when overtime before the period was paid at a partial-week rate" do
      # Period 2 starts Jan 15: Jan 12-14 hold 4 h of overtime at $20 only.
      days = [ [ on(12), [ [ 20, 14 ] ] ], [ on(13), [ [ 20, 14 ] ] ], [ on(14), [ [ 20, 16 ] ] ], [ on(15), [ [ 30, 8 ] ] ] ]
      period = Date.new(2027, 1, 15)..Date.new(2027, 1, 31)
      priced = price(resolve(days, period: period, ww: ww), period: period, ww: ww)

      # Week: $880 + $240 = $1,120 over 52 h. Before Jan 15: 44 h at $20, 4 h OT.
      expect(priced[:calculation]).to include(
        "prior_period_overtime_hours" => 4.0, "prior_period_partial_regular_rate" => 20.0,
        "prior_period_ot_true_up" => 3.08, "prior_period_ot_true_up_applied_to_gross" => false
      )
    end
  end

  describe "exact_seconds" do
    it "round-trips a Rational exactly through the \"numerator/denominator\" string" do
      [ Rational(86_399, 3), Rational(1, 7), 0r, Rational(-5, 2), 28_800r ].each do |value|
        encoded = described_class.encode_exact_seconds(value)
        expect(encoded).to eq("#{value.numerator}/#{value.denominator}")
        expect(described_class.decode_exact_seconds(encoded)).to eql(value)
      end
      expect(described_class.decode_exact_seconds(28_800)).to eql(28_800r)
    end

    it "refuses forms that can lose the exact value" do
      [ 28_800.5, BigDecimal("28800.5"), "28800.5", "1/0", "", nil, "1/3 " ].each do |value|
        expect { described_class.decode_exact_seconds(value) }.to raise_error(ArgumentError)
      end
    end

    it "allocates fractional exact seconds exactly as the allocator does from the Rational" do
      days = [
        { work_date: on(10), exact_seconds: Rational(52_201, 2), reported_seconds: 26_101, exempt: false },
        { work_date: on(11), exact_seconds: Rational(86_401, 3), reported_seconds: 28_800, exempt: false },
        { work_date: on(12), exact_seconds: Rational(345_607, 7), reported_seconds: 49_372, exempt: false },
        { work_date: on(13), exact_seconds: Rational(100_801, 3), reported_seconds: 33_600, exempt: false }
      ]
      direct = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
        day_entries: days, weekly_threshold_seconds: 144_000, daily_threshold_seconds: 36_000
      )
      encoded = days.map { |day| day.merge(exact_seconds: described_class.encode_exact_seconds(day[:exact_seconds])) }
      ours = described_class.allocate(day_entries: encoded, weekly_threshold_seconds: 144_000, daily_threshold_seconds: 36_000)

      expect(ours).to eq(direct)
      expect(ours[:exact_overtime_seconds]).to be_a(Rational)
      expect(ours[:exact_overtime_seconds].denominator).not_to eq(1)
    end

    it "gives a different split when the exact value is rounded to a float first" do
      days = [
        { work_date: on(10), exact_seconds: Rational(144_001, 3), reported_seconds: 48_000, exempt: false },
        { work_date: on(11), exact_seconds: Rational(144_001, 3), reported_seconds: 48_000, exempt: false },
        { work_date: on(12), exact_seconds: Rational(144_001, 3), reported_seconds: 48_000, exempt: false }
      ]
      exact = described_class.allocate(day_entries: days, weekly_threshold_seconds: 144_000)
      lossy = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
        day_entries: days.map { |day| day.merge(exact_seconds: day[:exact_seconds].to_f.round(0)) }, weekly_threshold_seconds: 144_000
      )
      expect(exact[:exact_overtime_seconds]).not_to eq(lossy[:exact_overtime_seconds])
    end
  end

  describe ".split_seconds" do
    it "splits by largest remainder, giving ties to the earlier weight" do
      expect(described_class.split_seconds(10, [ 1, 1, 1 ])).to eq([ 4, 3, 3 ])
      expect(described_class.split_seconds(3600, [ 1800, 900, 900 ])).to eq([ 1800, 900, 900 ])
      expect(described_class.split_seconds(7, [ 0, 0 ])).to eq([ 7, 0 ])
      expect(described_class.split_seconds(0, [ 5, 3 ])).to eq([ 0, 0 ])
    end
  end

  describe ".apportion_day" do
    it "keeps each rate's worked share and splits the day's overtime in proportion" do
      entries = described_class.apportion_day(
        work_date: on(15), workweek_started_on: ww_start, in_period: true, worked_seconds: 36_000, overtime_seconds: 7_201,
        day_rates: [ [ BigDecimal("20"), "$20", 101, 24_000 ], [ BigDecimal("30"), "$30", 102, 12_000 ] ]
      )
      expect(entries.map { |e| e.slice(:employee_wage_rate_id, :worked_seconds, :regular_seconds, :overtime_seconds) }).to eq([
        { employee_wage_rate_id: 101, worked_seconds: 24_000, regular_seconds: 19_199, overtime_seconds: 4_801 },
        { employee_wage_rate_id: 102, worked_seconds: 12_000, regular_seconds: 9_600, overtime_seconds: 2_400 }
      ])
    end
  end

  describe ".price" do
    it "prices each workweek on its own rate and totals the period (29 CFR 778.104)" do
      period = Date.new(2027, 1, 10)..Date.new(2027, 1, 23)
      week_one = resolve([ [ on(10), [ [ 20, 10 ] ] ], [ on(11), [ [ 30, 10 ] ] ] ], period: period)
      week_two = resolve([ [ on(17), [ [ 30, 45 ] ] ] ], period: period, ww: on(17))
      calcs, totals = described_class.price(
        resolved_by_ww: { on(17) => week_two, ww_start => week_one }, period_start_date: period.begin,
        mixed_workweek_starts: [ ww_start ]
      )

      expect(calcs.map { |c| [ c["workweek_started_on"], c["calculation_method"], c["effective_regular_rate"], c["period_gross_pay"] ] }).to eq([
        [ "2027-01-10", "weighted_average_29_cfr_778_115", 25.0, 500.0 ],
        [ "2027-01-17", "single_rate", 30.0, 1425.0 ]
      ])
      expect(totals[:gross_pay]).to eq(BigDecimal("1925.00"))
      expect(totals[:overtime_premium_pay]).to eq(BigDecimal("75.00"))
    end

    it "prices a contractor's mixed workweek at straight time only once there is no overtime" do
      entries = resolve([ [ on(10), [ [ 20, 10 ] ] ], [ on(11), [ [ 30, 10 ] ] ] ], period: whole_week)
      priced = described_class.price_workweek(workweek_started_on: ww_start, entries: entries,
        period_start_date: whole_week.begin, mixed: true, contractor: true)
      expect(priced[:calculation]["calculation_method"]).to eq("contractor_straight_time")
      expect(priced[:gross_pay]).to eq(BigDecimal("500.00"))
    end
  end

  describe "edge cases" do
    it "prices a 0-hour workweek at nothing, with no regular rate" do
      entries = resolve([ [ on(10), [ [ 20, 0 ] ] ] ], period: whole_week)
      priced = price(entries, period: whole_week)

      expect(described_class.weighted_regular_rate(entries)).to eql(0r)
      expect(priced[:gross_pay]).to eq(0)
      expect(priced[:calculation]).to include("calculation_method" => "single_rate", "effective_regular_rate" => nil,
        "workweek_worked_seconds" => 0, "period_gross_pay" => 0.0)
    end

    it "doesn't count a 0-hour entry at a second rate as mixed-rate, unless nothing was worked" do
      worked = resolve([ [ on(10), [ [ 20, 8 ], [ 30, 0 ] ] ] ], period: whole_week)
      expect(worked.map { |e| [ e[:rate].to_i, e[:worked_seconds] ] }).to eq([ [ 20, hours(8) ], [ 30, 0 ] ])
      expect(described_class.mixed_workweek?(worked)).to be(false)
      expect(price(worked, period: whole_week)[:calculation]["calculation_method"]).to eq("single_rate")

      nothing = resolve([ [ on(10), [ [ 20, 0 ], [ 30, 0 ] ] ] ], period: whole_week)
      expect(described_class.mixed_workweek?(nothing)).to be(true)
    end

    it "gives exempt days no overtime, and refuses a workweek mixing exempt and nonexempt days" do
      exempt_days = (10..15).map { |day| { work_date: on(day), exact_seconds: "36000/1", reported_seconds: 36_000, exempt: true } }
      alloc = described_class.allocate(day_entries: exempt_days, weekly_threshold_seconds: 144_000, daily_threshold_seconds: 28_800)
      expect(alloc).to include(worked_seconds: 216_000, regular_seconds: 216_000, overtime_seconds: 0, exact_overtime: false)

      mixed = exempt_days.first(2) + [ exempt_days.last.merge(exempt: false) ]
      expect { described_class.allocate(day_entries: mixed, weekly_threshold_seconds: 144_000) }
        .to raise_error(ArgumentError, /mixed_exemption_workweek/)
    end

    it "reports a negative prior-period true-up when the later days lower the weighted rate" do
      ww = Date.new(2027, 1, 12)
      days = [ [ on(12), [ [ 30, 14 ] ] ], [ on(13), [ [ 30, 14 ] ] ], [ on(14), [ [ 30, 16 ] ] ], [ on(15), [ [ 20, 8 ] ] ] ]
      period = Date.new(2027, 1, 15)..Date.new(2027, 1, 31)
      priced = price(resolve(days, period: period, ww: ww), period: period, ww: ww)

      # Week: $1,320 + $160 = $1,480 over 52 h ($28.4615). Before Jan 15: 44 h
      # at $30 with 4 h OT, premium $60.00 at $30 but $56.92 at the week's rate.
      expect(priced[:calculation]).to include(
        "effective_regular_rate" => 28.4615, "prior_period_overtime_hours" => 4.0,
        "prior_period_partial_regular_rate" => 30.0, "prior_period_ot_true_up" => -3.08
      )
    end
  end

  describe ".rate_segments" do
    it "gives one row per workweek and rate, for worked entries only" do
      period = Date.new(2027, 1, 12)..Date.new(2027, 1, 25)
      entries = resolve([ [ on(10), [ [ 20, 8 ] ] ], [ on(12), [ [ 30, 8 ] ] ], [ on(13), [ [ 20, 4 ], [ 30, 4 ] ] ],
        [ on(14), [ [ 30, 0 ] ] ] ], period: period)

      expect(described_class.rate_segments({ ww_start => entries })).to eq([
        { "workweek_started_on" => "2027-01-10", "rate" => 20.0, "label" => "$20", "employee_wage_rate_id" => 101,
          "workweek_worked_seconds" => hours(12), "workweek_worked_hours" => 12.0, "workweek_straight_time_pay" => 240.0,
          "period_worked_seconds" => hours(4), "period_worked_hours" => 4.0, "period_overtime_seconds" => 0,
          "period_straight_time_pay" => 80.0, "dates" => [ "2027-01-10", "2027-01-13" ] },
        { "workweek_started_on" => "2027-01-10", "rate" => 30.0, "label" => "$30", "employee_wage_rate_id" => 102,
          "workweek_worked_seconds" => hours(12), "workweek_worked_hours" => 12.0, "workweek_straight_time_pay" => 360.0,
          "period_worked_seconds" => hours(12), "period_worked_hours" => 12.0, "period_overtime_seconds" => 0,
          "period_straight_time_pay" => 360.0, "dates" => [ "2027-01-12", "2027-01-13" ] }
      ])
    end
  end
end
