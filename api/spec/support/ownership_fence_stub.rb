# frozen_string_literal: true

# TimekeepingPeriodOwnershipFence (p3.16, #889) isn't on main yet. This stands
# in for it with the one query NativePayApply.fence_problem makes:
# where(company_id:), optionally .lock(mode), then .first. Each read is
# recorded as [company_id, lock], and states are served in order (the last
# one repeats), so a spec can change the fence between two reads. A nil state
# is "no fence row".
module OwnershipFenceStub
  def stub_ownership_fence!(*states, error: nil)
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
        state && Struct.new(:state).new(state)
      end
    end
    fence = Class.new
    fence.define_singleton_method(:where) { |company_id:| scope.new(company_id) }
    stub_const("TimekeepingPeriodOwnershipFence", fence)
    reads
  end
end
