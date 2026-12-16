# frozen_string_literal: true

# One employee's W-2c correction inside a W2cCorrectionBatch. Previously
# Reported and Correct SSNs are Active Record encrypted and never appear in
# the JSONB box values, API payloads, PDFs, or logs (only masked).
class W2cCorrectionItem < ApplicationRecord
  FURNISHING_METHODS = %w[pending paper_handed paper_mailed portal].freeze
  FURNISHING_LABELS = {
    "pending" => "Not furnished yet",
    "paper_handed" => "Paper copy handed to employee",
    "paper_mailed" => "Paper copy mailed",
    "portal" => "Delivered through the employee portal"
  }.freeze
  HUMANIZED_ATTRIBUTES = {
    before_values: "Previously Reported values",
    after_values: "Correct Information values"
  }.freeze

  def self.human_attribute_name(attr, options = {})
    HUMANIZED_ATTRIBUTES[attr.to_sym] || super
  end

  self.filter_attributes += %i[before_ssn after_ssn]

  encrypts :before_ssn
  encrypts :after_ssn

  belongs_to :company
  belongs_to :w2c_correction_batch, inverse_of: :items
  belongs_to :employee
  belongs_to :furnished_by, class_name: "User", optional: true

  before_validation :apply_derived_values

  validates :furnishing_method, inclusion: { in: FURNISHING_METHODS }
  validates :employee_id, uniqueness: { scope: :w2c_correction_batch_id, message: "already has a correction in this batch" }
  validates :correction_reason, length: { maximum: 2000 }, allow_nil: true
  validate :tenant_consistency
  validate :ssn_format
  validate :values_canonical
  validate :not_a_noop
  validate :furnishing_consistency

  def serializable_hash(options = nil)
    super((options || {}).merge(except: Array(options&.dig(:except)) + %w[before_ssn after_ssn]))
  end

  def before_ssn_digits
    W2c::Ssn.digits(before_ssn)
  end

  # A blank Correct SSN means the Previously Reported SSN is unchanged.
  def effective_after_ssn_digits
    W2c::Ssn.digits(after_ssn) || before_ssn_digits
  end

  def ssn_changed?
    after_ssn.present? && W2c::Ssn.digits(after_ssn) != before_ssn_digits
  end

  def before_ssn_masked
    W2c::Ssn.mask(before_ssn)
  end

  def after_ssn_masked
    W2c::Ssn.mask(effective_after_ssn_digits)
  end

  def canonical_before
    W2c::Fields.normalize(before_values)
  end

  def canonical_after
    W2c::Fields.normalize(after_values)
  end

  def changed_fields
    W2c::Fields.changed_fields(canonical_before, canonical_after)
  end

  def furnished?
    furnishing_method != "pending"
  end

  private

  def apply_derived_values
    before = W2c::Fields.normalize(before_values)
    after = W2c::Fields.normalize(after_values)
    self.before_values = before
    self.after_values = after
    self.delta_values = W2c::Fields.delta(before, after)
    self.touches_federal_fica = W2c::Fields.touches_federal_fica?(before, after, ssn_changed: ssn_changed?)
    self.touches_guam_withholding = W2c::Fields.touches_guam_withholding?(before, after)
  rescue W2c::Fields::InvalidValue
    # values_canonical reports the message.
  end

  def tenant_consistency
    if w2c_correction_batch && w2c_correction_batch.company_id != company_id
      errors.add(:w2c_correction_batch, "must belong to the same company")
    end
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
  end

  def ssn_format
    if before_ssn.blank?
      errors.add(:before_ssn, "is required (enter the SSN that was previously reported)")
    elsif W2c::Ssn.digits(before_ssn).nil?
      errors.add(:before_ssn, "must be 9 digits")
    end
    errors.add(:after_ssn, "must be 9 digits") if after_ssn.present? && W2c::Ssn.digits(after_ssn).nil?
  end

  def values_canonical
    { before_values: before_values, after_values: after_values }.each do |attribute, raw|
      normalized = W2c::Fields.normalize(raw)
      missing = W2c::Fields.missing_required_names(normalized)
      errors.add(attribute, "need the employee's #{missing.map(&:humanize).map(&:downcase).to_sentence}") if missing.any?
    rescue W2c::Fields::InvalidValue => e
      errors.add(attribute, e.message)
    end
    if [ before_values, after_values, delta_values ].any? { |hash| W2c::Fields.box_values_contain_ssn?(hash) }
      errors.add(:base, "SSNs cannot be stored in W-2c box values")
    end
    if W2c::Fields.ssn_text?(correction_reason)
      errors.add(:correction_reason, "cannot contain an SSN. Refer to the employee by name instead.")
    end
  end

  def not_a_noop
    return if errors.any?
    return if ssn_changed?
    return if W2c::Fields.normalize(before_values) != W2c::Fields.normalize(after_values)

    errors.add(:base, "This correction changes nothing. Enter at least one Correct Information value that differs from Previously Reported.")
  rescue W2c::Fields::InvalidValue
    nil
  end

  def furnishing_consistency
    if furnished?
      errors.add(:furnished_at, "is required once a copy is furnished") if furnished_at.blank?
      errors.add(:furnished_by, "is required once a copy is furnished") if furnished_by_id.blank?
    elsif furnished_at.present? || furnished_by_id.present?
      errors.add(:furnishing_method, "must record how the copy was furnished")
    end
  end
end
