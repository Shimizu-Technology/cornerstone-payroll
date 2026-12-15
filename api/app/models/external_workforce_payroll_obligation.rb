# frozen_string_literal: true

# Converted historical payroll obligations (open settlement cases, pending
# payment attestations, committed-but-unissued manual allocations, held
# excluded hours, and open statement requests) (p3.14, #887).
# Non-payable historical evidence: converting or retrying an obligation NEVER
# creates payment authority, commits a payroll run, or authorizes disbursement.
class ExternalWorkforcePayrollObligation < ApplicationRecord
  OBLIGATION_KINDS = %w[
    open_settlement_case
    pending_payment_attestation
    unissued_manual_allocation
    excluded_hours_obligation
    open_statement_request
  ].freeze
  OBLIGATION_STATUSES = %w[
    open
    routed_to_next_period
    pending_evidence
    committed_unissued
    pending_review
    settled
    not_payable
    superseded
  ].freeze
  OPEN_STATUSES = %w[open routed_to_next_period pending_evidence committed_unissued].freeze
  PENDING_REVIEW_STATUSES = %w[pending_review].freeze
  CLOSED_STATUSES = %w[settled not_payable superseded].freeze
  DESTINATION_KINDS = %w[unassigned regular supplemental not_payable].freeze
  CHECKSUM_STATUSES = %w[verified mismatch].freeze
  DISPOSITIONS = %w[converted unresolved_employee excluded pending_review checksum_mismatch].freeze
  RECONCILIATION_STATUSES = %w[reconciled pending_review checksum_mismatch].freeze

  belongs_to :company
  belongs_to :external_workforce_snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :snapshot_record, class_name: "ExternalWorkforceSnapshotRecord"
  belongs_to :employee, optional: true
  belongs_to :pay_period, optional: true
  belongs_to :target_pay_period, class_name: "PayPeriod", optional: true

  validates :source_system, inclusion: { in: ExternalWorkforceSnapshot::SOURCE_SYSTEMS }
  validates :obligation_kind, inclusion: { in: OBLIGATION_KINDS }
  validates :obligation_status, inclusion: { in: OBLIGATION_STATUSES }
  validates :destination_kind, inclusion: { in: DESTINATION_KINDS }, allow_nil: true
  validates :checksum_status, inclusion: { in: CHECKSUM_STATUSES }
  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :reconciliation_status, inclusion: { in: RECONCILIATION_STATUSES }
  validates :source_record_type, :source_record_id, :raw_source_id,
    :original_checksum, :recomputed_checksum, :reconciled_at, presence: true
  validates :payment_authority, inclusion: { in: [ false ] }
  validates :read_only_evidence, inclusion: { in: [ true ] }

  scope :open_obligations, -> { where(obligation_status: OPEN_STATUSES) }
  scope :pending_review_obligations, -> { where(obligation_status: PENDING_REVIEW_STATUSES) }
  scope :closed_obligations, -> { where(obligation_status: CLOSED_STATUSES) }
  scope :for_employee_period, ->(employee_id:, pay_period_id: nil, period_start: nil, period_end: nil) do
    scope = where(employee_id: employee_id)
    date_overlap =
      "((work_period_start IS NOT NULL AND work_period_end IS NOT NULL AND work_period_start <= :end_d AND work_period_end >= :start_d) " \
      "OR (original_work_date IS NOT NULL AND original_work_date BETWEEN :start_d AND :end_d))"
    if pay_period_id.present? && period_start.present? && period_end.present?
      scope = scope.where(
        "pay_period_id = :pp OR target_pay_period_id = :pp " \
        "OR (pay_period_id IS NULL AND target_pay_period_id IS NULL AND #{date_overlap})",
        pp: pay_period_id, start_d: period_start, end_d: period_end
      )
    elsif pay_period_id.present?
      scope = scope.where(
        "pay_period_id = :pp OR target_pay_period_id = :pp " \
        "OR (pay_period_id IS NULL AND target_pay_period_id IS NULL AND EXISTS (" \
        "SELECT 1 FROM pay_periods pp WHERE pp.id = :pp " \
        "AND pp.company_id = external_workforce_payroll_obligations.company_id " \
        "AND ((external_workforce_payroll_obligations.work_period_start IS NOT NULL " \
        "AND external_workforce_payroll_obligations.work_period_end IS NOT NULL " \
        "AND external_workforce_payroll_obligations.work_period_start <= pp.end_date " \
        "AND external_workforce_payroll_obligations.work_period_end >= pp.start_date) " \
        "OR (external_workforce_payroll_obligations.original_work_date IS NOT NULL " \
        "AND external_workforce_payroll_obligations.original_work_date BETWEEN pp.start_date AND pp.end_date))))",
        pp: pay_period_id
      )
    elsif period_start.present? && period_end.present?
      scope = scope.where(date_overlap, start_d: period_start, end_d: period_end)
    end
    scope
  end

  def open_obligation?
    obligation_status.in?(OPEN_STATUSES)
  end

  def pending_review_obligation?
    obligation_status.in?(PENDING_REVIEW_STATUSES)
  end

  def closed_obligation?
    obligation_status.in?(CLOSED_STATUSES)
  end
end
