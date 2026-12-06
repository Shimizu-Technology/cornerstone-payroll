# frozen_string_literal: true

class PayrollFilingEvent < ApplicationRecord
  EVENT_TYPES = %w[submitted resubmitted accepted accepted_with_errors rejected correction_needed].freeze
  CORRECTION_RECORD_TYPES = %w[W2cCorrectionBatch Form941xCorrection].freeze

  belongs_to :payroll_filing_record, inverse_of: :events
  belongs_to :company
  validate { errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE) if company&.legacy_demo? }
  belongs_to :recorded_by, class_name: "User"
  belongs_to :evidence_document, class_name: "ClientDocument", optional: true
  belongs_to :download_audit, class_name: "AuditLog", optional: true

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :to_status, inclusion: { in: PayrollFilingRecord::STATUSES }
  validates :from_status, inclusion: { in: PayrollFilingRecord::STATUSES }, allow_nil: true
  validates :occurred_at, :reference_number, :preparer_name, :idempotency_key, presence: true
  validates :idempotency_key, uniqueness: { scope: :company_id }
  validates :source_fingerprint, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :evidence_document, presence: true, if: -> { payroll_filing_record && (payroll_filing_record.amendment? || !payroll_filing_record.annual? || payroll_filing_record.tax_year < YearEnd::Checklist::FIRST_TAX_YEAR) }
  validates :file_digest, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :request_evidence_digest, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :request_correction_group_id, length: { maximum: 36 }, allow_nil: true
  validates :request_filing_kind, inclusion: { in: PayrollFilingRecord::FILING_KINDS }, allow_nil: true
  validates :request_amendment_track, inclusion: { in: [ "", *PayrollFilingRecord::AMENDMENT_TRACKS ] }
  validates :request_sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }, allow_nil: true
  validates :correction_record_type, inclusion: { in: CORRECTION_RECORD_TYPES }, allow_nil: true
  validates :correction_record_id, numericality: { only_integer: true, greater_than_or_equal_to: 1 }, allow_nil: true
  validate :tenant_consistency
  validate :evidence_document_usable, on: :create
  validate :occurred_at_is_not_in_the_future
  validate :request_target_consistency
  validate :correction_record_pair_consistency

  before_update :prevent_mutation
  before_destroy :prevent_mutation

  def mef_rejection_metadata
    raw = source_snapshot.to_h["mef_rejection"]
    raw.is_a?(Hash) ? raw : nil
  end

  def confirmed_mef_processing_rejection?
    meta = mef_rejection_metadata
    return false unless event_type == "rejected" && meta.present?

    meta["mef_processing_rejection"] == true &&
      meta["mef_submission_id"].to_s.strip.present? &&
      meta["rejected_at"].to_s.strip.present? &&
      Array(meta["reject_codes"]).any? { |code| code.to_s.strip.present? }
  end

  private

  def tenant_consistency
    return if company.blank?

    errors.add(:payroll_filing_record, "must belong to the company") if payroll_filing_record&.company_id != company_id
    errors.add(:evidence_document, "must belong to the company") if evidence_document && evidence_document.company_id != company_id
    errors.add(:download_audit, "must belong to the company") if download_audit && download_audit.company_id != company_id
    errors.add(:recorded_by, "must belong to the company's organization") if recorded_by&.organization_id != company.organization_id
  end

  def evidence_document_usable
    return if evidence_document.blank?

    if evidence_document.archived?
      errors.add(:evidence_document, "must be active and unarchived")
    elsif evidence_document.scan_status.in?(ClientDocumentScanner::BLOCKED_STATUSES)
      errors.add(:evidence_document, "is blocked by safety scan status")
    end
  end

  def occurred_at_is_not_in_the_future
    return if occurred_at.blank? || occurred_at <= Time.current + 5.minutes

    errors.add(:occurred_at, "cannot be in the future")
  end

  def request_target_consistency
    return unless request_target_omitted? && request_target_record_id.present?

    errors.add(:request_target_record_id, "must be blank when request target was omitted")
  end

  def correction_record_pair_consistency
    return if correction_record_type.present? == correction_record_id.present?

    errors.add(:base, "Correction record type and ID must be provided together")
  end

  def prevent_mutation
    errors.add(:base, "Filing evidence history is append-only")
    throw :abort
  end
end
