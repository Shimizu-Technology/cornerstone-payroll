# frozen_string_literal: true

require "rails_helper"

# #1324: how much of a shift each work category holds on one Guam workday,
# which decides the rate that pays it. A 10 PM - 6 AM shift starts in Admin
# Duties, takes a fully relieved 30-minute meal at 11 PM, and switches to
# Flight Hours at 2 AM.
RSpec.describe Timekeeping::CategorySwitches do
  let(:zone) { Time.find_zone!("Pacific/Guam") }
  let(:clock_in) { zone.local(2026, 12, 1, 22).utc }
  let(:now) { zone.local(2026, 12, 3, 9).utc }

  def shift_with(correction: nil)
    shift = TimekeepingShift.new(id: 1, status: "completed", clocked_in_at: clock_in, clocked_out_at: clock_in + 8.hours,
      clock_in_work_date: Date.new(2026, 12, 1), clock_out_work_date: Date.new(2026, 12, 2), timezone: "Pacific/Guam",
      workweek_started_on: Date.new(2026, 11, 29), worked_seconds: 27_000, paid_break_seconds: 0, unpaid_break_seconds: 1800)
    shift.association(:work_choice_record).target =
      TimekeepingWorkChoiceRecord.new(work_category_id: 10, work_category_name_snapshot: "Admin Duties")
    shift.association(:work_category_switches).target = [
      TimekeepingWorkCategorySwitch.new(sequence_number: 1, from_work_category_id: 10, to_work_category_id: 20,
        to_work_category_name: "Flight Hours", switched_at: clock_in + 4.hours)
    ]
    shift.association(:breaks).target = [
      TimekeepingBreak.new(status: "completed", break_type: "unpaid_meal", paid: false, fully_relieved: true,
        started_at: clock_in + 1.hour, ended_at: clock_in + 90.minutes, duration_seconds: 1800)
    ]
    shift.association(:corrections).target = Array(correction)
    shift
  end

  it "cuts each category at midnight and leaves the unpaid meal out of the category it fell in" do
    shift = shift_with

    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 1), now: now))
      .to eq([ [ 10, "Admin Duties", 5_400_000 ] ]) # 10 PM - midnight, less the 30-minute meal
    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 2), now: now))
      .to eq([ [ 10, "Admin Duties", 7_200_000 ], [ 20, "Flight Hours", 14_400_000 ] ])
  end

  it "follows a review correction's times and still takes the kept meal off the category it fell in" do
    correction = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 7.hours, corrected_worked_seconds: 23_400)
    shift = shift_with(correction: correction)

    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 1), now: now))
      .to eq([ [ 10, "Admin Duties", 5_400_000 ] ])
    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 2), now: now))
      .to eq([ [ 10, "Admin Duties", 7_200_000 ], [ 20, "Flight Hours", 10_800_000 ] ])
  end

  # The correction moved the meal to 3:00-3:30 AM, during Flight Hours: 4h
  # at $10 less nothing, and 3h30m at $30, is $145, not an even split.
  it "takes a correction's own meal interval off the category it replaced the break in" do
    meal = { "started_at" => (clock_in + 5.hours).iso8601, "ended_at" => (clock_in + 330.minutes).iso8601,
             "source_break_id" => 7, "relief_basis" => "reviewer_confirmed" }
    correction = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 8.hours, corrected_worked_seconds: 27_000, corrected_unpaid_meal_intervals: [ meal ])
    shift = shift_with(correction: correction)
    shift.breaks.first.id = 7

    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 1), now: now))
      .to eq([ [ 10, "Admin Duties", 7_200_000 ] ])
    expect(described_class.day_shares(shift, work_date: Date.new(2026, 12, 2), now: now))
      .to eq([ [ 10, "Admin Duties", 7_200_000 ], [ 20, "Flight Hours", 12_600_000 ] ])
  end

  # #1335: a correction that keeps the 11 PM meal still takes it off Admin
  # Duties in the shift's segments, as day_shares does: 3h30m Admin and 4h
  # Flight, not 3h45m each.
  it "leaves a kept unpaid meal out of its category's segment after a correction" do
    correction = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 8.hours, corrected_worked_seconds: 27_000)
    shift = shift_with(correction: correction)

    expect(described_class.segments(shift, now: now).map { |segment| [ segment.category_id, segment.worked_seconds ] })
      .to eq([ [ 10, 12_600 ], [ 20, 14_400 ] ])
    expect(described_class.unplaced_unpaid_seconds(shift)).to eq(0)
  end

  # #1335: a correction that takes 30 minutes off as a total, with no meal
  # interval and no kept break, can't say which category lost it.
  it "reports a correction's unpaid time that no break or meal interval places" do
    correction = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 8.hours, corrected_worked_seconds: 27_000, corrected_unpaid_break_seconds: 1800)
    shift = shift_with(correction: correction)
    shift.association(:breaks).target = []

    expect(described_class.unplaced_unpaid_seconds(shift)).to eq(1800)
    expect(described_class.unplaced_unpaid_seconds(shift_with)).to eq(0)

    # A further 15 minutes beside the kept meal is unplaced too.
    longer = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 8.hours, corrected_worked_seconds: 26_100, corrected_unpaid_break_seconds: 2700)
    expect(described_class.unplaced_unpaid_seconds(shift_with(correction: longer))).to eq(900)
  end
end
