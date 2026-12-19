# frozen_string_literal: true

# The official form's input fields and the canonical values shown at Review.
# Worksheet calculations stay in the browser. Only the resulting form entries
# can be included in the draft or signature.
class W4EmployeeEntries
  class Error < StandardError
    attr_reader :code, :status

    def initialize(code, message, status: :unprocessable_content)
      @code = code
      @status = status
      super(message)
    end
  end

  STEPS = {
    "identity" => EmployeeW4Signature::SIGNER_FIELDS + %w[nonresident_alien exempt_intent],
    "filing" => %w[filing_status],
    "jobs" => %w[w4_step2_multiple_jobs nra_notation additional_withholding],
    "credits" => %w[step3_children_credit step3_other_dependents_credit w4_dependent_credit step3_total_manual],
    "adjustments" => %w[w4_step4a_other_income w4_step4b_deductions additional_withholding],
    "exempt" => %w[withholding_exempt],
    "review" => []
  }.freeze
  ADJUSTABLE = STEPS.values_at("filing", "jobs", "credits", "adjustments").flatten.uniq.freeze
  PUBLIC_FIELDS = (STEPS.values.flatten.uniq - %w[exempt_intent step3_total_manual]).freeze
  FILING_STATUSES = %w[single married head_of_household].freeze
  AMOUNT = /\A[0-9]{1,8}(?:\.[0-9]{1,2})?\z/
  EIN_PATTERN = /(?<!\d)\d{2}[\s-]+\d{7}(?!\d)/
  NAME_MESSAGE = "Type your name as it appears on record, or ask your manager to correct the record."
  SSN_MESSAGE = "That SSN doesn't match what your employer has on file. Ask your manager to check it, or give them a paper W-4."

  def initialize(employee)
    @employee = employee
  end

  def update(step, given, previous:)
    fields = STEPS.fetch(step)
    unless given.is_a?(Hash) && (given.keys - fields).empty?
      invalid!("Enter only the fields on this step.")
    end

    changes = given.to_h { |field, value| [ field, normalize(field, value) ] }
    entries = previous.merge(changes)
    case step
    when "identity"
      validate_identity!(entries)
      if entries["nonresident_alien"]
        entries.merge!("withholding_exempt" => false, "exempt_intent" => false, "filing_status" => "single")
        entries.delete("nra_notation") unless previous["nonresident_alien"]
      else
        entries["nra_notation"] = false
        entries.delete("withholding_exempt") if changes.key?("exempt_intent") && changes["exempt_intent"] != previous["exempt_intent"]
      end
    when "filing"
      if entries["exempt_intent"]
        entries["filing_status"] = nil
      elsif entries["nonresident_alien"]
        invalid!("Select Single or Married filing separately.") if entries["filing_status"] != "single"
      elsif entries["filing_status"].nil?
        invalid!("Choose a filing status.")
      end
    when "jobs"
      if entries["nonresident_alien"] && !changes.key?("nra_notation")
        invalid!("Answer whether this Form W-4 should have the nonresident-alien notation.")
      end
      entries["nra_notation"] = false unless entries["nonresident_alien"]
    when "credits"
      validate_credit_total!(entries) unless entries["exempt_intent"]
    when "exempt"
      invalid!("Choose whether you claim exemption from withholding.") unless changes.key?("withholding_exempt")
      invalid!("Under Notice 1392, nonresident aliens cannot claim exemption from withholding on Form W-4.") if entries["nonresident_alien"] && entries["withholding_exempt"]
      entries["exempt_intent"] = entries["withholding_exempt"]
    when "review"
      validate_identity!(entries)
      invalid!("Choose a filing status.") unless entries["withholding_exempt"] || FILING_STATUSES.include?(entries["filing_status"])
      validate_credit_total!(entries) unless entries["withholding_exempt"]
    end
    entries = entries.merge(ADJUSTABLE.index_with(nil)) if entries["exempt_intent"]
    entries
  end

  # The signed form uses blanks for fields the employee left blank. Payroll
  # receives its own numeric defaults when the reviewer applies the election.
  def canonical(draft, entries = draft.entries)
    values = PUBLIC_FIELDS.index_with { |field| entries[field] }
    unless values["withholding_exempt"]
      values["w4_step2_multiple_jobs"] ||= false
      values["nra_notation"] = values["nonresident_alien"] == true && values["nra_notation"] == true
    end
    EmployeeW4Signature.canonical_payload(values.merge(
      "ssn_last4" => draft.ssn_last4,
      "ssn_fingerprint" => draft.ssn_fingerprint,
      "ssn_fingerprint_key_version" => draft.ssn_fingerprint_key_version,
      "exempt_tax_year" => entries["withholding_exempt"] ? draft.form_year : nil
    ))
  end

  def validate_typed_name!(typed)
    unless typed.is_a?(String) && typed.length <= 180 && name_variants.any? { |name| name.match?(normal_name(typed)) }
      raise Error.new("w4_name_mismatch", NAME_MESSAGE)
    end
    typed.squish
  end

  def safe_prefill(field, value)
    reject_identifiers!(field, value)
    value
  rescue HrTaskWriter::Invalid
    nil
  end

  private

  attr_reader :employee

  def normalize(field, value)
    if EmployeeW4Signature::MONEY_FIELDS.include?(field)
      return nil if value.nil? || value == ""
      invalid!("Enter a dollar amount with up to two decimal places.") unless value.is_a?(String) && AMOUNT.match?(value)

      return format("%.2f", BigDecimal(value))
    end
    if %w[exempt_intent step3_total_manual].include?(field) || EmployeeW4Signature::BOOLEAN_FIELDS.include?(field)
      return value if value == true || value == false

      invalid!("Choose an answer for each question.")
    end
    return nil if value.nil? || value == ""

    unless value.is_a?(String) && value.length <= 80 && !value.match?(/[[:cntrl:]]/)
      invalid!("Enter a shorter value using letters, numbers or punctuation.")
    end
    value = value.squish
    reject_identifiers!(field, value)
    if field == "filing_status" && !FILING_STATUSES.include?(value)
      invalid!("Choose a filing status.")
    end
    value.presence
  rescue HrTaskWriter::Invalid
    invalid!("Enter the Social Security number only in its own field.")
  end

  def reject_identifiers!(field, value)
    if field == "zip" && EmployeeW4Signature::ZIP_CODE.match?(value) &&
        W4SsnFingerprint.digits(value) != W4SsnFingerprint.digits(employee.ssn_encrypted)
      return
    end

    HrTaskEvidence.reject_identifiers!(value)
    raise HrTaskWriter::Invalid if EIN_PATTERN.match?(HrTaskEvidence.normalize_for_scan(value))
  end

  def validate_credit_total!(entries)
    if entries["w4_dependent_credit"].blank? &&
        entries.values_at("step3_children_credit", "step3_other_dependents_credit").any? { |amount| amount.to_s.to_d.positive? }
      invalid!("Enter your total for Step 3, including any other credits.")
    end
  end

  def validate_identity!(entries)
    unless %w[first_name last_name address_line1 city state zip].all? { |field| entries[field].present? } &&
        [ true, false ].include?(entries["nonresident_alien"])
      invalid!("Complete your name, mailing address and nonresident-alien answer.")
    end

    middle = entries["middle_initial"]
    good_middle = middle.nil? || (middle.length == 1 && normal_name(middle) == normal_name(employee.middle_name)[0])
    unless normal_name(entries["first_name"]) == normal_name(employee.first_name) &&
        /\A#{surname_pattern}\z/.match?(normal_name(entries["last_name"])) && good_middle
      raise Error.new("w4_name_mismatch", NAME_MESSAGE)
    end
    unless entries["state"].match?(/\A[A-Za-z]{2}\z/) && EmployeeW4Signature::ZIP_CODE.match?(entries["zip"])
      invalid!("Enter a two-letter state or territory and a 5-digit ZIP code or ZIP+4.")
    end
  end

  def normal_name(value)
    value.to_s.unicode_normalize(:nfd).downcase.delete(".’‘'ʻʼ\u02bc").gsub(/\p{M}/, "").squish
  end

  def surname_pattern
    normal_name(employee.last_name).split(/[- ]+/).map { |part| Regexp.escape(part) }.join("[- ]+")
  end

  def name_variants
    first = Regexp.escape(normal_name(employee.first_name))
    middle = normal_name(employee.middle_name)
    suffix = normal_name(employee.name_suffix)
    [ "", middle[0], middle ].compact.uniq.product([ "", suffix ].uniq).map do |mid, end_name|
      parts = [ first, Regexp.escape(mid), surname_pattern, Regexp.escape(end_name) ].compact_blank
      /\A#{parts.join(" ")}\z/
    end
  end

  def invalid!(message)
    raise Error.new("w4_invalid_entries", message)
  end
end
