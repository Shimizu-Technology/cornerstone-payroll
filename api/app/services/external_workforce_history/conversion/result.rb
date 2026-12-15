# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # What one converted source record produced: its native target, facts kept
    # beside it, and the outcome of any child records converted with it.
    # `unmatched` is set only when the source record itself could not convert
    # but other records in its unit did (a location setting that leads a unit
    # of settings): the unit still commits, and the record is recorded as
    # unmatched with that reason.
    Result = Data.define(:target, :facts, :children, :unmatched) do
      def initialize(target:, facts:, children:, unmatched: nil) = super
    end
  end
end
