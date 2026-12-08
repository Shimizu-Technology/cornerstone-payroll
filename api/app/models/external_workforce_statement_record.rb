# frozen_string_literal: true

# Converted historical evidence for original statements, finalized batches,
# receipts, exclusions, and late corrections (p3.14, #887).
# Non-payable, read-only provenance keyed idempotently by
# (company_id, source_system, record_kind, source_record_id).
class ExternalWorkforceStatementRecord < ApplicationRecord
  RECORD_KINDS = %w[
    original_statement
    payroll_batch
    payroll_receipt
    batch_exclusion
    late_correction
  ].freeze
  CHECKSUM_STATUSES = %w[verified mismatch].freeze
  DISPOSITIONS = %w[converted unresolved_employee excluded pending_review checksum_mismatch].freeze
  RECONCILIATION_STATUSES = %w[reconciled pending_review checksum_mismatch].freeze

  belongs_to :company
  belongs_to :external_workforce_snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :snapshot_record, class_name: "ExternalWorkforceSnapshotRecord"
  belongs_to :employee, optional: true
  belongs_to :pay_period, optional: true

  validates :source_system, inclusion: { in: ExternalWorkforceSnapshot::SOURCE_SYSTEMS }
  validates :record_kind, inclusion: { in: RECORD_KINDS }
  validates :checksum_status, inclusion: { in: CHECKSUM_STATUSES }
  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :reconciliation_status, inclusion: { in: RECONCILIATION_STATUSES }
  validates :source_record_type, :source_record_id, :raw_source_id,
    :original_checksum, :recomputed_checksum, :reconciled_at, presence: true
  validates :payment_authority, inclusion: { in: [ false ] }
  validates :read_only_evidence, inclusion: { in: [ true ] }

  scope :for_kind, ->(kind) { where(record_kind: kind) }
  scope :for_employee_period, ->(employee_id:, pay_period_id: nil, period_start: nil, period_end: nil) do
    scope = where(employee_id: employee_id)
    if pay_period_id.present?
      scope = scope.where(pay_period_id: pay_period_id)
    elsif period_start.present? && period_end.present?
      scope = scope.where(
        "(work_period_start IS NOT NULL AND work_period_end IS NOT NULL AND work_period_start <= ? AND work_period_end >= ?) " \
        "OR (pay_date IS NOT NULL AND pay_date BETWEEN ? AND ?)",
        period_end, period_start, period_start, period_end
      )
    end
    scope
  end
end
