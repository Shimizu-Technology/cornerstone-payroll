# frozen_string_literal: true

require "rails_helper"

# Dec 23 walkthrough QA: separate short entries must not read as a long split
# shift or a missed meal. § 3107(b) (split shifts within 14 consecutive hours)
# applies to one workday's shifts; the 5-hour meal flag needs more than 5 hours
# worked in a row without a 30-minute meal or 30-minute off-clock gap.
RSpec.describe Timekeeping::PolicyEvaluator do
  let(:guam) { Time.find_zone!("Pacific/Guam") }

  def at(hour, minute = 0, day: 21)
    guam.local(2026, 12, day, hour, minute, 0)
  end

  # minimum: the meal minimum the break recorded (1800 before Dec 26, 2026; 0 since, so any relieved lunch is unpaid).
  def meal(started_at, seconds, minimum: 1800)
    paid = seconds < minimum
    TimekeepingBreak.new(
      break_type: "unpaid_meal", status: "completed", started_at: started_at, ended_at: started_at + seconds,
      duration_seconds: seconds, paid: paid, fully_relieved: !paid, qualifying_unpaid_meal: !paid
    )
  end

  def shift(id, from, to, breaks: [], corrected: false, unpaid: nil)
    in_date = PayrollBusinessClock.date_for(from)
    unpaid ||= breaks.reject(&:paid?).sum(&:duration_seconds)
    Timekeeping::ShiftReview::EffectiveShiftProxy.new(
      id: id, company_id: 1, clock_subject_id: 1, status: to ? "completed" : "working", entry_source: "phone",
      clocked_in_at: from, clocked_out_at: to, clock_in_work_date: in_date,
      clock_out_work_date: to && PayrollBusinessClock.date_for(to), workweek_started_on: in_date - in_date.wday,
      timezone: "Pacific/Guam", worked_seconds: to ? (to - from).to_i - unpaid : 0, paid_break_seconds: 0,
      unpaid_break_seconds: unpaid, breaks: breaks, shift_exceptions: [], corrected: corrected,
      corrected_unpaid_meal_intervals: []
    )
  end

  def summary(target, related)
    described_class.shift_policy_summary(
      shift: target, breaks: target.breaks, exceptions: [], related_shifts: related, now: at(23, 0, day: 23)
    )
  end

  def missed_meal?(result)
    result["meal_required"] && !result["qualifying_unpaid_meal_taken"] && !result["meal_waiver_effective"]
  end

  describe "long day (split shift over 14 hours)" do
    it "does not pair a logged morning entry with the next day's shift" do
      logged = shift(1, at(9), at(11, 30))
      next_day = shift(2, at(8, day: 22), at(17, day: 22), breaks: [ meal(at(12, day: 22), 1800) ])

      [ logged, next_day ].each do |target|
        result = summary(target, [ logged, next_day ])
        expect(result["split_shift_detected"]).to be(false)
        expect(result["split_shift_exceeds_14_hours"]).to be(false)
      end
    end

    it "does not report Monday 9-5 and Tuesday 8-4 as a 31-hour overnight split shift" do
      monday = shift(1, at(9), at(17))
      tuesday = shift(2, at(8, day: 22), at(16, day: 22))

      [ monday, tuesday ].each do |target|
        result = summary(target, [ monday, tuesday ])
        expect(result["split_shift_detected"]).to be(false)
        expect(result["split_shift_span_seconds"]).to be_nil
        expect(result["overnight_split_shift"]).to be(false)
      end
      split = described_class.split_shift_analysis(shift: monday, related_shifts: [ monday, tuesday ], now: at(23, 0, day: 23))
      expect(split[:pairs]).to be_empty
    end

    it "keeps the real over-14-hour split when the next day's shift starts within 24 hours" do
      early = shift(1, at(6), at(8))
      late = shift(2, at(19), at(21))
      next_day = shift(3, at(5, 30, day: 22), at(13, 30, day: 22))
      all = [ early, late, next_day ]

      early_result = summary(early, all)
      expect(early_result["split_shift_exceeds_14_hours"]).to be(true)
      expect(early_result["split_shift_span_seconds"]).to eq(15 * 3600)
      expect(early_result["overnight_split_shift"]).to be(false)
      early_split = described_class.split_shift_analysis(shift: early, related_shifts: all, now: at(23, 0, day: 23))
      expect(early_split[:related_shift_id]).to eq(2)
      expect(early_split[:pairs].map { |pair| pair[:related_shift_id] }).to eq([ 2 ])

      late_split = described_class.split_shift_analysis(shift: late, related_shifts: all, now: at(23, 0, day: 23))
      expect(late_split[:pairs].map { |pair| pair[:related_shift_id] }).to eq([ 1 ])
      expect(summary(next_day, all)["split_shift_detected"]).to be(false)
    end

    it "still pairs a genuine overnight split that resumes after midnight" do
      evening = shift(1, at(18), at(22))
      after_midnight = shift(2, at(0, 30, day: 22), at(2, 30, day: 22))

      [ evening, after_midnight ].each do |target|
        result = summary(target, [ evening, after_midnight ])
        expect(result["split_shift_detected"]).to be(true)
        expect(result["overnight_split_shift"]).to be(true)
        expect(result["split_shift_span_seconds"]).to eq(8.5 * 3600)
        expect(result["split_shift_exceeds_14_hours"]).to be(false)
      end
    end

    it "does not chain the next evening onto a workday through its after-midnight continuation" do
      evening = shift(1, at(18), at(22))
      after_midnight = shift(2, at(0, 30, day: 22), at(2, 30, day: 22))
      next_evening = shift(3, at(17, day: 22), at(22, day: 22))
      all = [ evening, after_midnight, next_evening ]

      groups = described_class.split_workday_groups(all, now: at(23, 0, day: 23))
      expect(groups.values).to eq([ 0, 0, 1 ])
      all.each { |target| expect(summary(target, all)["split_shift_exceeds_14_hours"]).to be(false) }
      expect(summary(next_evening, all)["split_shift_detected"]).to be(false)
    end

    it "does not let a stale open shift pull later logged days into one workday" do
      stale_open = shift(1, at(9), nil)
      tuesday = shift(2, at(8, day: 22), at(10, day: 22))
      wednesday = shift(3, at(7, day: 23), at(17, day: 23))
      all = [ stale_open, tuesday, wednesday ]

      groups = described_class.split_workday_groups(all, now: at(23, 0, day: 23))
      expect(groups.values.uniq.size).to eq(3)
      expect(summary(wednesday, all)["split_shift_detected"]).to be(false)
      expect(summary(wednesday, all)["split_shift_exceeds_14_hours"]).to be(false)
    end

    it "does not flag two short entries on one day that sit inside 14 hours" do
      morning = shift(1, at(7), at(8, 30))
      evening = shift(2, at(17), at(18, 30))

      result = summary(evening, [ morning, evening ])
      expect(result["split_shift_exceeds_14_hours"]).to be(false)
      expect(result["split_shift_span_seconds"]).to eq(11.5 * 3600)
    end

    it "still flags one workday's split shifts that spread over 14 hours" do
      morning = shift(1, at(6), at(7, 30))
      night = shift(2, at(18), at(21))

      [ morning, night ].each do |target|
        expect(summary(target, [ morning, night ])["split_shift_exceeds_14_hours"]).to be(true)
      end
    end

    it "still flags an evening shift that continues after midnight as the same workday" do
      morning = shift(1, at(6), at(8))
      evening = shift(2, at(19, 30), at(21, 30))
      after_midnight = shift(3, at(0, day: 22), at(2, day: 22))

      result = summary(after_midnight, [ morning, evening, after_midnight ])
      expect(result["split_shift_exceeds_14_hours"]).to be(true)
      expect(result["split_shift_span_seconds"]).to eq(20 * 3600)
    end

    it "does not pair two night shifts separated by a day's rest" do
      first_night = shift(1, at(22), at(6, day: 22))
      second_night = shift(2, at(21, 30, day: 22), at(5, 30, day: 23))

      expect(summary(second_night, [ first_night, second_night ])["split_shift_exceeds_14_hours"]).to be(false)
    end
  end

  describe "a short unpaid lunch (any-length lunch rule, Dec 26, 2026)" do
    it "comes out of the day's paid time and overtime, but doesn't count as the 5-hour meal" do
      lunch = meal(at(12), 20 * 60, minimum: 0)
      expect(lunch).to have_attributes(paid: false, qualifying_unpaid_meal: true)
      day = shift(1, at(8), at(17, 30), breaks: [ lunch ])
      seconds = described_class.shift_compensable_time_on_day(day, work_date: Date.new(2026, 12, 21), now: at(23),
        breaks: [ lunch ]).exact_seconds
      expect(seconds).to eq((9 * 3600) + (10 * 60))
      week = described_class.allocate_workweek_overtime(
        day_entries: 5.times.map { |n| { work_date: Date.new(2026, 12, 21 + n), exact_seconds: seconds, reported_seconds: seconds } },
        weekly_threshold_seconds: 40 * 3600
      )
      expect(week.fetch(:days).values.sum { |row| row.fetch(:exact_overtime_seconds) }).to eq((5 * seconds) - (40 * 3600))
      expect(missed_meal?(summary(day, [ day ]))).to be(true)

      old_rule = shift(2, at(8, day: 22), at(17, 30, day: 22), breaks: [ meal(at(12, day: 22), 20 * 60) ])
      expect(described_class.shift_compensable_time_on_day(old_rule, work_date: Date.new(2026, 12, 22), now: at(23, day: 23),
        breaks: old_rule.breaks).exact_seconds).to eq(9.5 * 3600)
    end

    it "never resets the 5-hour clock, on a recorded or a corrected shift" do
      [ false, true ].each do |corrected|
        short = shift(1, at(8), at(16, 20), breaks: [ meal(at(12), 20 * 60, minimum: 0) ], corrected: corrected)
        expect(summary(short, [ short ])).to include("meal_required" => true, "qualifying_unpaid_meal_taken" => false)

        full = shift(2, at(8), at(16, 30), breaks: [ meal(at(12), 30 * 60, minimum: 0) ], corrected: corrected)
        expect(missed_meal?(summary(full, [ full ]))).to be(false)
      end
    end

    it "is not counted as work in the stretch around it" do
      # 4 h 50 min worked before a 40-minute gap; 6 hours worked in the day.
      morning = shift(1, at(8), at(13, 10), breaks: [ meal(at(11), 20 * 60, minimum: 0) ])
      afternoon = shift(2, at(13, 50), at(15))

      [ morning, afternoon ].each { |target| expect(missed_meal?(summary(target, [ morning, afternoon ]))).to be(false) }
    end

    it "comes out of the stretch for the part a correction still covers" do
      # Corrected to 20 unpaid minutes: 4 h 55 min worked before a 45-minute gap.
      morning = shift(1, at(8), at(13, 15), breaks: [ meal(at(11), 25 * 60, minimum: 0) ], corrected: true, unpaid: 20 * 60)
      afternoon = shift(2, at(14), at(15))

      expect(missed_meal?(summary(morning, [ morning, afternoon ]))).to be(false)
    end

    it "leaves a correction's unpaid time to the full lunch after it" do
      day = shift(1, at(8), at(16, 30), corrected: true, unpaid: 1800,
        breaks: [ meal(at(10), 20 * 60, minimum: 0), meal(at(13), 1800, minimum: 0) ])
      evening = shift(2, at(16, 40), at(17, 40))

      expect(missed_meal?(summary(day, [ day, evening ]))).to be(false)
      expect(missed_meal?(summary(evening, [ day, evening ]))).to be(false)
    end
  end

  describe "missed meal across separate entries" do
    it "does not flag a 1.5-hour entry on a day whose long shift took its lunch" do
      long = shift(1, at(8), at(16, 30), breaks: [ meal(at(12), 1800) ])
      short = shift(2, at(17, 30), at(19))

      expect(missed_meal?(summary(short, [ long, short ]))).to be(false)
      expect(missed_meal?(summary(long, [ long, short ]))).to be(false)
    end

    it "does not flag two short entries separated by a 30-minute off-clock gap" do
      first = shift(1, at(8), at(11))
      second = shift(2, at(11, 30), at(14, 30))

      [ first, second ].each do |target|
        expect(missed_meal?(summary(target, [ first, second ]))).to be(false)
      end
    end

    it "flags entries that run more than 5 hours in a row with only a short gap" do
      first = shift(1, at(8), at(11))
      second = shift(2, at(11, 10), at(13, 30))

      [ first, second ].each do |target|
        expect(missed_meal?(summary(target, [ first, second ]))).to be(true)
      end
    end

    it "flags a short entry that continues a long stretch after the lunch" do
      long = shift(1, at(8), at(16, 30), breaks: [ meal(at(9), 1800) ])
      short = shift(2, at(16, 40), at(18))

      expect(missed_meal?(summary(short, [ long, short ]))).to be(true)
    end

    it "counts only the meals a correction's unpaid time still covers, in time order" do
      lunch = meal(at(10), 1800)
      dinner = meal(at(14), 1800)
      corrected = shift(1, at(6), at(18), breaks: [ lunch, dinner ], corrected: true, unpaid: 1800)

      stretch = described_class.meal_continuous_work_rational(
        shift: corrected, breaks: corrected.breaks, related_shifts: [ corrected ], now: at(23, 0, day: 23)
      )
      expect(stretch).to eq(Rational(7.5 * 3600))
    end

    it "keeps flagging a single shift over 5 hours with no meal" do
      only = shift(1, at(8), at(14))
      expect(missed_meal?(summary(only, [ only ]))).to be(true)
    end
  end
end
