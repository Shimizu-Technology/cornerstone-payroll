# frozen_string_literal: true

require "digest"

# Guam-adjusted IRS Form 941-X correction for one company quarter.
#
# The quarter stays held (one pending correction per quarter, enforced by the
# enforce_form_941x_quarter_hold() trigger) until a verified terminal IRS
# disposition is recorded. Never-submitted drafts may be voided locally;
# filed corrections release the hold only through record_disposition.
class Form941xCorrection < ApplicationRecord
  self.table_name = "form_941x_corrections"

  SWITCH_KEY = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY

  PROCESS_TYPES = %w[underreported overreported_adjustment overreported_claim].freeze
  OVERREPORTED_PROCESS_TYPES = %w[overreported_adjustment overreported_claim].freeze
  AMENDMENT_TRACKS = %w[adjustment claim].freeze
  STATUSES = %w[draft reviewed ready_to_file filed voided].freeze
  EDITABLE_STATUSES = %w[draft reviewed ready_to_file].freeze
  LOCALLY_VOIDABLE_STATUSES = %w[draft reviewed ready_to_file].freeze
  IRS_DISPOSITIONS = %w[
    pending
    applied_as_filed
    partially_allowed
    denied
    withdrawn_or_resolved
    abandoned_unfiled
  ].freeze
  TERMINAL_IRS_DISPOSITIONS = (IRS_DISPOSITIONS - %w[pending]).freeze
  ZERO_DELTA_DISPOSITIONS = %w[denied withdrawn_or_resolved abandoned_unfiled].freeze
  RECOVERY_KINDS = %w[paid_refund_or_credit unpaid_abatement mixed_or_uncertain].freeze
  SCHEDULE_B_MODES = %w[
    not_applicable_monthly
    omitted_timely_increase
    omitted_decrease_no_ftd_penalty
    reconciled_amended_schedule_b
    manual_cpa_schedule_b
  ].freeze
  ORIGINAL_FORM_VARIANTS = %w[941 941_ss].freeze
  # Form 941-SS was discontinued after Q4 2023; later quarters file Form 941.
  FORM_941SS_LAST_TAX_YEAR = 2023
  EVIDENCE_FIELDS = {
    "external_original" => :external_original_document_id,
    "statute_extension" => :statute_extension_document_id
  }.freeze
  EVIDENCE_AUDIT_ACTION = "form_941x_corrections#evidence_linked"

  belongs_to :company
  belongs_to :original_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :amendment_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :external_original_document, class_name: "ClientDocument", optional: true
  belongs_to :statute_extension_document, class_name: "ClientDocument", optional: true
  belongs_to :paired_941x_correction, class_name: "Form941xCorrection", optional: true
  belongs_to :irs_disposition_recorded_by, class_name: "User", optional: true
  belongs_to :baseline_verified_by, class_name: "User", optional: true
  belongs_to :prepared_by, class_name: "User", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :agency_notices,
           foreign_key: :linked_form_941x_id,
           dependent: :restrict_with_error,
           inverse_of: :linked_form_941x

  validates :tax_year, numericality: { only_integer: true, greater_than_or_equal_to: 2000, less_than_or_equal_to: 2100 }
  validates :quarter, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 4 }
  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :process_type, inclusion: { in: PROCESS_TYPES }
  validates :amendment_track, inclusion: { in: AMENDMENT_TRACKS }
  validates :status, inclusion: { in: STATUSES }
  validates :irs_disposition, inclusion: { in: IRS_DISPOSITIONS }
  validates :overreporting_recovery_kind, inclusion: { in: RECOVERY_KINDS }, allow_nil: true
  validates :schedule_b_mode, inclusion: { in: SCHEDULE_B_MODES }, allow_nil: true
  validates :correction_group_id, length: { maximum: 36 }, allow_nil: true
  validates :overpayment_category_key, length: { maximum: 100 }, allow_nil: true
  validates :interest_free_exclusion_reason, inclusion: { in: Form941x::StatuteEngine::INTEREST_FREE_EXCLUSIONS.keys },
    allow_nil: true
  validate :postmark_proof_is_object

  validate :company_eligible
  validate :track_matches_process_type
  validate :voided_requires_terminal_disposition
  validate :ready_requires_no_cpa_review
  validate :original_filing_record_matches_quarter
  validate :original_form_variant_available

  scope :pending_irs_disposition, -> { where(irs_disposition: "pending") }
  scope :for_quarter, ->(tax_year, quarter) { where(tax_year: tax_year, quarter: quarter) }
  scope :ordered, -> { order(tax_year: :desc, quarter: :desc, sequence_number: :desc, id: :desc) }

  def self.track_for(process_type)
    process_type.to_s == "overreported_claim" ? "claim" : "adjustment"
  end

  # Seam for PayrollFilingEvidenceRecorder#verify_ready_correction_record!.
  #
  # Closed in p1.06: federal Form 941-X submission opens in p1.08 (#842),
  # once PayrollFilingEvidenceRecorder binds amendment_filing_record_id and
  # moves status to "filed" in the same transaction. Until then a recorded
  # amendment could point at a correction that never learns it was filed.
  def self.ready_for_filing_amendment?(_record, filing_type:, tax_year:, quarter:, agency:, amendment_track:)
    false
  end

  # Corrections whose verified Column 2 may seed later corrections in the
  # quarter: submitted to the IRS and never voided or abandoned unfiled.
  def self.baseline_seeding
    where.not(baseline_verified_at: nil)
      .where.not(status: "voided")
      .where.not(irs_disposition: "abandoned_unfiled")
      .where("form_941x_corrections.status = 'filed' OR form_941x_corrections.amendment_filing_record_id IS NOT NULL")
  end

  def self.normalize_category_key(value)
    value.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "").presence
  end

  # Identifies the original return Column 2 was verified against: the
  # in-app Form 941 original, or the external reference plus its proof file.
  def original_source_fingerprint
    return "filing_record:#{original_filing_record_id}" if original_filing_record_id.present?
    return nil if external_original_document_id.blank?

    payload = { reference: external_original_reference.to_h.sort.to_h, document_id: external_original_document_id }
    "external:#{Digest::SHA256.hexdigest(payload.to_json)}"
  end

  def overreported?
    OVERREPORTED_PROCESS_TYPES.include?(process_type)
  end

  def pending_irs_disposition?
    irs_disposition == "pending"
  end

  def terminal_irs_disposition?
    TERMINAL_IRS_DISPOSITIONS.include?(irs_disposition)
  end

  def editable?
    EDITABLE_STATUSES.include?(status) && pending_irs_disposition? && amendment_filing_record_id.nil?
  end

  # Never-submitted drafts void locally; anything that may have reached the
  # IRS waits for a verified disposition instead.
  def locally_voidable?
    LOCALLY_VOIDABLE_STATUSES.include?(status) && amendment_filing_record_id.nil? && pending_irs_disposition?
  end

  def submitted_to_irs?
    status == "filed" || amendment_filing_record_id.present?
  end

  def disposition_recordable?
    submitted_to_irs? && pending_irs_disposition?
  end

  def label
    "Form 941-X Q#{quarter} #{tax_year} ##{sequence_number}"
  end

  # The linked in-app original must still be the quarter's current accepted
  # Form 941 original: not superseded by a replacement, rejected, or still
  # awaiting acceptance.
  def linked_original_current?
    return true if original_filing_record_id.blank?

    record = original_filing_record
    return false unless record && record.superseded_at.nil? && PayrollFilingRecord::AMENDABLE_STATUSES.include?(record.status)

    originals = PayrollFilingRecord.originals.where(company_id: company_id, filing_type: "federal_941", tax_year: tax_year,
      quarter: quarter)
    PayrollFilingRecord.preferred_original_from(originals.to_a)&.id == record.id
  end

  private

  def company_eligible
    return unless company
    return unless new_record? || will_save_change_to_company_id?

    errors.add(:company, "is not eligible for Form 941-X corrections") if company.practice_copy? || company.legacy_demo?
  end

  def postmark_proof_is_object
    return if qualifying_postmark_proof.nil? || qualifying_postmark_proof.is_a?(Hash)

    errors.add(:qualifying_postmark_proof, "must be an object")
  end

  def track_matches_process_type
    return if process_type.blank? || amendment_track.blank?

    errors.add(:amendment_track, "must match the process type") unless amendment_track == self.class.track_for(process_type)
  end

  def voided_requires_terminal_disposition
    errors.add(:irs_disposition, "must be terminal once a correction is voided") if status == "voided" && pending_irs_disposition?
  end

  def ready_requires_no_cpa_review
    return unless status == "ready_to_file" && manual_cpa_review_required?

    errors.add(:status, "cannot be ready to file while manual CPA review is required")
  end

  # Rechecked on link, on Column 2 verification, and on review or ready to
  # file, so a replaced original cannot carry a correction forward.
  def original_filing_record_matches_quarter
    return if original_filing_record_id.blank?
    return unless new_record? || will_save_change_to_original_filing_record_id? || advancing_on_original?

    record = original_filing_record
    valid = record && record.company_id == company_id && record.filing_type == "federal_941" &&
      record.filing_kind == "original" && record.tax_year == tax_year && record.quarter == quarter && linked_original_current?
    errors.add(:original_filing_record_id, "must be this quarter's accepted Form 941 original") unless valid
  end

  def original_form_variant_available
    return unless new_record? || will_save_change_to_external_original_reference?
    return unless external_original_reference.to_h["original_form_variant"] == "941_ss"
    return unless tax_year.to_i > FORM_941SS_LAST_TAX_YEAR

    errors.add(:external_original_reference, "cannot be Form 941-SS: Form 941-SS was discontinued after 2023")
  end

  def advancing_on_original?
    (will_save_change_to_baseline_verified_at? && baseline_verified_at.present?) ||
      (will_save_change_to_status? && %w[reviewed ready_to_file].include?(status))
  end
end
