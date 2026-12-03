# frozen_string_literal: true

class EmployeeW4Election < ApplicationRecord
  PROFILE_ATTRIBUTES = %i[
    filing_status
    allowances
    additional_withholding
    w4_dependent_credit
    w4_step2_multiple_jobs
    w4_step4a_other_income
    w4_step4b_deductions
    w4_form_version
    w4_signed_on
    w4_source_reference
    w4_effective_on
  ].freeze
  SNAPSHOT_ATTRIBUTES = PROFILE_ATTRIBUTES - [ :w4_effective_on ]
  # Stored on the election only. They have no employees cache column, so they
  # stay out of PROFILE_ATTRIBUTES and reach snapshots and fingerprints only
  # when true (see #engine_flags).
  ELECTION_ONLY_ATTRIBUTES = %i[withholding_exempt exempt_tax_year nonresident_alien].freeze
  ENGINE_FLAGS = %w[withholding_exempt nonresident_alien].freeze
  # Receipt evidence. Never compared, cached, or used by the engine.
  EVIDENCE_ATTRIBUTES = %i[received_on receipt_method employee_change_request_id employee_w4_signature_id employee_withholding_letter_id].freeze
  RECEIPT_METHODS = %w[employee_esign assisted_esign paper agency_letter system].freeze
  SOURCES = %w[
    default_withholding staff client_approved client_direct employee_creation legacy_profile quickbooks_history
    employee_esigned paper agency_lock_in agency_release system_exempt_lapse
  ].freeze
  SIGNED_FORM_SOURCES = %w[staff client_approved client_direct employee_creation employee_esigned paper].freeze
  RECEIPT_REQUIRED_SOURCES = %w[employee_esigned paper].freeze
  # Agency letters and the exempt lapse carry no employee signature.
  AGENCY_SOURCES = %w[agency_lock_in agency_release].freeze
  UNSIGNED_SOURCES = [ *AGENCY_SOURCES, "system_exempt_lapse" ].freeze
  NONRESIDENT_ALIEN_FILING_STATUSES = %w[single married_separate].freeze

  EFFECTIVE_BEFORE_SIGNATURE_MESSAGE = "Set the effective date on or after the date the W-4 was signed.".freeze

  DEFAULT_PROFILE_ATTRIBUTES = {
    filing_status: "single", allowances: 0, additional_withholding: 0,
    w4_dependent_credit: 0, w4_step2_multiple_jobs: false, w4_step4a_other_income: 0,
    w4_step4b_deductions: 0, w4_form_version: 2020,
    w4_signed_on: nil, w4_source_reference: nil, w4_effective_on: nil
  }.freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :employee_change_request, optional: true
  belongs_to :employee_w4_signature, optional: true
  belongs_to :employee_withholding_letter, optional: true
  validates :employee_withholding_letter, presence: true, if: -> { source.in?(AGENCY_SOURCES) }
  # The election a paper correction replaces. Same worker, enforced by a composite foreign key.
  belongs_to :corrects_election, class_name: "EmployeeW4Election", optional: true
  has_many :signed_form_uploads, class_name: "EmployeeSignedFormUpload", dependent: :restrict_with_error

  validates :employee_w4_signature, presence: true, if: -> { source == "employee_esigned" }
  validate :w4_evidence_matches_employee
  validate :agency_evidence_matches_election

  validates :effective_on, presence: true
  validates :filing_status, inclusion: { in: %w[single married married_separate head_of_household] }
  validates :allowances, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :additional_withholding, :w4_dependent_credit, :w4_step4a_other_income, :w4_step4b_deductions,
    numericality: { greater_than_or_equal_to: 0 }
  validates :w4_source_reference, length: { maximum: 255 }, allow_nil: true
  validates :w4_form_version,
    numericality: { only_integer: true, greater_than_or_equal_to: 1987, less_than_or_equal_to: ->(_) { Date.current.year + 1 } }
  validates :source, inclusion: { in: SOURCES }
  validates :reason, presence: true
  validates :receipt_method, inclusion: { in: RECEIPT_METHODS }, allow_nil: true
  validates :received_on, presence: true, if: -> { source.in?(RECEIPT_REQUIRED_SOURCES) }
  validates :exempt_tax_year, numericality: { only_integer: true, greater_than_or_equal_to: 2020 }, allow_nil: true
  validate :effective_date_on_or_after_signed_date
  validate :received_on_or_after_signed_date
  validate :exempt_claim_has_no_other_entries
  validate :nonresident_alien_election_shape
  validate :unsigned_source_has_no_signed_date
  validate :company_matches_employee
  validate :creator_belongs_to_company_organization
  validate :corrects_election_is_same_worker

  before_update :prevent_mutation
  before_destroy :prevent_mutation

  scope :chronological, -> { order(effective_on: :asc, created_at: :asc, id: :asc) }
  scope :recent_first, -> { order(effective_on: :desc, created_at: :desc, id: :desc) }
  scope :effective_on, ->(date) { where("effective_on <= ?", date).recent_first }

  def profile_attributes
    SNAPSHOT_ATTRIBUTES.index_with { |attribute| public_send(attribute) }
      .merge(w4_effective_on: effective_on)
  end

  def setup_copy_attributes
    # Links to other rows point at the source company's records; a copy can't keep them.
    copy = attributes.except("id", "created_at", "updated_at", "employee_change_request_id", "employee_w4_signature_id",
      "corrects_election_id", "employee_withholding_letter_id")
    # An e-signed source requires the original worker's signature. Keep the
    # imported election values and dates without attributing a signature to the copy.
    copy["source"] = "staff" if source == "employee_esigned" || source.in?(AGENCY_SOURCES)
    copy
  end

  # Used only when promoting a migration rehearsal to live alongside remapped
  # W-4 evidence rows (signatures, requests, letters, and corrections).
  def promotion_copy_attributes
    attributes.except("id", "created_at", "updated_at")
  end

  def election_only_attributes
    ELECTION_ONLY_ATTRIBUTES.index_with { |attribute| public_send(attribute) }
  end

  # The flags payroll records in snapshots and fingerprints, only when true,
  # so every election that claims neither keeps its existing digests.
  def engine_flags
    ENGINE_FLAGS.select { |flag| public_send(flag) == true }.index_with(true)
  end

  def derived_letter_provenance
    if new_record? && employee_withholding_letter_id
      { "withholding_letter_id" => employee_withholding_letter_id }
    else
      {}
    end
  end

  def linked_signed_form_uploads
    direct = EmployeeSignedFormUpload.where(company_id: company_id, employee_id: employee_id, employee_w4_election_id: id)
    return direct unless employee_change_request_id

    direct.or(EmployeeSignedFormUpload.where(company_id: company_id, employee_id: employee_id, employee_change_request_id: employee_change_request_id))
  end

  def effective_before_signature?
    source.in?(SIGNED_FORM_SOURCES) &&
      effective_on && w4_signed_on && effective_on < w4_signed_on
  end

  private

  def agency_evidence_matches_election
    letter = employee_withholding_letter
    return unless letter

    matching_source = letter.release? ? "agency_release" : "agency_lock_in"
    return if source == matching_source && letter.outcome == "election_appended" && receipt_method == "agency_letter" &&
      received_on == letter.received_on && effective_on == letter.effective_on

    errors.add(:employee_withholding_letter, "must match the agency election")
  end

  def w4_evidence_matches_employee
    [ employee_change_request, employee_w4_signature, employee_withholding_letter ].compact.each do |record|
      if record.employee_id != employee_id || record.company_id != company_id
        errors.add(:base, "W-4 evidence must belong to the employee")
      end
    end
    if employee_change_request && !employee_change_request.w4?
      errors.add(:employee_change_request, "must be a W-4 request")
    end
  end

  def effective_date_on_or_after_signed_date
    errors.add(:w4_effective_on, EFFECTIVE_BEFORE_SIGNATURE_MESSAGE) if effective_before_signature?
  end

  # A form never governs wages paid before the employer received it.
  def received_on_or_after_signed_date
    errors.add(:received_on, "can't be before the date the W-4 was signed") if received_on && w4_signed_on && received_on < w4_signed_on
    return unless source.in?(RECEIPT_REQUIRED_SOURCES) && received_on && effective_on && effective_on < received_on

    errors.add(:w4_effective_on, "Set the effective date on or after the date the W-4 was received.")
  end

  # Form W-4 (2026): an exempt claimant completes only Steps 1(a), 1(b) and 5.
  # Single is the engine placeholder for the blank Step 1(c).
  def exempt_claim_has_no_other_entries
    unless withholding_exempt
      errors.add(:exempt_tax_year, "applies only to an exempt claim") if exempt_tax_year.present?
      return
    end

    errors.add(:exempt_tax_year, "is required for an exempt claim") if exempt_tax_year.blank?
    if effective_on.present? && exempt_tax_year.present?
      edition = W4FormEdition.for(exempt_tax_year)
      if edition && effective_on > edition.exempt_renewal_deadline
        errors.add(:w4_effective_on, "can't be after the #{edition.year} exempt renewal deadline (#{edition.exempt_renewal_deadline.iso8601})")
      end
    end
    entries = filing_status != "single" || w4_step2_multiple_jobs ||
      [ w4_dependent_credit, w4_step4a_other_income, w4_step4b_deductions, additional_withholding ].any? { |amount| amount.to_d.nonzero? }
    errors.add(:withholding_exempt, "can't be claimed with filing status or Step 2 to Step 4 entries") if entries
    errors.add(:nonresident_alien, "can't claim exempt") if nonresident_alien
  end

  # Notice 1392: Single or Married filing separately, and never exempt.
  def nonresident_alien_election_shape
    return unless nonresident_alien && !withholding_exempt
    return if filing_status.in?(NONRESIDENT_ALIEN_FILING_STATUSES)

    errors.add(:filing_status, "must be single or married filing separately for a nonresident alien")
  end

  def unsigned_source_has_no_signed_date
    errors.add(:w4_signed_on, "must be blank for #{source.humanize(capitalize: false)}") if source.in?(UNSIGNED_SOURCES) && w4_signed_on
  end

  def corrects_election_is_same_worker
    return if corrects_election_id.blank?

    original = corrects_election
    if original.blank? || original.company_id != company_id || original.employee_id != employee_id
      errors.add(:corrects_election, "must be an election of the same employee")
    end
  end

  def prevent_mutation
    errors.add(:base, "W-4 election history is append-only")
    throw :abort
  end

  def company_matches_employee
    return if company.blank? || employee.blank? || company_id == employee.company_id

    errors.add(:company, "must match the employee company")
  end

  def creator_belongs_to_company_organization
    return if created_by.blank? || company.blank?
    return if created_by.organization_id == company.organization_id
    return if created_by.super_admin? && created_by.can_access_company?(company.id)

    errors.add(:created_by, "must belong to the same organization")
  end
end
