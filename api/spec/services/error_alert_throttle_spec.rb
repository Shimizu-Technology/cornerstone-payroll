# frozen_string_literal: true

require "rails_helper"

RSpec.describe ErrorAlertThrottle do
  let(:now) { Time.utc(2026, 12, 6, 10, 0, 0) }

  it "keeps live fingerprints at capacity and refuses new ones instead of evicting" do
    stub_const("ErrorAlertThrottle::MAX_IN_MEMORY_FINGERPRINTS", 2)
    throttle = described_class.new(daily_cap: 100, cache: ActiveSupport::Cache::NullStore.new, now: -> { now })

    expect(throttle.allow?("a")).to be(true)
    expect(throttle.allow?("b")).to be(true)
    expect(throttle.allow?("c")).to be(false)
    expect(throttle.allow?("a")).to be(false)
  end

  it "frees capacity once a fingerprint's window expires" do
    stub_const("ErrorAlertThrottle::MAX_IN_MEMORY_FINGERPRINTS", 2)
    current = now
    throttle = described_class.new(daily_cap: 100, fingerprint_window_seconds: 3600, cache: ActiveSupport::Cache::NullStore.new, now: -> { current })

    expect(throttle.allow?("a")).to be(true)
    expect(throttle.allow?("b")).to be(true)
    current += 2.hours
    expect(throttle.allow?("c")).to be(true)
  end

  it "admits through the shared daily counter's atomic increment, not the earlier read" do
    store = ActiveSupport::Cache::MemoryStore.new
    other_process = described_class.new(daily_cap: 2, cache: store, now: -> { now })
    this_process = described_class.new(daily_cap: 2, cache: store, now: -> { now })

    daily_key = "error_alert:daily:2026-12-06"
    expect(other_process.allow?("a")).to be(true)
    store.increment(daily_key, 1)
    # This process's read is stale (it saw 1 before the other process took the last slot).
    allow(store).to receive(:read).and_call_original
    allow(store).to receive(:read).with(daily_key).and_return(1)

    expect(this_process.allow?("b")).to be(false)
  end
end
