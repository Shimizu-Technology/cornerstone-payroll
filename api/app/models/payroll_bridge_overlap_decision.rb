# frozen_string_literal: true

class PayrollBridgeOverlapDecision < ApplicationRecord
  DISPOSITIONS = %w[distinct duplicate pending].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :payroll_item
  belongs_to :historical_import_batch
  belongs_to :historical_ytd_bridge
  belongs_to :historical_paycheck, optional: true
  belongs_to :recorded_by, class_name: "User"
  belongs_to :supersedes, class_name: "PayrollBridgeOverlapDecision", optional: true
  has_one :head, class_name: "PayrollBridgeOverlapHead", foreign_key: :decision_id, inverse_of: :decision

  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :reason, presence: true, length: { maximum: 2000 }

  def payload
    slice(:id, :disposition, :historical_paycheck_id, :reviewed_paycheck_ids, :bridge_revision, :reason,
      :recorded_by_name, :created_at, :supersedes_id)
  end
end
