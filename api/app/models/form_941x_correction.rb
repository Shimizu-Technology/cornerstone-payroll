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
  belongs_to :linked_w2c_batch, class_name: "W2cCorrectionBatch", optional: true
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
  validate :amended_schedule_b_is_object

  validate :company_eligible
  validate :track_matches_process_type
  validate :voided_requires_terminal_disposition
  validate :ready_requires_no_cpa_review
  validate :original_filing_record_matches_quarter
  validate :original_form_variant_available
  validate :linked_w2c_batch_matches_company_and_year
  validate :paired_correction_consistency

  attr_writer :paired_with_claim_override

  scope :pending_irs_disposition, -> { where(irs_disposition: "pending") }
  scope :for_quarter, ->(tax_year, quarter) { where(tax_year: tax_year, quarter: quarter) }
  scope :ordered, -> { order(tax_year: :desc, quarter: :desc, sequence_number: :desc, id: :desc) }

  def self.track_for(process_type)
    process_type.to_s == "overreported_claim" ? "claim" : "adjustment"
  end

  # Seam for PayrollFilingEvidenceRecorder#verify_ready_correction_record!.
  #
  # Verifies that the correction matches the federal Form 941 amendment
  # identity and track, is ready or awaiting resubmission while still pending
  # IRS disposition, needs no manual CPA review, has a verified Column 2
  # baseline, and has an up-to-date inputs fingerprint. Full transactional
  # locking, submission-date statute re-evaluation, baseline freshness, and
  # atomic filing-record binding run inside PayrollFilingEvidenceRecorder.
  def self.ready_for_filing_amendment?(record, filing_type:, tax_year:, quarter:, agency:, amendment_track:)
    return false unless record.is_a?(self)
    return false unless filing_type.to_s == "federal_941"
    return false unless agency.to_s == ""
    return false unless record.tax_year == tax_year.to_i && record.quarter == quarter.to_i
    return false unless record.amendment_track == amendment_track.to_s
    return false unless record.status.in?(%w[ready_to_file filed])
    return false unless record.pending_irs_disposition?
    return false if record.manual_cpa_review_required?
    return false if record.baseline_verified_at.blank? || record.inputs_fingerprint.blank?

    record.compute_inputs_fingerprint == record.inputs_fingerprint
  end

  # Deterministic SHA-256 fingerprint over all staff-controlled Form 941-X
  # inputs so editing lines, statute facts, Schedule B, Part 2 certifications,
  # CAWR/W-2c linkage, or Part 4 explanation invalidates prior readiness.
  def compute_inputs_fingerprint(line_inputs: nil)
    lines = if line_inputs
      line_inputs.to_h.stringify_keys.slice(*Form941x::Calculator::LINE_KEYS)
    else
      line_values.to_h.stringify_keys.slice(*Form941x::Calculator::LINE_KEYS)
    end
    payload = {
      company_id: company_id,
      tax_year: tax_year,
      quarter: quarter,
      process_type: process_type,
      amendment_track: amendment_track,
      includes_us_fit_withholding: includes_us_fit_withholding == true,
      irc_3509_applicable: irc_3509_applicable == true,
      original_filing_record_id: original_filing_record_id,
      external_original_reference: external_original_reference,
      external_original_document_id: external_original_document_id,
      overreporting_recovery_kind: overreporting_recovery_kind,
      unpaid_assessment_reference: unpaid_assessment_reference,
      prior_claim_for_same_overpayment: prior_claim_for_same_overpayment == true,
      prior_claim_reference: prior_claim_reference,
      overpayment_category_key: overpayment_category_key,
      distinct_overpayment_note: distinct_overpayment_note,
      irs_adjustment_impermissible_notice: irs_adjustment_impermissible_notice == true,
      irs_impermissible_notice_reference: irs_impermissible_notice_reference,
      discovery_date: discovery_date&.iso8601,
      expected_filing_date: expected_filing_date&.iso8601,
      overpayment_paid_on: overpayment_paid_on&.iso8601,
      lookback_eligible_payment_total: lookback_eligible_payment_total && Form941x::Calculator.format_money(lookback_eligible_payment_total),
      underpayment_paid_on: underpayment_paid_on&.iso8601,
      underpayment_payment_reference: underpayment_payment_reference,
      interest_free_exclusion_reason: interest_free_exclusion_reason,
      qualifying_postmark_proof: qualifying_postmark_proof,
      has_statute_consent_agreement: has_statute_consent_agreement == true,
      consent_executed_on: consent_executed_on&.iso8601,
      consent_assessment_expires_on: consent_assessment_expires_on&.iso8601,
      consent_refund_expires_on: consent_refund_expires_on&.iso8601,
      statute_extension_authority: statute_extension_authority,
      statute_extension_document_id: statute_extension_document_id,
      statute_extension_recoverable_cap: statute_extension_recoverable_cap && Form941x::Calculator.format_money(statute_extension_recoverable_cap),
      lines: lines,
      schedule_b_mode: schedule_b_mode,
      amended_schedule_b: amended_schedule_b,
      part2_certifications: part2_certifications || {},
      cawr_w2_certification: cawr_w2_certification || {},
      linked_w2c_batch_id: linked_w2c_batch_id,
      linked_w2c_batch_fica_summary: linked_w2c_batch_fica_summary,
      part4_explanation: part4_explanation
    }
    Digest::SHA256.hexdigest(canonical_json(payload))
  end

  def linked_w2c_batch_fica_summary
    return nil if linked_w2c_batch_id.blank?

    batch = W2cCorrectionBatch.includes(:items).find_by(id: linked_w2c_batch_id, company_id: company_id)
    return { missing: true } unless batch

    w3c = W2c::W3cTotals.call(batch.items.to_a)
    boxes = w3c.fetch(:boxes)
    {
      id: batch.id,
      voided: batch.status == "voided",
      tax_year: batch.tax_year,
      target_agencies: Array(batch.target_agencies).map(&:to_s).sort,
      employee_count: w3c[:employee_count],
      fica_deltas: Form941x::CertificationsValidator::FICA_COMPARISON_LABELS.keys.index_with do |field|
        boxes.dig(field, :difference) || "0.00"
      end
    }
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

  def paired?
    paired_941x_correction_id.present?
  end

  def paired_with_claim?
    return false unless process_type == "underreported"
    return true if @paired_with_claim_override == true
    return false if paired_941x_correction_id.blank?

    partner = if association(:paired_941x_correction).loaded?
      paired_941x_correction
    else
      self.class.find_by(id: paired_941x_correction_id, company_id: company_id)
    end
    partner&.process_type == "overreported_claim"
  end

  def pending_irs_disposition?
    irs_disposition == "pending"
  end

  def terminal_irs_disposition?
    TERMINAL_IRS_DISPOSITIONS.include?(irs_disposition)
  end

  def editable?
    EDITABLE_STATUSES.include?(status) && pending_irs_disposition? &&
      (amendment_filing_record_id.nil? || amendment_filing_record&.status == "rejected")
  end

  def reopenable_after_rejection?
    status == "filed" && pending_irs_disposition? && amendment_filing_record&.status == "rejected"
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

  def amended_schedule_b_is_object
    return if amended_schedule_b.nil? || amended_schedule_b.is_a?(Hash)

    errors.add(:amended_schedule_b, "must be an object")
  end

  def linked_w2c_batch_matches_company_and_year
    return if linked_w2c_batch_id.blank?
    return unless new_record? || will_save_change_to_linked_w2c_batch_id? || advancing_on_original?

    batch = W2cCorrectionBatch.find_by(id: linked_w2c_batch_id, company_id: company_id)
    unless batch && batch.tax_year == tax_year && batch.status != "voided" && batch.targets?("ssa")
      errors.add(:linked_w2c_batch_id, "must be an eligible non-void SSA W-2c correction batch for this company and tax year")
    end
  end

  def canonical_json(value)
    case value
    when Hash then "{#{value.map { |k, v| [ k.to_s, v ] }.sort_by(&:first).map { |k, v| "#{k.to_json}:#{canonical_json(v)}" }.join(',')}}"
    when Array then "[#{value.map { |entry| canonical_json(entry) }.join(',')}]"
    else value.to_json
    end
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

  def paired_correction_consistency
    return if paired_941x_correction_id.blank?
    return unless new_record? || will_save_change_to_paired_941x_correction_id?

    if persisted? && paired_941x_correction_id == id
      errors.add(:paired_941x_correction_id, "cannot reference itself")
      return
    end
    if correction_group_id.blank?
      errors.add(:correction_group_id, "must be present when paired with another Form 941-X correction")
      return
    end

    partner = self.class.find_by(id: paired_941x_correction_id, company_id: company_id)
    unless partner &&
        partner.tax_year == tax_year &&
        partner.quarter == quarter &&
        partner.correction_group_id == correction_group_id &&
        partner.amendment_track != amendment_track
      errors.add(:paired_941x_correction_id, "must reference an opposite-track sibling in the same quarter and correction group")
    end
  end
end
