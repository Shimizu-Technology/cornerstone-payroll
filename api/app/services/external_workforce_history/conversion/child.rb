# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # One child record's outcome inside its parent's unit of work.
    Child = Data.define(:record, :target, :facts, :unmatched)
  end
end
