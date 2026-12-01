# frozen_string_literal: true

class RemittanceSettlementApplication < ApplicationRecord
  RELEASE_REASONS = %w[bookkeeping_reallocation payment_returned].freeze

  belongs_to :company
  belongs_to :settlement, class_name: "RemittanceSettlement", inverse_of: :applications
  belongs_to :non_employee_check
  belongs_to :released_by, class_name: "User", optional: true

  scope :active, -> { where(state: "active") }

  def release!(reason:, actor:)
    raise ArgumentError, "This application was already released" unless state == "active"

    update!(state: "released", released_reason: reason, released_by: actor, released_at: Time.current)
  end
end
