# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingBreak do
  def evaluate(seconds, type: "unpaid_meal", relief: true, minimum: 2700)
    start = Time.utc(2026, 12, 5, 1)
    described_class.evaluate_compensation(break_type: type, started_at: start, ended_at: start + seconds,
      fully_relieved: relief, minimum_unpaid_meal_seconds: minimum)
  end

  it "deducts only an affirmatively off-duty meal meeting the exact recorded minimum" do
    expect(evaluate(2699.999)).to include(paid: true, qualifying_unpaid_meal: false, duration_seconds: 2699)
    expect(evaluate(2700)).to include(paid: false, qualifying_unpaid_meal: true)
    [ nil, false, "true", 1 ].each do |answer|
      expect(evaluate(3600, relief: answer)).to include(paid: true, qualifying_unpaid_meal: false)
    end
    %w[paid_rest on_duty_meal].each do |type|
      expect(evaluate(3600, type: type)).to include(paid: true, qualifying_unpaid_meal: false)
    end
  end

  it "enforces the floor even when a caller supplies a lower value" do
    expect(evaluate(1799, minimum: 1)).to include(paid: true)
    row = described_class.new(minimum_unpaid_meal_seconds: 1799)
    row.validate
    expect(row.errors[:minimum_unpaid_meal_seconds]).to be_present
  end
end
