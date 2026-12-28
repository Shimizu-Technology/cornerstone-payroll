# frozen_string_literal: true

require "rails_helper"

# The manager's short-lunch note (Dec 26, 2026): a completed unpaid lunch
# under 20 minutes of exact elapsed time.
RSpec.describe Timekeeping::ShortLunch do
  let(:start) { Time.utc(2026, 12, 7, 2, 0, 0) }
  let(:recorded_shift) { Struct.new(:corrected?, :completed?).new(false, true) }
  let(:next_id) { [ 100 ] }

  def lunch(seconds, minimum: 0, relieved: true, status: "completed", break_type: "unpaid_meal", id: nil)
    ended = start + seconds
    comp = TimekeepingBreak.evaluate_compensation(break_type: break_type, started_at: start, ended_at: ended,
      fully_relieved: relieved, minimum_unpaid_meal_seconds: minimum)
    attrs = { id: id || (next_id[0] += 1), shift_id: 7, break_type: break_type, status: status, started_at: start,
              start_work_date: Date.new(2026, 12, 7), minimum_unpaid_meal_seconds: minimum, break_type_label: nil }
    if status == "completed"
      attrs.merge!(ended_at: ended, duration_seconds: comp[:duration_seconds], paid: comp[:paid],
        qualifying_unpaid_meal: comp[:qualifying_unpaid_meal], fully_relieved: comp[:fully_relieved])
    else
      attrs.merge!(ended_at: nil, duration_seconds: nil, paid: true, qualifying_unpaid_meal: false, fully_relieved: nil)
    end
    TimekeepingBreak.new(attrs)
  end

  def flagged(*breaks, exceptions: [], shift: recorded_shift)
    described_class.for_shift(shift, breaks: breaks, exceptions: exceptions)
  end

  it "is one constant of 20 minutes" do
    expect(described_class::THRESHOLD_SECONDS).to eq(1200)
  end

  it "flags 0, 1 second, 1 minute and 19:59 (and 19:59.5), never 20:00 or 30:00" do
    expect(flagged(lunch(0)).map { |row| row["duration_seconds"] }).to eq([ 0 ])
    expect(flagged(lunch(1)).map { |row| row["duration_seconds"] }).to eq([ 1 ])
    expect(flagged(lunch(60)).map { |row| row["duration_seconds"] }).to eq([ 60 ])
    expect(flagged(lunch(1199)).map { |row| row["duration_seconds"] }).to eq([ 1199 ])
    expect(flagged(lunch(Rational(2399, 2))).size).to eq(1)
    expect(flagged(lunch(1200))).to be_empty
    expect(flagged(lunch(1800))).to be_empty
  end

  it "waits for clock-out, when the lunch can be marked paid" do
    still_working = Struct.new(:corrected?, :completed?).new(false, false)
    expect(flagged(lunch(720), shift: still_working)).to be_empty
  end

  it "describes the lunch for the screens" do
    brk = lunch(720, id: 41)
    expect(flagged(brk)).to eq([ {
      "break_id" => "41", "shift_id" => "7", "work_date" => "2026-12-07", "label" => "Lunch",
      "started_at" => "2026-12-07T02:00:00Z", "ended_at" => "2026-12-07T02:12:00Z", "duration_seconds" => 720
    } ])
  end

  it "skips lunches that are already paid: recorded before the change, not relieved, or an open lunch" do
    expect(flagged(lunch(720, minimum: 1800))).to be_empty
    expect(flagged(lunch(720, relieved: false))).to be_empty
    expect(flagged(lunch(720, relieved: nil))).to be_empty
    expect(flagged(lunch(0, status: "active"))).to be_empty
    expect(flagged(lunch(600, break_type: "paid_rest", relieved: nil))).to be_empty
    expect(flagged(lunch(600, break_type: "on_duty_meal", relieved: nil))).to be_empty
  end

  it "skips a lunch the worker said they worked through, and only that one" do
    reported = lunch(600, id: 51)
    other = lunch(900, id: 52)
    report = TimekeepingShiftException.new(exception_type: TimekeepingShiftException::MEAL_INTERRUPTION_REPORT,
      metadata: { "break_id" => "51" })
    expect(flagged(reported, other, exceptions: [ report ]).map { |row| row["break_id"] }).to eq([ "52" ])
  end

  describe "on a corrected shift" do
    def corrected_shift(unpaid:, worked_ids: [], intervals: [])
      Timekeeping::ShiftReview::EffectiveShiftProxy.new(
        id: 7, company_id: 1, clock_subject_id: 1, status: "completed", entry_source: "phone",
        clocked_in_at: start - 3.hours, clocked_out_at: start + 5.hours, clock_in_work_date: Date.new(2026, 12, 7),
        clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worked_seconds: 8 * 3600 - unpaid, paid_break_seconds: 0, unpaid_break_seconds: unpaid, breaks: [], shift_exceptions: [],
        corrected: true, corrected_unpaid_meal_intervals: intervals, worked_meal_break_ids: worked_ids
      )
    end

    it "judges the lunch the correction kept" do
      brk = lunch(720, id: 61)
      expect(flagged(brk, shift: corrected_shift(unpaid: 720)).map { |row| row["break_id"] }).to eq([ "61" ])
    end

    it "drops a lunch the correction marked paid or no longer deducts" do
      brk = lunch(720, id: 62)
      expect(flagged(brk, shift: corrected_shift(unpaid: 0, worked_ids: [ 62 ]))).to be_empty
      expect(flagged(brk, shift: corrected_shift(unpaid: 0))).to be_empty
    end

    it "reports only the unpaid time a correction kept for it" do
      brk = lunch(1500, id: 63)
      expect(flagged(brk, shift: corrected_shift(unpaid: 1500))).to be_empty
      expect(flagged(brk, shift: corrected_shift(unpaid: 600)).map { |row| row["duration_seconds"] }).to eq([ 600 ])
    end

    it "never flags a break a correction's meal interval replaced, nor the interval itself" do
      paid_long = lunch(600, id: 64, relieved: nil)
      interval = Timekeeping::ShiftReview::MealInterval.build(started_at: start, ended_at: start + 600, source_break_id: 64,
        relief_basis: "confirmed_with_worker")
      expect(flagged(paid_long, shift: corrected_shift(unpaid: 600, intervals: [ interval ]))).to be_empty
    end
  end
end
