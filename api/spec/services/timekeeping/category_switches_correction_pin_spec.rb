# frozen_string_literal: true

require "rails_helper"

# Shift shapes for the four entry points, built in memory (no database).
module CategorySwitchesCorrectionPinFixture
  ZONE = Time.find_zone!("Pacific/Guam")
  CLOCK_IN = ZONE.local(2026, 12, 1, 22).utc
  NOW = ZONE.local(2026, 12, 3, 9).utc
  DATES = [ Date.new(2026, 12, 1), Date.new(2026, 12, 2) ].freeze

  module_function

  def correction(key)
    case key
    when :short # rev 1: ends 5 AM, keeps the 11 PM meal
      TimekeepingShiftCorrection.new(id: 501, revision_number: 1, corrected_clocked_in_at: CLOCK_IN,
        corrected_clocked_out_at: CLOCK_IN + 7.hours, corrected_worked_seconds: 23_400)
    when :moved_meal # rev 2: full shift, meal moved to 3:00-3:30 AM, 15 more minutes off unplaced
      TimekeepingShiftCorrection.new(id: 502, revision_number: 2, corrected_clocked_in_at: CLOCK_IN + 15.minutes,
        corrected_clocked_out_at: CLOCK_IN + 8.hours, corrected_worked_seconds: 25_200,
        corrected_unpaid_meal_intervals: [ { "started_at" => (CLOCK_IN + 5.hours).iso8601,
          "ended_at" => (CLOCK_IN + 330.minutes).iso8601, "source_break_id" => 7, "relief_basis" => "reviewer_confirmed" } ])
    when :same_revision_lower_id # rev 2 too, lower id: loses the tie to 502
      TimekeepingShiftCorrection.new(id: 499, revision_number: 2, corrected_clocked_in_at: CLOCK_IN + 1.hour,
        corrected_clocked_out_at: CLOCK_IN + 6.hours, corrected_worked_seconds: 16_200)
    when :late_start_after_switch # rev 3: starts after the 2 AM switch, so it starts in Flight Hours
      TimekeepingShiftCorrection.new(id: 503, revision_number: 3, corrected_clocked_in_at: CLOCK_IN + 5.hours,
        corrected_clocked_out_at: CLOCK_IN + 8.hours, corrected_worked_seconds: 9_000)
    end
  end

  # A 10 PM - 6 AM shift in Admin Duties, unpaid meal 11:00-11:30 PM (break
  # 7), a paid rest 4:00-4:10 AM, switching to Flight Hours at 2 AM and
  # Ground Instruction at 5:30 AM.
  def shift(corrections: [], active: false)
    shift = TimekeepingShift.new(id: 1, status: active ? "working" : "completed", clocked_in_at: CLOCK_IN,
      clocked_out_at: active ? nil : CLOCK_IN + 8.hours, clock_in_work_date: DATES[0],
      clock_out_work_date: active ? nil : DATES[1], timezone: "Pacific/Guam", workweek_started_on: Date.new(2026, 11, 29),
      worked_seconds: active ? 0 : 27_000, paid_break_seconds: active ? 0 : 600, unpaid_break_seconds: 1800)
    shift.association(:work_choice_record).target =
      TimekeepingWorkChoiceRecord.new(work_category_id: 10, work_category_name_snapshot: "Admin Duties")
    shift.association(:work_category_switches).target = [
      TimekeepingWorkCategorySwitch.new(id: 2, sequence_number: 2, from_work_category_id: 20, to_work_category_id: 30,
        to_work_category_name: "Ground Instruction", switched_at: CLOCK_IN + 450.minutes),
      TimekeepingWorkCategorySwitch.new(id: 1, sequence_number: 1, from_work_category_id: 10, to_work_category_id: 20,
        to_work_category_name: "Flight Hours", switched_at: CLOCK_IN + 4.hours)
    ]
    shift.association(:breaks).target = [
      TimekeepingBreak.new(id: 7, status: "completed", break_type: "unpaid_meal", paid: false, fully_relieved: true,
        started_at: CLOCK_IN + 1.hour, ended_at: CLOCK_IN + 90.minutes, duration_seconds: 1800),
      TimekeepingBreak.new(id: 8, status: "completed", break_type: "paid_rest", paid: true,
        started_at: CLOCK_IN + 6.hours, ended_at: CLOCK_IN + 370.minutes, duration_seconds: 600)
    ]
    shift.association(:corrections).target = corrections.map { |key| correction(key) }
    shift
  end

  CASES = {
    "uncorrected" => { corrections: [] },
    "one correction" => { corrections: [ :short ] },
    "two corrections, latest listed last" => { corrections: [ :short, :moved_meal ] },
    "two corrections, latest listed first" => { corrections: [ :moved_meal, :short ] },
    "a revision tie broken by id" => { corrections: [ :same_revision_lower_id, :moved_meal, :short ] },
    "a correction starting after a switch" => { corrections: [ :short, :late_start_after_switch, :moved_meal ] },
    "an open shift" => { corrections: [], active: true }
  }.freeze

  # Everything the four entry points return for one shift, in plain values.
  def outputs(shift, **pin)
    {
      "day_shares" => DATES.map { |date| Timekeeping::CategorySwitches.day_shares(shift, work_date: date, now: NOW, **pin) },
      "segments" => Timekeeping::CategorySwitches.segments(shift, now: NOW, **pin).map do |segment|
        [ segment.category_id, segment.category_name, segment.started_at&.utc&.iso8601, segment.ended_at&.utc&.iso8601, segment.worked_seconds ]
      end,
      "unpaid_intervals" => Timekeeping::CategorySwitches.unpaid_intervals(shift, **pin).map { |from, to| [ from.utc.iso8601, to.utc.iso8601 ] },
      "unplaced_unpaid_seconds" => Timekeeping::CategorySwitches.unplaced_unpaid_seconds(shift, **pin)
    }
  end
end

# Step 1b of docs/design/CORRECTIVE_PAYCHECK_MULTI_RATE_2026-12-21.md (§4.3):
# `correction:` on day_shares, segments, unpaid_intervals and
# unplaced_unpaid_seconds. The default (:latest) must return exactly what each
# entry point returned before the parameter existed. GOLDEN was produced
# by running CategorySwitchesCorrectionPinFixture.outputs against
# category_switches.rb as it was on main (46be83386), before this change.
RSpec.describe Timekeeping::CategorySwitches, "correction pinning" do
  let(:fixture) { CategorySwitchesCorrectionPinFixture }

  CategorySwitchesCorrectionPinFixture::GOLDEN = {
    "uncorrected" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 5400000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 12600000 ], [ 30, "Ground Instruction", 1800000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:00:00Z", "2026-12-01T16:00:00Z", 12600 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:30:00Z", 12600 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", "2026-12-01T20:00:00Z", 1800 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T13:00:00Z", "2026-12-01T13:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 0
    },
    "one correction" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 5400000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 10800000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:00:00Z", "2026-12-01T16:00:00Z", 12600 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:00:00Z", 10800 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T13:00:00Z", "2026-12-01T13:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 0
    },
    "two corrections, latest listed last" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 6300000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 10800000 ], [ 30, "Ground Instruction", 1800000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:15:00Z", "2026-12-01T16:00:00Z", 13034 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:30:00Z", 10427 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", "2026-12-01T20:00:00Z", 1739 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T17:00:00Z", "2026-12-01T17:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 900
    },
    "two corrections, latest listed first" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 6300000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 10800000 ], [ 30, "Ground Instruction", 1800000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:15:00Z", "2026-12-01T16:00:00Z", 13034 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:30:00Z", 10427 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", "2026-12-01T20:00:00Z", 1739 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T17:00:00Z", "2026-12-01T17:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 900
    },
    "a revision tie broken by id" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 6300000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 10800000 ], [ 30, "Ground Instruction", 1800000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:15:00Z", "2026-12-01T16:00:00Z", 13034 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:30:00Z", 10427 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", "2026-12-01T20:00:00Z", 1739 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T17:00:00Z", "2026-12-01T17:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 900
    },
    "a correction starting after a switch" => {
      "day_shares" => [ [], [ [ 20, "Flight Hours", 9000000 ], [ 30, "Ground Instruction", 1800000 ] ] ],
      "segments" => [ [ 20, "Flight Hours", "2026-12-01T17:00:00Z", "2026-12-01T19:30:00Z", 7500 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", "2026-12-01T20:00:00Z", 1500 ] ],
      "unpaid_intervals" => [],
      "unplaced_unpaid_seconds" => 1800
    },
    "an open shift" => {
      "day_shares" => [ [ [ 10, "Admin Duties", 5400000 ] ], [ [ 10, "Admin Duties", 7200000 ], [ 20, "Flight Hours", 12600000 ], [ 30, "Ground Instruction", 66600000 ] ] ],
      "segments" => [ [ 10, "Admin Duties", "2026-12-01T12:00:00Z", "2026-12-01T16:00:00Z", 12600 ], [ 20, "Flight Hours", "2026-12-01T16:00:00Z", "2026-12-01T19:30:00Z", 12600 ], [ 30, "Ground Instruction", "2026-12-01T19:30:00Z", nil, 99000 ] ],
      "unpaid_intervals" => [ [ "2026-12-01T13:00:00Z", "2026-12-01T13:30:00Z" ] ],
      "unplaced_unpaid_seconds" => 0
    }
  }.freeze

  def latest_id(shift)
    shift.corrections.max_by { |row| [ row.revision_number, row.id ] }.id
  end

  describe "the default" do
    CategorySwitchesCorrectionPinFixture::CASES.each do |name, options|
      it "returns what main returned for #{name}" do
        shift = fixture.shift(**options)
        expect(fixture.outputs(shift)).to eq(fixture::GOLDEN.fetch(name))
      end

      it "is :latest for #{name}" do
        shift = fixture.shift(**options)
        expect(fixture.outputs(shift, correction: :latest)).to eq(fixture::GOLDEN.fetch(name))
        expect(described_class::LATEST).to eq(:latest)
      end
    end

    it "keeps the call shapes the preview uses" do
      shift = fixture.shift(corrections: [ :short, :moved_meal ])
      expect(described_class.day_shares(shift, work_date: fixture::DATES[1], now: fixture::NOW))
        .to eq(fixture::GOLDEN.fetch("two corrections, latest listed last").fetch("day_shares")[1])
      expect(described_class.unplaced_unpaid_seconds(shift)).to eq(900)
    end
  end

  describe "a pinned correction id" do
    it "reads the latest correction when pinned to it" do
      CategorySwitchesCorrectionPinFixture::CASES.each do |name, options|
        shift = fixture.shift(**options)
        next if shift.corrections.empty?

        expect(fixture.outputs(shift, correction: latest_id(shift))).to eq(fixture::GOLDEN.fetch(name)), name
      end
    end

    it "reads an earlier correction, not the latest, through every internal call" do
      shift = fixture.shift(corrections: [ :short, :moved_meal ])
      pinned = fixture.outputs(shift, correction: 501)

      expect(pinned).to eq(fixture::GOLDEN.fetch("one correction"))
      expect(pinned).not_to eq(fixture.outputs(shift))
    end

    it "keeps the pinned correction when a later revision ties or wins" do
      shift = fixture.shift(corrections: [ :moved_meal, :same_revision_lower_id, :short, :late_start_after_switch ])
      expect(fixture.outputs(shift, correction: 502)).to eq(fixture::GOLDEN.fetch("two corrections, latest listed last"))
      expect(fixture.outputs(shift, correction: 503)).to eq(fixture::GOLDEN.fetch("a correction starting after a switch"))
    end

    it "refuses an id that isn't one of the shift's corrections" do
      shift = fixture.shift(corrections: [ :short ])
      %i[day_shares segments unpaid_intervals unplaced_unpaid_seconds].each do |entry_point|
        expect { call(entry_point, shift, correction: 502) }
          .to raise_error(described_class::PinnedCorrectionMissing, "Shift 1 has no correction 502")
      end
    end

    it "refuses anything other than :latest, nil or an id" do
      shift = fixture.shift(corrections: [ :short ])
      [ "501", :earliest, 501.0, shift.corrections.first ].each do |value|
        %i[day_shares segments unpaid_intervals unplaced_unpaid_seconds].each do |entry_point|
          expect { call(entry_point, shift, correction: value) }.to raise_error(ArgumentError)
        end
      end
    end
  end

  describe "a pinned id on persisted shifts" do
    include NativeTimePayFixture

    it "refuses another shift's correction when the shift's corrections aren't loaded" do
      organization = create(:organization)
      company = native_pay_company!(organization: organization)
      admin = create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin")
      setup = native_pay_setup!(company, admin)
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Kai")
      mine = native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: Date.new(2026, 12, 7))
      other = native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: Date.new(2026, 12, 8))

      TenantScope.with_company(company.id) do
        others_correction = TimekeepingShiftCorrection.create!(
          company: company, clock_subject: other.clock_subject, employee: employee, shift: other,
          module_switch: setup[:activation], review_group: setup[:group], actor_user: admin, revision_number: 1,
          corrected_clocked_in_at: other.clocked_in_at, corrected_clocked_out_at: other.clocked_out_at - 1.hour,
          corrected_clock_in_work_date: other.clock_in_work_date, corrected_clock_out_work_date: other.clock_out_work_date,
          corrected_workweek_started_on: other.workweek_started_on, timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 7 * 3600,
          reason: "Left an hour early", action_key: "pin-spec-other", request_fingerprint: "d" * 64, recorded_at: Time.current
        )

        shift = TimekeepingShift.find(mine.id)
        expect(shift.association(:corrections)).not_to be_loaded
        expect { described_class.segments(shift, now: Time.current, correction: others_correction.id) }
          .to raise_error(described_class::PinnedCorrectionMissing, "Shift #{shift.id} has no correction #{others_correction.id}")
        expect { described_class.unplaced_unpaid_seconds(TimekeepingShift.find(mine.id), correction: others_correction.id) }
          .to raise_error(described_class::PinnedCorrectionMissing)
        expect(described_class.unplaced_unpaid_seconds(TimekeepingShift.find(other.id), correction: others_correction.id)).to eq(0)
      end
    end
  end

  describe "correction: nil" do
    it "reads the shift as recorded, ignoring every correction" do
      %i[short moved_meal late_start_after_switch].each do |key|
        shift = fixture.shift(corrections: [ key ])
        expect(fixture.outputs(shift, correction: nil)).to eq(fixture::GOLDEN.fetch("uncorrected")), key.to_s
      end
    end

    it "is the uncorrected shift whatever the corrections" do
      shift = fixture.shift(corrections: [ :short, :late_start_after_switch, :moved_meal ])
      expect(fixture.outputs(shift, correction: nil)).to eq(fixture.outputs(fixture.shift))
      expect(described_class.unplaced_unpaid_seconds(shift, correction: nil)).to eq(0)
    end
  end

  def call(entry_point, shift, **pin)
    case entry_point
    when :day_shares then described_class.day_shares(shift, work_date: fixture::DATES[1], now: fixture::NOW, **pin)
    when :segments then described_class.segments(shift, now: fixture::NOW, **pin)
    else described_class.public_send(entry_point, shift, **pin)
    end
  end
end
