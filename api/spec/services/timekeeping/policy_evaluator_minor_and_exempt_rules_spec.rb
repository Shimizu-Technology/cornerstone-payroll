# frozen_string_literal: true

require "rails_helper"

# W-B3: Guam minors rule (19 GCA § 11106(d): no more than 4 continuous hours
# without a 30-minute interval, no waiver) and the confirmed-exempt lift of the
# adult 5-hour meal flag (22 GCA § 3107(c) covers nonexempt staff).
RSpec.describe Timekeeping::PolicyEvaluator do
  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:minor_dob) { Date.new(2010, 5, 1) }
  let(:adult_dob) { Date.new(1990, 5, 1) }

  def at(hour, minute = 0, second = 0, day: 10, month: 12, year: 2026)
    guam.local(year, month, day, hour, minute, second)
  end

  # minimum: the meal minimum the break recorded (1800 before Dec 26, 2026; 0 since, so any relieved lunch is unpaid).
  def brk(started_at, seconds, type: "unpaid_meal", id: nil, minimum: 1800)
    paid = type != "unpaid_meal" || seconds < minimum
    TimekeepingBreak.new(
      id: id, break_type: type, status: "completed", started_at: started_at, ended_at: started_at + seconds,
      duration_seconds: seconds, paid: paid, fully_relieved: type == "unpaid_meal" ? !paid : nil,
      qualifying_unpaid_meal: type == "unpaid_meal" && !paid
    )
  end

  def active_break(started_at)
    TimekeepingBreak.new(break_type: "unpaid_meal", status: "active", started_at: started_at, paid: false)
  end

  def shift(id, from, to, breaks: [], corrected: false, paid_break_seconds: 0, unpaid_break_seconds: 0, meal_intervals: [])
    in_date = PayrollBusinessClock.date_for(from)
    Timekeeping::ShiftReview::EffectiveShiftProxy.new(
      id: id, company_id: 1, clock_subject_id: 1, status: to ? "completed" : "working", entry_source: "phone",
      clocked_in_at: from, clocked_out_at: to, clock_in_work_date: in_date,
      clock_out_work_date: to && PayrollBusinessClock.date_for(to), workweek_started_on: in_date - in_date.wday,
      timezone: "Pacific/Guam", worked_seconds: nil, paid_break_seconds: paid_break_seconds, unpaid_break_seconds: unpaid_break_seconds,
      breaks: breaks, shift_exceptions: [], corrected: corrected, corrected_unpaid_meal_intervals: meal_intervals
    )
  end

  def summary(target, related: [ target ], exceptions: [], now: at(23), **worker)
    described_class.shift_policy_summary(
      shift: target, breaks: target.breaks, exceptions: exceptions, related_shifts: related, now: now, **worker
    )
  end

  describe ".minor_on?" do
    it "treats the day before the 18th birthday as a minor day and the birthday itself as adult" do
      dob = Date.new(2008, 12, 10)
      expect(described_class.minor_on?(dob, Date.new(2026, 12, 9))).to be(true)
      expect(described_class.minor_on?(dob, Date.new(2026, 12, 10))).to be(false)
    end

    it "turns a Feb 29 birthday 18 on Feb 28 of a common year" do
      dob = Date.new(2008, 2, 29)
      expect(described_class.minor_on?(dob, Date.new(2026, 2, 27))).to be(true)
      expect(described_class.minor_on?(dob, Date.new(2026, 2, 28))).to be(false)
    end

    it "never treats a missing date of birth as a minor" do
      expect(described_class.minor_on?(nil, Date.new(2026, 12, 10))).to be(false)
    end
  end

  describe "minors 4-hour continuous work rule" do
    it "does not flag exactly 4 hours and flags 4 hours and 1 second" do
      exact = summary(shift(1, at(8), at(12)), date_of_birth: minor_dob)
      expect(exact).to include("minor_rule_applies" => true, "minor_break_required" => false, "minor_break_missing" => false,
        "minor_longest_continuous_work_seconds" => 14_400)

      over = summary(shift(1, at(8), at(12, 0, 1)), date_of_birth: minor_dob)
      expect(over).to include("minor_break_required" => true, "minor_break_missing" => true,
        "minor_longest_continuous_work_seconds" => 14_401)
    end

    it "clears the flag when a 30-minute unpaid meal or paid rest splits an 8-hour shift into two 4-hour spans" do
      %w[unpaid_meal paid_rest].each do |type|
        target = shift(1, at(8), at(16, 30), breaks: [ brk(at(12), 1800, type: type) ])
        expect(summary(target, date_of_birth: minor_dob)).to include(
          "minor_break_required" => true, "minor_break_missing" => false, "minor_longest_continuous_work_seconds" => 14_400
        ), type
      end
    end

    it "keeps the flag when the only break is 15 minutes or 29m59s" do
      [ 900, 1799 ].each do |seconds|
        target = shift(1, at(8), at(16, 30), breaks: [ brk(at(12), seconds) ])
        expect(summary(target, date_of_birth: minor_dob)).to include("minor_break_missing" => true), seconds.to_s
      end
    end

    it "keeps the flag when the only break is an unpaid lunch under 30 minutes (any-length lunch rule)" do
      [ 900, 1799 ].each do |seconds|
        target = shift(1, at(8), at(16, 30), breaks: [ brk(at(12), seconds, minimum: 0) ])
        expect(target.breaks.sole).to have_attributes(paid: false, qualifying_unpaid_meal: true)
        expect(summary(target, date_of_birth: minor_dob)).to include("minor_break_missing" => true), seconds.to_s
      end
    end

    it "joins shifts separated by under 30 minutes and splits them at 30 minutes or more" do
      first = shift(1, at(8), at(10, 30))
      close = shift(2, at(10, 45), at(13))
      expect(summary(close, related: [ first, close ], date_of_birth: minor_dob)).to include("minor_break_missing" => true)
      expect(summary(first, related: [ first, close ], date_of_birth: minor_dob)).to include("minor_break_missing" => true)

      apart = shift(2, at(11), at(13))
      expect(summary(apart, related: [ first, apart ], date_of_birth: minor_dob))
        .to include("minor_break_missing" => false, "minor_break_required" => false)
    end

    it "is not cleared by a meal waiver, which minors cannot use" do
      target = shift(1, at(8), at(13, 30))
      waivers = [
        TimekeepingShiftException.new(id: 1, exception_type: "meal_waiver", work_date: Date.new(2026, 12, 10),
          authority_kind: "worker_report", worker_consented: true, recorded_at: at(13)),
        TimekeepingShiftException.new(id: 2, exception_type: "meal_waiver", work_date: Date.new(2026, 12, 10),
          authority_kind: "employer_attestation", employer_consented: true, recorded_at: at(13, 10))
      ]
      result = summary(target, exceptions: waivers, date_of_birth: minor_dob)
      expect(result).to include("meal_waiver_effective" => true, "minor_break_missing" => true)
    end

    it "uses the minor rule the day before the 18th birthday and the adult rule on it" do
      dob = Date.new(2008, 12, 10)
      before = summary(shift(1, at(8, day: 9), at(12, 30, day: 9)), date_of_birth: dob)
      expect(before).to include("minor_rule_applies" => true, "minor_break_missing" => true, "meal_required" => false)

      birthday = summary(shift(1, at(8), at(12, 30)), date_of_birth: dob)
      expect(birthday).to include("minor_rule_applies" => false, "minor_break_missing" => false, "meal_required" => false)
    end

    it "handles a Feb 29 birthday and a missing date of birth with the adult rule" do
      dob = Date.new(2008, 2, 29)
      minor_day = summary(shift(1, at(8, day: 27, month: 2), at(12, 30, day: 27, month: 2)), date_of_birth: dob)
      expect(minor_day).to include("minor_break_missing" => true)
      adult_day = summary(shift(1, at(8, day: 28, month: 2), at(12, 30, day: 28, month: 2)), date_of_birth: dob)
      expect(adult_day).to include("minor_rule_applies" => false, "minor_break_missing" => false)

      expect(summary(shift(1, at(8), at(14)), date_of_birth: nil))
        .to include("minor_rule_applies" => false, "minor_break_missing" => false, "meal_required" => true)
    end

    it "still applies to a minor with a confirmed exempt profile, and keeps the minor's meal flag" do
      result = summary(shift(1, at(8), at(14)), date_of_birth: minor_dob, exempt: true)
      expect(result).to include("minor_break_missing" => true, "meal_required" => true, "meal_rule_exempt" => false)
    end

    it "ignores breaks a correction replaced and counts the correction's meal intervals" do
      original = brk(at(10), 1800, id: 55)
      interval = Timekeeping::ShiftReview::MealInterval.build(
        started_at: at(12), ended_at: at(12, 30), source_break_id: 55, relief_basis: "worker_attested"
      )
      corrected = shift(1, at(8), at(16, 30), breaks: [ original ], corrected: true, unpaid_break_seconds: 1800, meal_intervals: [ interval ])
      expect(summary(corrected, date_of_birth: minor_dob)).to include("minor_break_missing" => false)

      moved = Timekeeping::ShiftReview::MealInterval.build(
        started_at: at(9), ended_at: at(9, 30), source_break_id: 55, relief_basis: "worker_attested"
      )
      early_meal = shift(1, at(8), at(16, 30), breaks: [ original ], corrected: true, unpaid_break_seconds: 1800, meal_intervals: [ moved ])
      expect(summary(early_meal, date_of_birth: minor_dob)).to include("minor_break_missing" => true)
    end
  end

  describe "minors rule: what counts as rest" do
    it "never resets the clock for an on-duty meal or a meal the worker worked through" do
      on_duty = brk(at(12), 1800, type: "on_duty_meal")
      expect(summary(shift(1, at(8), at(16, 30), breaks: [ on_duty ]), date_of_birth: minor_dob))
        .to include("minor_break_missing" => true)

      worked_through = brk(at(12), 1800)
      worked_through.assign_attributes(paid: true, fully_relieved: false, qualifying_unpaid_meal: false)
      expect(summary(shift(1, at(8), at(16, 30), breaks: [ worked_through ]), date_of_birth: minor_dob))
        .to include("minor_break_missing" => true)
    end

    it "drops recorded breaks a correction removed or turned into paid work, and keeps paid rest the correction kept" do
      lunch = brk(at(12), 1800, id: 71)
      no_breaks = shift(1, at(8), at(16, 30), breaks: [ lunch ], corrected: true)
      expect(summary(no_breaks, date_of_birth: minor_dob)).to include("minor_break_missing" => true)

      marked_paid = shift(1, at(8), at(16, 30), breaks: [ lunch ], corrected: true, paid_break_seconds: 1800)
      expect(summary(marked_paid, date_of_birth: minor_dob)).to include("minor_break_missing" => true)

      kept_lunch = shift(1, at(8), at(16, 30), breaks: [ lunch ], corrected: true, unpaid_break_seconds: 1800)
      expect(summary(kept_lunch, date_of_birth: minor_dob)).to include("minor_break_missing" => false)

      rest = brk(at(12), 1800, type: "paid_rest", id: 72)
      kept_rest = shift(1, at(8), at(16, 30), breaks: [ rest ], corrected: true, paid_break_seconds: 1800)
      expect(summary(kept_rest, date_of_birth: minor_dob)).to include("minor_break_missing" => false)
    end

    it "never resets the clock for a finished meal with no relief answer" do
      unknown = brk(at(12), 1800)
      unknown.fully_relieved = nil
      expect(summary(shift(1, at(8), at(16, 30), breaks: [ unknown ]), date_of_birth: minor_dob))
        .to include("minor_break_missing" => true)
    end

    it "spends corrected paid time on worked-through meals before paid rest, and on a shortened lunch" do
      worked_through = brk(at(10), 1800, id: 91)
      worked_through.assign_attributes(paid: true, fully_relieved: false, qualifying_unpaid_meal: false)
      rest = brk(at(12), 1800, type: "paid_rest", id: 92)
      both_kept = shift(1, at(8), at(16, 30), breaks: [ worked_through, rest ], corrected: true, paid_break_seconds: 3600)
      expect(summary(both_kept, date_of_birth: minor_dob)).to include("minor_break_missing" => false)

      rest_dropped = shift(1, at(8), at(16, 30), breaks: [ worked_through, rest ], corrected: true, paid_break_seconds: 1800)
      expect(summary(rest_dropped, date_of_birth: minor_dob)).to include("minor_break_missing" => true)

      lunch = brk(at(12), 1800, id: 93)
      shortened = shift(1, at(8), at(16, 30), breaks: [ lunch ], corrected: true, unpaid_break_seconds: 900)
      expect(summary(shortened, date_of_birth: minor_dob)).to include("minor_break_missing" => true)
    end

    it "lets only breaks inside a corrected shift use its break time" do
      early = brk(at(8, 30), 1800, id: 94)
      later = brk(at(12), 1800, id: 95)
      moved_start = shift(1, at(9, 30), at(16, 30), breaks: [ early, later ], corrected: true, unpaid_break_seconds: 1800)
      expect(summary(moved_start, date_of_birth: minor_dob)).to include("minor_break_missing" => false)
    end

    it "flags an open shift past 4 hours and not one on a break that started before 4 hours" do
      expect(summary(shift(1, at(8), nil), now: at(12, 30), date_of_birth: minor_dob))
        .to include("minor_break_missing" => true, "minor_longest_continuous_work_seconds" => 16_200)

      on_break = shift(1, at(8), nil, breaks: [ active_break(at(11, 50)) ])
      expect(summary(on_break, now: at(12, 10), date_of_birth: minor_dob))
        .to include("minor_rule_applies" => true, "minor_break_missing" => false, "minor_longest_continuous_work_seconds" => 13_800)
    end

    it "keeps the minor rule and the meal flag on an overnight shift into an exempt minor's 18th birthday" do
      dob = Date.new(2008, 12, 10)
      overnight = shift(1, at(18, day: 9), at(1, day: 10))
      result = summary(overnight, date_of_birth: dob, exempt: true)
      expect(result).to include("minor_rule_applies" => true, "minor_break_missing" => true,
        "meal_required" => true, "meal_rule_exempt" => false)
    end
  end

  describe "confirmed exempt lift of the 5-hour meal flag" do
    it "drops meal_required for a confirmed exempt adult and keeps the raw per-day facts payroll hashes" do
      result = summary(shift(1, at(8), at(16)), date_of_birth: adult_dob, exempt: true)
      expect(result).to include("meal_required" => false, "meal_rule_exempt" => true, "minor_break_missing" => false)
      expect(result.dig("workday_meal_waivers", "2026-12-10", "meal_required")).to be(true)
    end

    it "keeps the flag when exempt is not confirmed (the default)" do
      result = summary(shift(1, at(8), at(14)), date_of_birth: adult_dob)
      expect(result).to include("meal_required" => true, "meal_rule_exempt" => false)
    end

    it "returns the same results as before for callers that pass no worker facts" do
      target = shift(1, at(8), at(14))
      result = described_class.shift_policy_summary(shift: target, breaks: [], exceptions: [], related_shifts: [ target ], now: at(23))
      expect(result).to include("meal_required" => true, "meal_rule_exempt" => false, "minor_rule_applies" => false,
        "minor_break_required" => false, "minor_break_missing" => false, "minor_longest_continuous_work_seconds" => nil)
      expect(result["workday_meal_waivers"]["2026-12-10"].keys).to match_array(
        %w[work_date worked_seconds meal_required meal_waiver_eligible worker_reported employer_attested
          pending_employer_attestation effective]
      )
    end
  end
end
