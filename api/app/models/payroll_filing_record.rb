# frozen_string_literal: true

class PayrollFilingRecord < ApplicationRecord
  QUARTERLY_TYPES = %w[form_500_payment w1 swica federal_941].freeze
  ANNUAL_TYPES = %w[w2_gu_w3_ss form_1099_nec].freeze
  FILING_TYPES = (QUARTERLY_TYPES + ANNUAL_TYPES).freeze
  STATUSES = %w[submitted accepted accepted_with_errors rejected needs_correction].freeze
  OUTCOME_STATUSES = %w[accepted accepted_with_errors rejected].freeze
  SUPERSEDABLE_STATUSES = %w[rejected accepted_with_errors needs_correction].freeze
  AMENDABLE_STATUSES = %w[accepted accepted_with_errors needs_correction].freeze
  FILING_KINDS = %w[original amendment].freeze
  AMENDMENT_TRACKS = %w[adjustment claim].freeze
  EXTERNAL_ORIGINAL_REFERENCE_KEYS = %w[
    provider_label
    confirmation_number
    original_filed_on
    original_medium
    efile_required_for_original
    notes
  ].freeze
  EXTERNAL_ORIGINAL_MEDIUMS = %w[electronic paper].freeze
  FORBIDDEN_EXTERNAL_ORIGINAL_REFERENCE_KEYS = %w[
    document_id
    client_document_id
    external_original_document_id
  ].freeze
  IDENTITY_ATTRIBUTES = %w[
    company_id
    filing_type
    tax_year
    quarter
    agency
    filing_kind
    sequence_number
  ].freeze
  FROZEN_PRESERVED_ATTRIBUTES = %w[
    id
    company_id
    filing_type
    tax_year
    quarter
    agency
    filing_kind
    sequence_number
    amendment_track
    supersedes_filing_record_id
    effective_baseline_filing_record_id
    correction_group_id
    submitted_at
    confirmation_number
    source_snapshot
    source_fingerprint
    external_original_reference
    external_original_document_id
    created_at
  ].freeze

  belongs_to :company
  belongs_to :supersedes_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :effective_baseline_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :external_original_document, class_name: "ClientDocument", optional: true
  has_many :superseded_by_records,
           class_name: "PayrollFilingRecord",
           foreign_key: :supersedes_filing_record_id,
           dependent: :restrict_with_error,
           inverse_of: :supersedes_filing_record

  # A demo company never files; the database refuses these rows too.
  validate { errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE) if company&.legacy_demo? }
  has_many :events,
           -> { order(:occurred_at, :id) },
           class_name: "PayrollFilingEvent",
           dependent: :restrict_with_error,
           inverse_of: :payroll_filing_record
  has_many :agency_notices,
           foreign_key: :linked_filing_record_id,
           dependent: :restrict_with_error,
           inverse_of: :linked_filing_record

  scope :originals, -> { where(filing_kind: "original") }
  scope :amendments, -> { where(filing_kind: "amendment") }
  scope :active_originals, -> { originals.where(superseded_at: nil).where.not(status: "rejected") }
  scope :ordered_lineage, -> { order(:sequence_number, :id) }

  validates :filing_type, inclusion: { in: FILING_TYPES }
  validates :filing_kind, inclusion: { in: FILING_KINDS }
  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :status, inclusion: { in: STATUSES }
  validates :tax_year, numericality: { only_integer: true, greater_than_or_equal_to: 2000, less_than_or_equal_to: 2200 }
  validates :submitted_at, :confirmation_number, presence: true
  validates :source_fingerprint, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :sequence_number, uniqueness: { scope: %i[company_id filing_type tax_year quarter agency filing_kind amendment_track] }

  before_validation do
    self.agency = filing_type == "w2_gu_w3_ss" ? "legacy" : (filing_type == "form_1099_nec" ? "drt" : "") if agency.blank?
    self.filing_kind = "original" if filing_kind.blank?
    self.amendment_track = "" if amendment_track.nil?
  end

  validate do
    allowed = filing_type == "w2_gu_w3_ss" ? %w[ssa drt legacy] : (filing_type == "form_1099_nec" ? %w[drt] : [ "" ])
    errors.add(:agency, "is invalid for this filing") unless agency.in?(allowed)
  end
  validate :quarter_matches_filing_type
  validate :lineage_shape_constraints
  validate :lineage_uniqueness_constraints
  validate :preserved_lineage_immutability, on: :update

  # Selects the active non-rejected, non-superseded original if one exists;
  # otherwise falls back to the latest sequence_number original only when no
  # active replacement exists. Ignores amendment rows.
  def self.preferred_original_from(records)
    originals = Array(records).select(&:original?)
    return nil if originals.empty?

    active = originals.select { |record| record.superseded_at.nil? && record.status != "rejected" }
    pool = active.any? ? active : originals
    pool.max_by { |record| [ record.sequence_number.to_i, record.id.to_i ] }
  end

  def self.preferred_originals_by(records, &key_block)
    Array(records)
      .select(&:original?)
      .group_by(&key_block)
      .transform_values { |group| preferred_original_from(group) }
      .compact
  end

  def self.amendment_chain_state(records:, amendment_track: "", legacy_originals: [])
    all_records = Array(records)
    originals = all_records.select(&:original?)
    eligible_legacy_originals = Array(legacy_originals).select do |record|
      record.original? && record.filing_type == "w2_gu_w3_ss" && record.tax_year < YearEnd::Checklist::FIRST_TAX_YEAR
    end
    amendments = all_records
      .select { |record| record.amendment? && record.amendment_track == amendment_track.to_s }
      .sort_by { |record| [ record.sequence_number.to_i, record.id.to_i ] }
    active_original = originals.find { |record| record.superseded_at.nil? && record.status != "rejected" }
    legacy_active = if active_original.nil?
      eligible_legacy_originals.find { |record| record.superseded_at.nil? && record.status != "rejected" }
    end
    in_app_original = active_original || legacy_active
    amendable_original = in_app_original&.status&.in?(AMENDABLE_STATUSES) ? in_app_original : nil
    in_flight_amendment = amendments.find { |record| record.status == "submitted" }

    if amendments.any?
      chain_head = amendments.last
      effective_baseline = amendments.reverse.find { |record| record.status.in?(AMENDABLE_STATUSES) }
      if effective_baseline.nil? && chain_head.effective_baseline_filing_record_id.present?
        baseline_id = chain_head.effective_baseline_filing_record_id
        candidate_pool = originals + eligible_legacy_originals
        effective_baseline = candidate_pool.find { |record| record.id == baseline_id } ||
          chain_head.effective_baseline_filing_record
      end
    elsif amendable_original
      chain_head = amendable_original
      effective_baseline = amendable_original
    else
      chain_head = nil
      effective_baseline = nil
    end

    {
      amendments: amendments,
      originals: originals,
      legacy_originals: eligible_legacy_originals,
      active_original: active_original,
      in_app_original: in_app_original,
      amendable_original: amendable_original,
      in_flight_amendment: in_flight_amendment,
      chain_head: chain_head,
      effective_baseline: effective_baseline
    }
  end

  def agency_label
    { "ssa" => "Social Security (BSO)", "drt" => "Guam DRT (GuamTax)", "legacy" => "Agency not recorded", "" => nil }[agency]
  end

  def annual?
    filing_type.in?(ANNUAL_TYPES)
  end

  def original?
    filing_kind == "original"
  end

  def amendment?
    filing_kind == "amendment"
  end

  def superseded?
    superseded_at.present?
  end

  def has_amendment_children?
    return false unless persisted?

    self.class.where(company_id: company_id, filing_kind: "amendment", supersedes_filing_record_id: id).exists?
  end

  # True when any amendment exists for this original's filing, chained to it
  # or not. A pre-2026 annual W-2 original with no agency recorded also counts
  # SSA and DRT amendments. A correction or resubmission on the original would
  # then fork the filing history.
  def self.original_filing_amended?(company_id:, filing_type:, tax_year:, quarter:, agency:)
    agencies = [ agency ]
    if filing_type == "w2_gu_w3_ss" && tax_year.to_i < YearEnd::Checklist::FIRST_TAX_YEAR && agency == "legacy"
      agencies += %w[ssa drt]
    end

    amendments.where(company_id: company_id, filing_type: filing_type, tax_year: tax_year, quarter: quarter, agency: agencies).exists?
  end

  def filing_amended?
    return has_amendment_children? unless original?
    return false unless persisted?

    has_amendment_children? ||
      self.class.original_filing_amended?(company_id: company_id, filing_type: filing_type, tax_year: tax_year, quarter: quarter, agency: agency)
  end

  def display_name
    if amendment?
      return "Form 941-X" if filing_type == "federal_941"
      if filing_type == "w2_gu_w3_ss"
        return agency == "drt" ? "Form W-2cGU (Guam DRT)" : "Form W-2c / W-3c (SSA)"
      end
    end

    {
      "form_500_payment" => "Form 500 deposit",
      "w1" => "Guam W-1",
      "swica" => "SWICA / SW-2",
      "federal_941" => "Federal Form 941",
      "w2_gu_w3_ss" => "W-2GU / W-3SS wage submission",
      "form_1099_nec" => "1099-NEC / 1096 information return"
    }.fetch(filing_type)
  end

  private

  def quarter_matches_filing_type
    if annual? && quarter.present?
      errors.add(:quarter, "must be blank for annual filings")
    elsif !annual? && !quarter.in?(1..4)
      errors.add(:quarter, "must be 1, 2, 3, or 4 for quarterly filings")
    end
  end

  def lineage_shape_constraints
    unless amendment_track == "" || (filing_type == "federal_941" && amendment? && amendment_track.in?(AMENDMENT_TRACKS))
      errors.add(:amendment_track, "is only valid for Federal Form 941 amendments")
    end

    if persisted? && supersedes_filing_record_id.present? && supersedes_filing_record_id == id
      errors.add(:supersedes_filing_record_id, "cannot reference itself")
    end

    if amendment? && supersedes_filing_record_id.blank? && external_original_reference.blank?
      errors.add(:base, "Amendments must reference a prior filing record or an external original reference")
    end

    if amendment? && ((supersedes_filing_record_id.nil? && supersedes_filing_record.nil?) || supersedes_filing_record&.original?) && sequence_number.to_i != 1
      errors.add(:sequence_number, "must be 1 for the first amendment in a chain")
    end

    if original? && sequence_number.to_i > 1 && supersedes_filing_record_id.blank?
      errors.add(:supersedes_filing_record_id, "must be present for replacement originals")
    end

    if !(original? && sequence_number == 1) && !lineage_preserved?
      errors.add(:lineage_preserved, "must be true for amendments and replacement originals")
    end

    if superseded_at.present? && !lineage_preserved?
      errors.add(:lineage_preserved, "must be true when a filing record is superseded")
    end

    if supersedes_filing_record
      if supersedes_filing_record.company_id != company_id
        errors.add(:supersedes_filing_record, "must belong to the company")
      elsif original?
        if !supersedes_filing_record.original? ||
            supersedes_filing_record.filing_type != filing_type ||
            supersedes_filing_record.tax_year != tax_year ||
            supersedes_filing_record.quarter != quarter ||
            supersedes_filing_record.agency != agency ||
            supersedes_filing_record.sequence_number.to_i >= sequence_number.to_i
          errors.add(:supersedes_filing_record, "must be an earlier original for the same filing identity")
        elsif supersedes_filing_record.persisted? &&
            (!supersedes_filing_record.superseded? || !supersedes_filing_record.lineage_preserved?)
          errors.add(:supersedes_filing_record, "must be superseded with preserved lineage before replacement")
        end
      elsif amendment?
        valid_agency = supersedes_filing_record.agency == agency ||
          (filing_type == "w2_gu_w3_ss" &&
            tax_year.to_i < YearEnd::Checklist::FIRST_TAX_YEAR &&
            supersedes_filing_record.agency == "legacy" &&
            agency.in?(%w[ssa drt]))
        valid_parent_amendment = !supersedes_filing_record.amendment? ||
          (supersedes_filing_record.amendment_track == amendment_track &&
            supersedes_filing_record.sequence_number.to_i < sequence_number.to_i)
        if supersedes_filing_record.filing_type != filing_type ||
            supersedes_filing_record.tax_year != tax_year ||
            supersedes_filing_record.quarter != quarter ||
            !valid_agency ||
            !valid_parent_amendment
          errors.add(:supersedes_filing_record, "must be an earlier filing record for the same filing period, type, and track")
        elsif supersedes_filing_record.original? && supersedes_filing_record.superseded?
          errors.add(:supersedes_filing_record, "cannot supersede a superseded original filing")
        elsif supersedes_filing_record.original? && !supersedes_filing_record.status.in?(AMENDABLE_STATUSES)
          errors.add(:supersedes_filing_record, "must be an accepted original filing")
        elsif supersedes_filing_record.amendment? && supersedes_filing_record.status == "rejected"
          if correction_group_id != supersedes_filing_record.correction_group_id
            errors.add(:correction_group_id, "cannot change when retrying a rejected amendment")
          end
          if external_original_reference != supersedes_filing_record.external_original_reference
            errors.add(:external_original_reference, "cannot change when retrying a rejected amendment")
          end
          if external_original_document_id != supersedes_filing_record.external_original_document_id
            errors.add(:external_original_document_id, "cannot change when retrying a rejected amendment")
          end
        elsif supersedes_filing_record.amendment? && supersedes_filing_record.external_original_reference.present?
          if external_original_reference != supersedes_filing_record.external_original_reference
            errors.add(:external_original_reference, "cannot change on an external-original amendment chain")
          end
        end
      end
    end

    validate_external_original_reference if !external_original_reference.nil? && (new_record? || will_save_change_to_external_original_reference?)

    if effective_baseline_filing_record && effective_baseline_filing_record.company_id != company_id
      errors.add(:effective_baseline_filing_record, "must belong to the company")
    end

    if external_original_document
      if external_original_document.company_id != company_id
        errors.add(:external_original_document, "must belong to the company")
      elsif new_record? || will_save_change_to_external_original_document_id?
        if external_original_document.archived?
          errors.add(:external_original_document, "must be active and unarchived")
        elsif external_original_document.scan_status.in?(ClientDocumentScanner::BLOCKED_STATUSES)
          errors.add(:external_original_document, "is blocked by safety scan status")
        end
      end
    end
  end

  def validate_external_original_reference
    unless external_original_reference.is_a?(Hash)
      errors.add(:external_original_reference, "must be a JSON object")
      return
    end

    stringified = external_original_reference.transform_keys(&:to_s)
    if stringified.keys.any? { |key| key.in?(FORBIDDEN_EXTERNAL_ORIGINAL_REFERENCE_KEYS) || key.downcase.end_with?("document_id") }
      errors.add(:external_original_reference, "cannot contain document ID keys; use external_original_document_id instead")
      return
    end

    PayrollFilingEventRequestMatcher.normalize_external_original_reference(stringified, strict: true)
  rescue PayrollFilingEvidenceRecorder::Error => e
    errors.add(:external_original_reference, e.message)
  end

  def lineage_uniqueness_constraints
    return if company_id.blank? || filing_type.blank? || tax_year.blank?

    other_records = persisted? ? self.class.where.not(id: id) : self.class.all
    identity_scope = other_records.where(
      company_id: company_id,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: quarter,
      agency: agency
    )

    if original? && status != "rejected" && superseded_at.nil? &&
        identity_scope.originals.where(superseded_at: nil).where.not(status: "rejected").exists?
      errors.add(:filing_type, "already has an active original filing for this period")
    end

    if supersedes_filing_record_id.present? && status != "rejected" &&
        other_records.where(
          company_id: company_id,
          supersedes_filing_record_id: supersedes_filing_record_id,
          agency: agency,
          amendment_track: amendment_track
        ).where.not(status: "rejected").exists?
      errors.add(:supersedes_filing_record_id, "already has an active successor filing")
    elsif amendment? && supersedes_filing_record_id.present? &&
        other_records.where(
          company_id: company_id,
          supersedes_filing_record_id: supersedes_filing_record_id,
          agency: agency,
          amendment_track: amendment_track,
          filing_kind: "amendment"
        ).exists?
      errors.add(:supersedes_filing_record_id, "already has a successor amendment")
    end

    if amendment? && status == "submitted" &&
        identity_scope.amendments.where(amendment_track: amendment_track, status: "submitted").exists?
      errors.add(:status, "already has an in-flight amendment for this filing")
    end
  end

  def preserved_lineage_immutability
    was_preserved = attribute_in_database("lineage_preserved") == true
    now_preserved = lineage_preserved == true
    was_superseded = attribute_in_database("superseded_at").present?
    now_superseded = superseded_at.present?
    old_status = attribute_in_database("status")

    if has_amendment_children?
      if now_superseded && !was_superseded
        errors.add(:base, "Filing record cannot be superseded once an amendment exists")
        return
      end
      if will_save_change_to_status? && status.in?(%w[needs_correction submitted])
        errors.add(:status, "cannot transition from #{old_status} to #{status} once an amendment exists")
        return
      end
    end

    if (changed & IDENTITY_ATTRIBUTES).any? &&
        self.class.where(company_id: attribute_in_database("company_id"), supersedes_filing_record_id: id).exists?
      errors.add(:base, "Filing record identity cannot change once referenced by a replacement or amendment")
      return
    end

    if !was_preserved && !now_preserved
      if was_superseded || now_superseded
        errors.add(:base, "Superseded filing records must preserve lineage")
      end
      return
    end

    if was_preserved && !now_preserved
      errors.add(:lineage_preserved, "cannot be cleared once preserved")
      return
    end

    if (changed & FROZEN_PRESERVED_ATTRIBUTES).any?
      errors.add(:base, "Preserved filing submission evidence is immutable")
      return
    end

    if was_superseded
      errors.add(:base, "Superseded filing records are immutable")
      return
    end

    old_kind = attribute_in_database("filing_kind")

    if now_superseded
      valid_supersession = old_kind == "original" &&
        old_status.in?(SUPERSEDABLE_STATUSES) &&
        !will_save_change_to_status? &&
        !will_save_change_to_resolved_at? &&
        now_preserved
      errors.add(:base, "Filing record cannot be superseded in its current state") unless valid_supersession
      return
    end

    if will_save_change_to_status?
      valid_outcome = old_status == "submitted" && status.in?(OUTCOME_STATUSES)
      valid_correction = old_status.in?(%w[accepted accepted_with_errors]) &&
        status == "needs_correction" &&
        !will_save_change_to_resolved_at?
      unless valid_outcome || valid_correction
        errors.add(:status, "cannot transition from #{old_status} to #{status} on a preserved filing record")
      end
    elsif will_save_change_to_resolved_at?
      errors.add(:resolved_at, "can only change on an agency outcome transition")
    end
  end
end
