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

  # Dec 26, 2026: a completed, relieved lunch is unpaid whatever its length.
  it "makes a new lunch (minimum 0) unpaid at any length when relieved, and paid otherwise" do
    minimum = described_class::UNPAID_MEAL_MINIMUM_SECONDS
    expect(minimum).to eq(0)
    [ 0, 60, 19 * 60, 20 * 60, 1799.5, 1800, 45 * 60, 90 * 60 ].each do |seconds|
      expect(evaluate(seconds, minimum: minimum)).to include(paid: false, qualifying_unpaid_meal: true, fully_relieved: true)
      expect(evaluate(seconds, relief: false, minimum: minimum)).to include(paid: true, qualifying_unpaid_meal: false)
      expect(evaluate(seconds, relief: nil, minimum: minimum)).to include(paid: true, qualifying_unpaid_meal: false)
      %w[paid_rest on_duty_meal].each do |type|
        expect(evaluate(seconds, type: type, minimum: minimum)).to include(paid: true, qualifying_unpaid_meal: false)
      end
    end
    expect(evaluate(1799.5, minimum: minimum)).to include(duration_seconds: 1799)
  end

  it "keeps the pay of a lunch recorded with the old 30-minute minimum" do
    expect(evaluate(1799.999, minimum: 1800)).to include(paid: true, qualifying_unpaid_meal: false)
    expect(evaluate(20 * 60, minimum: 1800)).to include(paid: true, qualifying_unpaid_meal: false)
    expect(evaluate(1800, minimum: 1800)).to include(paid: false, qualifying_unpaid_meal: true)
  end

  it "defaults a new break to minimum 0 and refuses a negative minimum" do
    expect(described_class.new.minimum_unpaid_meal_seconds).to eq(0)
    row = described_class.new(minimum_unpaid_meal_seconds: -1)
    row.validate
    expect(row.errors[:minimum_unpaid_meal_seconds]).to be_present
    expect(described_class.new(minimum_unpaid_meal_seconds: 0).tap(&:validate).errors[:minimum_unpaid_meal_seconds]).to be_empty
  end
end
