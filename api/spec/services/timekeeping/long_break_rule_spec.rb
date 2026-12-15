# frozen_string_literal: true

require "rails_helper"

# p1.08 B5: the long-break limits come from the company's policy.
RSpec.describe Timekeeping::LongBreakRule do
  let(:start) { Time.find_zone("Pacific/Guam").parse("2026-12-08 10:00") }
  let(:defaults) { Timekeeping::PolicySettings.default }
  let(:custom) { defaults.with(long_meal_threshold_minutes: 60, long_rest_threshold_minutes: 20) }

  def apply(break_type:, minutes:, policy:, relief: true)
    described_class.apply(break_type: break_type, started_at: start, ended_at: start + minutes.minutes,
      requested_relief: relief, worker_answer: nil, policy: policy)
  end

  it "compares each break type with the policy's limit, unrounded" do
    expect(described_class.long?(break_type: "unpaid_meal", started_at: start, ended_at: start + 90.minutes, policy: defaults)).to be(false)
    expect(described_class.long?(break_type: "unpaid_meal", started_at: start, ended_at: start + 90.minutes + 0.4, policy: defaults))
      .to be(true)
    expect(described_class.long?(break_type: "on_duty_meal", started_at: start, ended_at: start + 61.minutes, policy: custom)).to be(true)
    expect(described_class.long?(break_type: "paid_rest", started_at: start, ended_at: start + 20.minutes, policy: custom)).to be(false)
    expect(described_class.long?(break_type: "paid_rest", started_at: start, ended_at: start + 21.minutes, policy: custom)).to be(true)
  end

  it "keeps a long break paid and records the threshold and pay policy it used" do
    result = apply(break_type: "unpaid_meal", minutes: 75, policy: custom)
    expect(result).to include(long: true, fully_relieved: nil)
    expect(result[:exception]).to include(open_seconds: 75 * 60, threshold_seconds: 60 * 60, pay_policy: "paid_until_reviewed",
      worker_answer: "none", worker_said_relieved: true)

    expect(apply(break_type: "unpaid_meal", minutes: 75, policy: defaults)).to eq(long: false, fully_relieved: true, exception: nil)
  end

  it "reports the policy's limit in the open check" do
    brk = TimekeepingBreak.new(break_type: "paid_rest", started_at: start)
    expect(described_class.open_check(brk, at: start + 25.minutes, policy: custom))
      .to eq("state" => "long", "open_seconds" => 25 * 60, "threshold_seconds" => 20 * 60)
    expect(described_class.open_check(brk, at: start + 25.minutes, policy: defaults)).to eq("state" => "ok")
  end

  it "requires the policy, so no caller silently falls back to the defaults" do
    expect do
      described_class.apply(break_type: "unpaid_meal", started_at: start, ended_at: start + 1.hour, requested_relief: nil,
        worker_answer: nil)
    end.to raise_error(ArgumentError, /policy/)
  end
end

RSpec.describe Timekeeping::StaleShiftCheck do
  let(:clocked_in_at) { Time.find_zone("Pacific/Guam").parse("2026-12-07 06:00") }
  let(:shift) { instance_double(TimekeepingShift, clocked_in_at: clocked_in_at, work_choice_record: nil, timezone: "Pacific/Guam") }
  let(:policy) { Timekeeping::PolicySettings.default.with(stale_shift_hours: 13, unscheduled_long_shift_hours: 9) }

  it "uses the policy's hours and carries them on the check" do
    check = described_class.call(shift: shift, at: clocked_in_at + 13.hours, policy: policy)
    expect(check).to include(state: "stale", reason: "elapsed", open_seconds: 13 * 3600)
    expect(check[:thresholds]).to eq("stale_shift_hours" => 13, "stale_shift_post_schedule_hours" => 3,
      "unscheduled_long_shift_hours" => 9)
    expect(described_class.threshold_seconds(check, "elapsed")).to eq(13 * 3600)
    expect(described_class.threshold_seconds(check, "long_unscheduled")).to eq(9 * 3600)
    expect(described_class.threshold_seconds(check, "worker_report")).to be_nil

    early = described_class.call(shift: shift, at: clocked_in_at + 9.hours, policy: policy)
    expect(early[:state]).to eq("ok")
    expect(described_class.long_unscheduled?(early)).to be(true)
    expect(described_class.long_unscheduled?(described_class.call(shift: shift, at: clocked_in_at + 9.hours,
      policy: Timekeeping::PolicySettings.default))).to be(false)
  end
end
