# frozen_string_literal: true

require "rails_helper"

RSpec.describe FrozenAt, order: :defined do
  include ActiveSupport::Testing::TimeHelpers

  let(:frozen) { Time.utc(2026, 6, 15, 2) }

  # The clock an untagged example should read: the wall clock, moved by
  # FutureClock when SPEC_FUTURE_CLOCK_AT is set. Neither travel_to nor
  # FutureClock stubs CLOCK_REALTIME, so this can't read a frozen clock.
  def unfrozen_now
    Time.at(Process.clock_gettime(Process::CLOCK_REALTIME) + (FutureClock.offset || 0))
  end

  describe "a tagged group", frozen_at: Time.utc(2026, 6, 15, 2) do
    let!(:seen_by_let) { Time.current }

    before { @seen_by_before = Time.current }

    it "freezes let! and before hooks at the same instant as the body" do
      expect([ seen_by_let, @seen_by_before, Time.current ]).to all(eq(frozen))
      expect(Date.current).to eq(Date.new(2026, 6, 15))
    end

    it "returns to the frozen instant when a nested travel_to block ends" do
      travel_to(Time.utc(2027, 2, 20, 2)) { expect(Time.current).to eq(Time.utc(2027, 2, 20, 2)) }
      expect(Time.current).to eq(frozen)
    end

    it "moves forward from the frozen instant on a blockless travel" do
      travel 1.minute
      expect(Time.current).to eq(frozen + 1.minute)
    end

    it "lets an example's own frozen_at override the group's", frozen_at: Time.utc(2027, 1, 12, 2) do
      expect(Time.current).to eq(Time.utc(2027, 1, 12, 2))
    end

    it "takes a lambda", frozen_at: -> { Time.utc(2030, 1, 1) } do
      expect(Time.current).to eq(Time.utc(2030, 1, 1))
    end
  end

  describe "after a frozen example" do
    it "runs frozen", frozen_at: Time.utc(2026, 6, 15, 2) do
      travel 1.day
      expect(Time.current).to eq(frozen + 1.day)
    end

    it "is back on the unfrozen clock in the next example" do
      expect(Time.current).to be_within(1.minute).of(unfrozen_now)
    end

    it "restores the clock when the frozen block raises" do
      expect { described_class.run(self, frozen) { raise ArgumentError, "boom" } }.to raise_error(ArgumentError, "boom")
      expect(Time.current).to be_within(1.minute).of(unfrozen_now)
      expect { travel_to(frozen) { nil } }.not_to raise_error
    end
  end
end
