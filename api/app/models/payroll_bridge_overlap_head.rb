# frozen_string_literal: true

# A mutable projection of the append-only chain. The INSERT trigger replaces
# its predecessor's head and the partial index arbitrates duplicate claims.
class PayrollBridgeOverlapHead < ApplicationRecord
  belongs_to :decision, class_name: "PayrollBridgeOverlapDecision", inverse_of: :head
end
