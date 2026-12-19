# frozen_string_literal: true

require "digest"

# Staff-only W-2c / W-3c correction batch for one company and tax year.
# Each target agency (SSA, Guam DRT) links either an in-app original
# W-2GU / W-3SS filing record or an independent external original reference.
class W2cCorrectionBatch < ApplicationRecord
  SWITCH_KEY = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY
  AGENCIES = %w[ssa drt].freeze
  AGENCY_LABELS = { "ssa" => "Social Security Administration", "drt" => "Guam DRT" }.freeze
  TARGET_AGENCY_SETS = [ %w[ssa drt], %w[ssa], %w[drt] ].freeze
  STATUSES = %w[draft reviewed ready_to_file filed voided].freeze
  EDITABLE_STATUSES = %w[draft].freeze
  VOIDABLE_STATUSES = %w[draft reviewed ready_to_file].freeze
  SSA_SUBMISSION_CHANNELS = %w[efw2c_upload bso_direct_entry paper_ssa not_applicable_guam_only].freeze
  ACCEPTED_FILING_STATUSES = %w[accepted accepted_with_errors].freeze
  # In-app originals that can never be confirmed SSA Complete.
  SSA_COMPLETE_BLOCKED_STATUSES = %w[rejected submitted].freeze
  EXTERNAL_REFERENCE_KEYS = %w[
    provider_label confirmation_number original_filed_on original_medium efile_required_for_original notes
  ].freeze
  EXTERNAL_ORIGINAL_MEDIUMS = PayrollFilingRecord::EXTERNAL_ORIGINAL_MEDIUMS
  DRT_SIBLING_STATUSES = %w[not_started prepared submitted accepted rejected].freeze
  DRT_SIBLING_CHANNELS = %w[guamtax_upload paper_drt in_person_drt].freeze
  DRT_SIBLING_KEYS = %w[channel status reference submitted_on notes updated_at updated_by_id].freeze
  BASELINE_ADJUSTMENT_SOURCES = %w[agency_examination outside_correction].freeze
  EVIDENCE_AUDIT_ACTION = "w2c_correction_batches#evidence_linked"
  EFW2C_DOWNLOAD_AUDIT_ACTION = "efw2c#download"
  SSA_COMPLETE_METADATA_KEYS = %w[
    verified_on reference_or_note verified_by_id verified_at
    original_source original_status original_filing_record_id external_reference_fingerprint
  ].freeze

  belongs_to :company
  belongs_to :ssa_original_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :drt_original_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :ssa_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :drt_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :ssa_external_original_document, class_name: "ClientDocument", optional: true
  belongs_to :drt_external_original_document, class_name: "ClientDocument", optional: true
  belongs_to :baseline_verified_by, class_name: "User", optional: true
  belongs_to :prepared_by, class_name: "User", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :items,
           -> { order(:employee_id, :id) },
           class_name: "W2cCorrectionItem",
           dependent: :restrict_with_error,
           inverse_of: :w2c_correction_batch
  has_many :form_941x_corrections,
           foreign_key: :linked_w2c_batch_id,
           dependent: :restrict_with_error,
           inverse_of: :linked_w2c_batch
  has_many :agency_notices,
           foreign_key: :linked_w2c_batch_id,
           dependent: :restrict_with_error,
           inverse_of: :linked_w2c_batch

  validates :tax_year, numericality: { only_integer: true, greater_than_or_equal_to: 2000, less_than_or_equal_to: 2200 }
  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :sequence_number, uniqueness: { scope: %i[company_id tax_year] }
  validates :status, inclusion: { in: STATUSES }
  validates :ssa_submission_channel, inclusion: { in: SSA_SUBMISSION_CHANNELS }, allow_nil: true
  validates :reason_summary, length: { maximum: 4000 }, allow_nil: true
  validates :inputs_fingerprint, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validate :target_agencies_allowed
  validate :company_eligible
  validate :original_links_consistent
  validate :external_references_valid
  validate :external_documents_belong_to_company
  validate :jsonb_shapes
  validate :free_text_has_no_ssn

  scope :not_voided, -> { where.not(status: "voided") }
  scope :for_agency, ->(agency) { where("target_agencies ? :agency", agency: agency) }

  # Seam for PayrollFilingEvidenceRecorder#verify_ready_correction_record!.
  # Verifies that this W-2c batch is ready (or partially filed on its other
  # agency) and satisfies all statutory/channel prerequisites to back an SSA
  # or Guam DRT W-2GU / W-3SS amendment filing record.
  def self.ready_for_filing_amendment?(record, filing_type:, tax_year:, quarter:, agency:, amendment_track:, as_of: nil)
    return false unless record.is_a?(self)
    return false unless filing_type.to_s == "w2_gu_w3_ss" && quarter.nil? && amendment_track.to_s.empty?
    return false unless agency.to_s.in?(AGENCIES)
    return false unless record.tax_year == tax_year.to_i && record.targets?(agency.to_s)
    return false unless record.status.in?(%w[ready_to_file filed])
    return false if record.inputs_fingerprint.blank? || record.baseline_verified_at.blank?
    return false unless record.inputs_fingerprint == record.compute_inputs_fingerprint
    return false if record.items.empty?

    linked = record.agency_filing_record_for(agency.to_s)
    return false if linked.present? && linked.status != "rejected"

    if agency.to_s == "ssa"
      return false unless record.ssa_original_complete_verified?
      return false unless W2c::Readiness.ssa_complete_blockers(record).empty?

      eligibility = W2c::ChannelEligibility.evaluate(record, as_of: as_of)
      return false unless eligibility.eligible? && eligibility.effective_channel.in?(W2c::ChannelEligibility::SSA_CHANNELS)
      return false if eligibility.effective_channel == "efw2c_upload" && !record.efw2c_download_recorded?
    else
      return false unless W2c::Readiness.original_blockers(record, "drt").empty?
      return false unless W2c::Readiness.drt_original_blockers(record).empty?
    end

    true
  end

  # True when the agency accepted the filing record: accepted or accepted
  # with errors now, or later marked needs_correction after an accepted
  # outcome (the agency still applied those amounts). Submitted and rejected
  # records that were never accepted do not count.
  def self.agency_accepted_record?(record)
    return false unless record
    return true if record.status.in?(ACCEPTED_FILING_STATUSES)
    return false unless record.status == "needs_correction"

    record.events.any? { |event| event.event_type.in?(ACCEPTED_FILING_STATUSES) }
  end

  # Stable digest of an external original reference, so SSA Complete stays
  # bound to the exact original it was confirmed against.
  def self.external_reference_fingerprint(reference)
    return nil if reference.blank?

    Digest::SHA256.hexdigest(reference.to_h.transform_keys(&:to_s).sort.to_h.to_json)
  end

  def self.next_sequence_number(company_id:, tax_year:)
    where(company_id: company_id, tax_year: tax_year).maximum(:sequence_number).to_i + 1
  end

  def targets?(agency)
    Array(target_agencies).include?(agency)
  end

  def combined?
    Array(target_agencies).sort == AGENCIES.sort
  end

  def editable?
    EDITABLE_STATUSES.include?(status)
  end

  def voidable?
    VOIDABLE_STATUSES.include?(status)
  end

  def original_filing_record_for(agency)
    agency == "ssa" ? ssa_original_filing_record : drt_original_filing_record
  end

  def external_reference_for(agency)
    agency == "ssa" ? ssa_external_original_reference : drt_external_original_reference
  end

  def external_document_for(agency)
    agency == "ssa" ? ssa_external_original_document : drt_external_original_document
  end

  def agency_filing_record_for(agency)
    agency == "ssa" ? ssa_filing_record : drt_filing_record
  end

  # A prior batch counts toward the cumulative baseline only once it was
  # filed and the agency accepted the linked amendment filing record.
  def accepted_by?(agency)
    return false unless status == "filed" && targets?(agency)

    self.class.agency_accepted_record?(agency_filing_record_for(agency))
  end

  # Staff confirmed both agencies' filed originals hold the same shared
  # federal / identity values (needed when no W-2c history verifies them).
  def shared_baseline_attested?
    attestation = shared_baseline_attestation || {}
    attestation["ssa_baseline_verified"] == true && attestation["drt_baseline_verified"] == true
  end

  def ssa_external_reference_fingerprint
    self.class.external_reference_fingerprint(ssa_external_original_reference)
  end

  # Any amendment filing record (other than a rejected one) that points at
  # this batch, through the batch's own links or a recorded filing event.
  def linked_to_amendment_filing?
    return true if ssa_filing_record_id.present? || drt_filing_record_id.present?

    PayrollFilingEvent.joins(:payroll_filing_record)
      .where(company_id: company_id, correction_record_type: self.class.name, correction_record_id: id)
      .where.not(payroll_filing_records: { status: "rejected" })
      .exists?
  end

  def latest_efw2c_download_audit(fingerprint: inputs_fingerprint)
    return nil if fingerprint.blank?

    AuditLog.where(company_id: company_id, action: EFW2C_DOWNLOAD_AUDIT_ACTION)
      .where("metadata->>'batch_fingerprint' = :fp", fp: fingerprint)
      .where("metadata->>'batch_id' = :bid OR metadata->>'w2c_correction_batch_id' = :bid", bid: id.to_s)
      .order(created_at: :desc, id: :desc)
      .first
  end

  def efw2c_download_recorded?(fingerprint: inputs_fingerprint)
    latest_efw2c_download_audit(fingerprint: fingerprint).present?
  end

  # SHA-256 over canonical batch inputs and items. SSNs enter only as keyed
  # digests, so SSN edits change the fingerprint without exposing digits.
  def compute_inputs_fingerprint
    payload = {
      company_id: company_id,
      tax_year: tax_year,
      sequence_number: sequence_number,
      target_agencies: Array(target_agencies),
      ssa_submission_channel: ssa_submission_channel,
      manual_ssa_review_required: manual_ssa_review_required,
      ssa_original_filing_record_id: ssa_original_filing_record_id,
      drt_original_filing_record_id: drt_original_filing_record_id,
      ssa_external_original_reference: ssa_external_original_reference,
      ssa_external_original_document_id: ssa_external_original_document_id,
      drt_external_original_reference: drt_external_original_reference,
      drt_external_original_document_id: drt_external_original_document_id,
      ssa_original_complete_verified: ssa_original_complete_verified,
      ssa_original_complete_metadata: ssa_original_complete_metadata,
      shared_baseline_attestation: shared_baseline_attestation,
      baseline_adjustments: baseline_adjustments,
      reason_summary: reason_summary,
      items: W2cCorrectionItem.where(w2c_correction_batch_id: id, company_id: company_id).order(:employee_id, :id).map do |item|
        {
          employee_id: item.employee_id,
          before_ssn_digest: W2c::Ssn.digest(item.before_ssn),
          after_ssn_digest: W2c::Ssn.digest(item.effective_after_ssn_digits),
          before_values: item.canonical_before,
          after_values: item.canonical_after,
          correction_reason: item.correction_reason
        }
      end
    }
    Digest::SHA256.hexdigest(canonical_json(payload))
  end

  def display_name
    "W-2c batch #{tax_year}-#{sequence_number}"
  end

  private

  def canonical_json(value)
    case value
    when Hash then "{#{value.map { |k, v| [ k.to_s, v ] }.sort_by(&:first).map { |k, v| "#{k.to_json}:#{canonical_json(v)}" }.join(',')}}"
    when Array then "[#{value.map { |entry| canonical_json(entry) }.join(',')}]"
    else value.to_json
    end
  end

  def target_agencies_allowed
    return if TARGET_AGENCY_SETS.include?(Array(target_agencies))

    errors.add(:target_agencies, "must be SSA and Guam DRT, SSA only, or Guam DRT only")
  end

  def company_eligible
    return unless company

    errors.add(:base, "Test workspaces cannot prepare W-2c corrections") if company.practice_copy?
    errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE) if company.legacy_demo?
  end

  def original_links_consistent
    AGENCIES.each do |agency|
      record = original_filing_record_for(agency)
      next unless record

      errors.add(:"#{agency}_original_filing_record", "must belong to this company") if record.company_id != company_id
      unless record.filing_type == "w2_gu_w3_ss" && record.tax_year == tax_year && record.original?
        errors.add(:"#{agency}_original_filing_record", "must be this tax year's original W-2GU / W-3SS filing")
      end
      allowed_agencies = tax_year.to_i < YearEnd::Checklist::FIRST_TAX_YEAR ? [ agency, "legacy" ] : [ agency ]
      unless record.agency.in?(allowed_agencies)
        errors.add(:"#{agency}_original_filing_record", "must be the #{AGENCY_LABELS.fetch(agency)} original")
      end
      if external_reference_for(agency).present? || external_document_for(agency).present?
        errors.add(:base, "#{AGENCY_LABELS.fetch(agency)}: choose either the in-app original or an external original, not both")
      end
    end
  end

  def external_references_valid
    AGENCIES.each do |agency|
      reference = external_reference_for(agency)
      next if reference.nil?

      unless reference.is_a?(Hash)
        errors.add(:"#{agency}_external_original_reference", "must be an object")
        next
      end
      keys = reference.keys.map(&:to_s)
      if (keys & PayrollFilingRecord::FORBIDDEN_EXTERNAL_ORIGINAL_REFERENCE_KEYS).any?
        errors.add(:"#{agency}_external_original_reference", "cannot contain document IDs; upload or link proof instead")
      end
      unknown = keys - EXTERNAL_REFERENCE_KEYS
      errors.add(:"#{agency}_external_original_reference", "has unknown field #{W2c::Fields.echo(unknown.first)}") if unknown.any?
      filed_on = reference["original_filed_on"]
      if filed_on.present?
        date = Date.iso8601(filed_on.to_s) rescue nil
        if date.nil?
          errors.add(:"#{agency}_external_original_reference", "original filed date must be YYYY-MM-DD")
        elsif date > PayrollBusinessClock.today
          errors.add(:"#{agency}_external_original_reference", "original filed date cannot be in the future")
        end
      end
      medium = reference["original_medium"]
      if medium.present? && !medium.in?(EXTERNAL_ORIGINAL_MEDIUMS)
        errors.add(:"#{agency}_external_original_reference", "original medium must be electronic or paper")
      end
    end
  end

  def external_documents_belong_to_company
    AGENCIES.each do |agency|
      document = external_document_for(agency)
      next unless document

      errors.add(:"#{agency}_external_original_document", "must belong to this company") if document.company_id != company_id
    end
  end

  def jsonb_shapes
    errors.add(:ssa_original_complete_metadata, "must be an object") unless ssa_original_complete_metadata.is_a?(Hash)
    errors.add(:drt_sibling_tracking, "must be an object") unless drt_sibling_tracking.is_a?(Hash)
    errors.add(:baseline_adjustments, "must be a list") unless baseline_adjustments.is_a?(Array)
    errors.add(:shared_baseline_attestation, "must be an object") unless shared_baseline_attestation.is_a?(Hash)
  end

  # Free text reaches JSON, PDFs, and logs, so SSN-shaped text is refused
  # everywhere staff can type. Messages never repeat the rejected value.
  def free_text_has_no_ssn
    message = "cannot contain an SSN. Refer to the employee by name instead."
    errors.add(:reason_summary, message) if W2c::Fields.ssn_text?(reason_summary)
    { drt_sibling_tracking: drt_sibling_tracking, ssa_original_complete_metadata: metadata_without_digest,
      shared_baseline_attestation: shared_baseline_attestation }.each do |attribute, value|
      errors.add(attribute, message) if W2c::Fields.contains_ssn?(value)
    end
    errors.add(:baseline_adjustments, message) if W2c::Fields.baseline_adjustments_contain_ssn?(baseline_adjustments)
    # Every key and value of an external original reference, at any depth,
    # including the confirmation number.
    AGENCIES.each do |agency|
      reference = external_reference_for(agency)
      errors.add(:"#{agency}_external_original_reference", message) if W2c::Fields.contains_ssn?(reference)
    end
  end

  # The external original's SHA-256 digest is hex, which can hold nine
  # digits in a row; it is not free text.
  def metadata_without_digest
    metadata = ssa_original_complete_metadata
    return metadata unless metadata.is_a?(Hash) && metadata["external_reference_fingerprint"].to_s.match?(/\A[0-9a-f]{64}\z/)

    metadata.except("external_reference_fingerprint")
  end
end
