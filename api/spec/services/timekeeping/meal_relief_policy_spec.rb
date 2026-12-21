# frozen_string_literal: true

require "rails_helper"

# W-B1: the no-question lunch default. LongBreakRule always sees the worker's
# real answer first; the policy default never invents one.
RSpec.describe Timekeeping::MealReliefPolicy do
  let(:start) { Time.utc(2026, 12, 7, 2) }
  let(:off) { Timekeeping::PolicySettings.default }
  let(:asks) { off.with(meal_relief_question: true) }

  def evaluate(minutes, policy: off, type: "unpaid_meal", relief: nil, minimum: 1800, allow_default: true)
    described_class.evaluate(policy: policy, break_type: type, started_at: start, ended_at: start + minutes.minutes,
      requested_relief: relief, worker_answer: nil, minimum_unpaid_meal_seconds: minimum, break_id: 41,
      allow_default: allow_default)
  end

  it "makes a lunch that meets its minimum unpaid by company policy when the question is off" do
    rule, resolution, comp = evaluate(30)
    expect(rule).to include(long: false, fully_relieved: nil, exception: nil)
    expect(resolution).to have_attributes(fully_relieved: true, source: "company_policy", policy_default?: true)
    expect(resolution.attributes).to eq(meal_relief_source: "company_policy")
    expect(comp).to include(paid: false, qualifying_unpaid_meal: true)
  end

  it "keeps a short lunch paid, and honours the company's longer minimum (never under 30 minutes)" do
    expect(evaluate(29).last).to include(paid: true, qualifying_unpaid_meal: false)
    expect(evaluate(29)[1]).to have_attributes(fully_relieved: nil, source: nil)
    expect(evaluate(44, minimum: 2700).last).to include(paid: true)
    expect(evaluate(45, minimum: 2700).last).to include(paid: false)
    expect(evaluate(29, minimum: 60).last).to include(paid: true)
  end

  it "keeps an explicit answer: false stays paid and true stays the worker's, not the policy's" do
    _, resolution, comp = evaluate(45, relief: false)
    expect(resolution).to have_attributes(fully_relieved: false, source: nil)
    expect(comp).to include(paid: true)
    _, resolution, comp = evaluate(45, relief: true)
    expect(resolution).to have_attributes(fully_relieved: true, source: nil)
    expect(resolution.attributes).to eq({})
    expect(comp).to include(paid: false)
  end

  it "never applies to paid kinds, to the question-on mode, or when the caller turns it off" do
    %w[paid_rest on_duty_meal].each do |type|
      expect(evaluate(45, type: type)[1].source).to be_nil
      expect(evaluate(45, type: type).last).to include(paid: true)
    end
    expect(evaluate(45, policy: asks)[1]).to have_attributes(fully_relieved: nil, source: nil)
    expect(evaluate(45, policy: asks).last).to include(paid: true)
    expect(evaluate(45, allow_default: false).last).to include(paid: true)
  end

  it "leaves a long lunch to review with the worker's real answer, never an invented one" do
    rule, resolution, comp = evaluate(91)
    expect(rule).to include(long: true, fully_relieved: nil)
    expect(rule.dig(:exception, :worker_said_relieved)).to be_nil
    expect(resolution).to have_attributes(fully_relieved: nil, source: nil)
    expect(comp).to include(paid: true)

    rule, = evaluate(91, relief: true)
    expect(rule.dig(:exception, :worker_said_relieved)).to be(true)
  end

  it "says whether the company asks" do
    expect(described_class.asks?(off)).to be(false)
    expect(described_class.asks?(asks)).to be(true)
  end
end
