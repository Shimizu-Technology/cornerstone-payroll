# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingStuckShiftsSweepJob do
  it "runs the overdue shift sweep" do
    sweep = instance_double(Timekeeping::StuckShifts, sweep!: 2)
    allow(Timekeeping::StuckShifts).to receive(:new).and_return(sweep)

    described_class.perform_now

    expect(sweep).to have_received(:sweep!)
  end

  it "is scheduled in production's recurring jobs" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml")).dig("production", "close_overdue_timekeeping_shifts")
    expect(schedule).to include("class" => "TimekeepingStuckShiftsSweepJob")
  end
end
