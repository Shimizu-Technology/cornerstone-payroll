# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # A record the converter could not turn into a native record without
    # guessing. It is recorded as `unmatched` with the reason and who resolves
    # it; the source evidence and every other record are untouched.
    class Unmatched < StandardError
      attr_reader :code, :owner, :details

      def initialize(code, message, owner: "operator", details: {})
        @code = code
        @owner = owner
        @details = details
        super(message)
      end
    end
  end
end
