# frozen_string_literal: true

# Stands in for TimekeepingPeriodOwnershipFence (p3.16, #889) with the one
# query NativePayApply.fence_problem and Timekeeping::PeriodOwnershipFence
# make: where(company_id:), optionally .lock(mode), then .first. The row has
# the columns those read; its native_effective_on defaults to far in the
# past, so the state alone decides whether native time is open. Each read is
# recorded as [company_id, lock], and states are served in order (the last
# one repeats), so a spec can change the fence between two reads. A nil state
# is "no fence row".
module OwnershipFenceStub
  Row = Struct.new(:state, :native_effective_on, :activation_generation, :time_tracking_source_id, keyword_init: true)

  def stub_ownership_fence!(*states, error: nil, effective_on: Date.new(2000, 1, 1))
    reads = []
    queue = states.dup
    scope = Class.new do
      define_method(:initialize) do |company_id, lock = nil|
        @company_id = company_id
        @lock = lock
      end
      define_method(:lock) { |mode| self.class.new(@company_id, mode) }
      define_method(:first) do
        reads << [ @company_id, @lock ]
        raise error if error

        state = queue.length > 1 ? queue.shift : queue.first
        state && OwnershipFenceStub::Row.new(state: state, native_effective_on: effective_on,
          activation_generation: state == "legacy_only" ? 0 : 1, time_tracking_source_id: nil)
      end
    end
    fence = Class.new
    fence.define_singleton_method(:where) { |company_id:| scope.new(company_id) }
    stub_const("TimekeepingPeriodOwnershipFence", fence)
    reads
  end
end
