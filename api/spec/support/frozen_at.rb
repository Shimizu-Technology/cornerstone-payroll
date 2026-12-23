# frozen_string_literal: true

# Runs a whole example at one instant, setup included:
#
#   it "reads the renewal list", frozen_at: Time.utc(2027, 2, 20, 2) do
#
# A spec that builds records in before hooks on the real clock and then
# travels to a hard-coded date mixes two clocks: a profile or switch made
# "today" can be dated after the instant the example reads at, and the
# example breaks once the wall clock passes that date. Around hooks wrap
# every before hook, so here lets, before hooks and the body share the
# frozen instant wherever the wall clock is. A group's frozen_at is the
# default for its examples; an example's own frozen_at overrides it.
#
# The value may be a Time or a lambda returning one (for an instant derived
# from today). The freeze is not a block, so the example can still call
# travel_to with a block, which returns to the frozen instant when the block
# ends. A blockless travel or travel_to moves on from the frozen instant and
# stays there until the example ends. Either way the real clock (or
# FutureClock's) is back for the next example.
module FrozenAt
  def self.run(context, at)
    context.travel_to(at.respond_to?(:call) ? at.call : at)
    yield
  ensure
    context.travel_back
  end
end

RSpec.configure do |config|
  config.include ActiveSupport::Testing::TimeHelpers, :frozen_at

  config.around(:each, :frozen_at) do |example|
    FrozenAt.run(self, example.metadata[:frozen_at]) { example.run }
  end
end
