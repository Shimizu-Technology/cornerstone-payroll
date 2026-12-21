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
# frozen instant wherever the wall clock is.
#
# The value may be a Time or a lambda returning one (for an instant derived
# from today). The freeze is not a block, so the example can still call
# travel_to with a block, or travel, and return to the frozen instant.
RSpec.configure do |config|
  config.include ActiveSupport::Testing::TimeHelpers, :frozen_at

  config.around(:each, :frozen_at) do |example|
    at = example.metadata[:frozen_at]
    travel_to(at.respond_to?(:call) ? at.call : at)
    example.run
  ensure
    travel_back
  end
end
