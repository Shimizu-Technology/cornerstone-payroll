# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # What one converted source record produced: its native target, facts kept
    # beside it, and the outcome of any child records converted with it.
    Result = Data.define(:target, :facts, :children)
  end
end
