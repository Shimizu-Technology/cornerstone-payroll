# frozen_string_literal: true

# Guards row-level concurrent edits to employee contact/profile fields using the
# employee's updated_at revision token. When the row revision is stale:
# - If baseline_values are provided, any submitted field present in
#   baseline_values conflicts only when its current DB value diverged from the
#   caller's baseline (so non-overlapping edits merge cleanly, including full
#   employee form saves that only baseline changed contact fields).
# - Any submitted contact field missing from baseline_values still conflicts.
# - If baseline_values are omitted or cover none of the submitted fields (and
#   no contact fields were submitted), any stale revision conflicts.
class EmployeeContactRevisionGuard
  class ConflictError < StandardError
    attr_reader :employee, :conflicting_fields, :current_values

    def initialize(employee:, conflicting_fields:, current_values:)
      @employee = employee
      @conflicting_fields = conflicting_fields
      @current_values = current_values
      super("Someone else updated this employee while you were editing.")
    end
  end

  def self.check!(employee:, row_revision:, submitted_attrs:, baseline_values: nil)
    return if row_revision.blank?

    current_revision = employee.contact_revision
    return if current_revision.present? && row_revision.to_s == current_revision

    submitted_keys = submitted_attrs.keys.map(&:to_sym)
    baseline = normalize_baseline(baseline_values)
    submitted_contact_keys = submitted_keys & EmployeeContactValidator::CONTACT_FIELDS
    baselined_submitted_keys = submitted_keys & baseline.keys

    conflicting_fields = if baseline.present? && (baselined_submitted_keys.any? || submitted_contact_keys.any?)
      unbaselined_contact_keys = submitted_contact_keys - baseline.keys
      diverged_keys = baselined_submitted_keys.select { |key| field_diverged?(employee, key, baseline[key]) }
      unbaselined_contact_keys | diverged_keys
    else
      submitted_keys.presence || [ :updated_at ]
    end

    return if conflicting_fields.empty?

    raise ConflictError.new(
      employee: employee,
      conflicting_fields: conflicting_fields.map(&:to_s),
      current_values: current_values_for(employee, conflicting_fields)
    )
  end

  # Fields no employee response returns, so a conflict payload never does either.
  PROTECTED_FIELDS = %w[
    ssn ssn_encrypted contractor_ein bank_account_number_encrypted bank_routing_number_encrypted intake_exception
  ].freeze

  def self.current_contact_values(employee)
    EmployeeContactValidator::CONTACT_FIELDS.each_with_object({}) do |field, acc|
      acc[field.to_s] = employee.public_send(field)
    end
  end

  # Contact values plus each conflicting column, so a caller can show what
  # changed (a job title, for example) without loading the record again.
  def self.current_values_for(employee, conflicting_fields)
    conflicting_fields.each_with_object(current_contact_values(employee)) do |field, acc|
      name = field.to_s
      next if PROTECTED_FIELDS.include?(name) || !employee.has_attribute?(name)

      acc[name] = employee.public_send(name)
    end
  end

  def self.normalize_baseline(raw)
    return {} unless raw.respond_to?(:to_h)

    raw.to_h.symbolize_keys
  end

  def self.field_diverged?(employee, key, expected_value)
    return true unless employee.respond_to?(key)

    current = employee.public_send(key)
    case key
    when :email
      EmployeeContactValidator.normalize_email(current) != EmployeeContactValidator.normalize_email(expected_value)
    when :phone
      norm_current, = EmployeeContactValidator.normalize_phone(current)
      norm_expected, expected_error = EmployeeContactValidator.normalize_phone(expected_value)
      comparable_expected = expected_error.present? ? expected_value.to_s.strip.presence : norm_expected
      (norm_current || current.to_s.strip.presence) != comparable_expected
    else
      current.to_s.strip.presence != expected_value.to_s.strip.presence
    end
  end
  private_class_method :normalize_baseline, :field_diverged?, :current_values_for
end
