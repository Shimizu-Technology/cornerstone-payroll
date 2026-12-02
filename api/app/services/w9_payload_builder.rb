# frozen_string_literal: true

# Validates Form W-9 (Rev. March 2024) entries, blocks non-U.S. persons with a
# Form W-8 / Form 8233 redirect, and builds the canonical masked JSON payload
# plus its SHA-256 digest. Raw TIN digits never enter the payload hash.
class W9PayloadBuilder
  class Invalid < StandardError
    attr_reader :field

    def initialize(message, field: :base)
      super(message)
      @field = field
    end
  end

  class ForeignPayeeError < StandardError
    def guidance
      {
        code: "foreign_payee_w8_required",
        message: "Form W-9 is only for U.S. citizens and other U.S. persons.",
        recommended_forms: [
          { form: "Form W-8BEN", purpose: "Foreign individuals certifying foreign status and treaty benefits" },
          { form: "Form W-8BEN-E", purpose: "Foreign entities certifying foreign status and chapter 3/4 status" },
          { form: "Form 8233", purpose: "Nonresident alien individuals claiming a tax treaty exemption for independent personal services" }
        ],
        next_step: "Provide a signed paper Form W-8 or Form 8233 directly to the requester outside this digital W-9 flow."
      }
    end
  end

  Result = Data.define(:payload, :payload_sha256, :formatted_tin, :tin_type)

  def initialize(params, demo: false)
    @demo = demo
    @params = params.is_a?(ActionController::Parameters) ? params.to_unsafe_h : params.to_h
    @params = @params.stringify_keys
  end

  def call!
    us_person = cast_boolean(@params["us_person_certified"])
    raise ForeignPayeeError, "Form W-9 applies only to U.S. persons. Furnish Form W-8 or Form 8233 instead." if us_person == false
    raise Invalid.new("Confirm whether you are a U.S. citizen or other U.S. person (Part II item 3).", field: :us_person_certified) if us_person.nil?

    line1_name = clean_text(@params["line1_name"], max: 120, field: :line1_name)
    raise Invalid.new("Enter Line 1 name of entity or individual.", field: :line1_name) if line1_name.blank?

    line2_business_name = clean_text(@params["line2_business_name"], max: 120, field: :line2_business_name)

    classification = @params["line3a_tax_classification"].to_s.strip
    unless W9Digital::TAX_CLASSIFICATIONS.include?(classification)
      raise Invalid.new("Select a valid federal tax classification on Line 3a.", field: :line3a_tax_classification)
    end

    llc_code = @params["line3a_llc_tax_code"].to_s.strip.upcase.presence
    other_desc = clean_text(@params["line3a_other_description"], max: 100, field: :line3a_other_description)
    if classification == "llc"
      unless W9Digital::LLC_TAX_CODES.include?(llc_code)
        raise Invalid.new("Enter LLC tax classification code C, S, or P.", field: :line3a_llc_tax_code)
      end
      other_desc = nil
    elsif classification == "other"
      raise Invalid.new("Describe the 'Other' federal tax classification on Line 3a.", field: :line3a_other_description) if other_desc.blank?
      llc_code = nil
    else
      llc_code = nil
      other_desc = nil
    end

    line3b = cast_boolean(@params["line3b_foreign_partners"]) == true
    if line3b && !W9Digital.line3b_applicable?(classification, llc_code)
      raise Invalid.new("Line 3b applies only to partnerships, trusts/estates, or LLCs taxed as partnerships (P).", field: :line3b_foreign_partners)
    end

    exempt_payee_code = @params["line4_exempt_payee_code"].to_s.strip.presence
    if exempt_payee_code && !W9Digital::EXEMPT_PAYEE_CODES.include?(exempt_payee_code)
      raise Invalid.new("Enter a valid IRS exempt payee code (1-13) or leave blank.", field: :line4_exempt_payee_code)
    end
    fatca_code = @params["line4_fatca_exemption_code"].to_s.strip.upcase.presence
    if fatca_code && !W9Digital::FATCA_EXEMPTION_CODES.include?(fatca_code)
      raise Invalid.new("Enter a valid FATCA exemption code (A-M) or leave blank.", field: :line4_fatca_exemption_code)
    end

    line5_address = clean_text(@params["line5_address"], max: 150, field: :line5_address)
    raise Invalid.new("Enter Line 5 street address.", field: :line5_address) if line5_address.blank?
    line6_city = clean_text(@params["line6_city"], max: 80, field: :line6_city)
    raise Invalid.new("Enter Line 6 city.", field: :line6_city) if line6_city.blank?
    line6_state = @params["line6_state"].to_s.strip.upcase
    unless line6_state.match?(/\A[A-Z]{2}\z/)
      raise Invalid.new("Enter a 2-letter state or territory code (for example GU).", field: :line6_state)
    end
    line6_zip = @params["line6_zip"].to_s.strip
    unless line6_zip.match?(/\A\d{5}(?:-\d{4})?\z/)
      raise Invalid.new("Enter a valid 5-digit or ZIP+4 postal code.", field: :line6_zip)
    end
    line7_accounts = clean_text(@params["line7_account_numbers"], max: 120, field: :line7_account_numbers)

    tin_type = @params["tin_type"].to_s.strip.downcase
    unless W9Digital::TIN_TYPES.include?(tin_type)
      raise Invalid.new("Choose SSN, EIN, ITIN, or Applied For in Part I.", field: :tin_type)
    end
    unless W9Digital.allowed_tin_types(classification).include?(tin_type)
      raise Invalid.new("Entities on Line 3a must provide an EIN or select Applied For.", field: :tin_type)
    end

    formatted_tin, tin_last4, tin_fp, tin_fp_version = build_tin_fields!(tin_type)
    item2_struck = cast_boolean(@params["backup_withholding_item2_struck"]) == true

    payload = QuickbooksHistory::CanonicalJson.normalize(
      "form_revision" => W9Digital::FORM_REVISION,
      "line1_name" => line1_name,
      "line2_business_name" => line2_business_name,
      "line3a_tax_classification" => classification,
      "line3a_llc_tax_code" => llc_code,
      "line3a_other_description" => other_desc,
      "line3b_foreign_partners" => line3b,
      "line4_exempt_payee_code" => exempt_payee_code,
      "line4_fatca_exemption_code" => fatca_code,
      "line5_address" => line5_address,
      "line6_city" => line6_city,
      "line6_state" => line6_state,
      "line6_zip" => line6_zip,
      "line7_account_numbers" => line7_accounts,
      "tin_type" => tin_type,
      "tin_last4" => tin_last4,
      "tin_fingerprint" => tin_fp,
      "tin_fingerprint_key_version" => tin_fp_version,
      "backup_withholding_item2_struck" => item2_struck,
      "us_person_certified" => true
    )

    sha256 = Digest::SHA256.hexdigest(JSON.generate(payload))
    Result.new(payload: payload, payload_sha256: sha256, formatted_tin: formatted_tin, tin_type: tin_type)
  end

  private

  def build_tin_fields!(tin_type)
    raw_tin = @params["tin"].to_s.strip
    if tin_type == "applied_for"
      if raw_tin.present?
        raise Invalid.new("Leave the TIN field blank when selecting Applied For.", field: :tin)
      end
      return [ nil, nil, nil, nil ]
    end

    unless W9TinFingerprint.valid_for_type?(tin_type, raw_tin, demo: @demo)
      label = { "ssn" => "Social Security Number (XXX-XX-XXXX)", "ein" => "Employer Identification Number (XX-XXXXXXX)", "itin" => "Individual Taxpayer Identification Number (9XX-XX-XXXX)" }.fetch(tin_type)
      raise Invalid.new("Enter a valid #{label}.", field: :tin)
    end

    digits = W9TinFingerprint.digits(raw_tin)
    formatted = W9TinFingerprint.format_tin(tin_type, digits)
    fingerprint = W9TinFingerprint.compute(digits, version: W9TinFingerprint::CURRENT_VERSION)
    [ formatted, digits.last(4), fingerprint, W9TinFingerprint::CURRENT_VERSION ]
  end

  def clean_text(value, max:, field:)
    reject_identifiers!(value.to_s, field: field)
    text = value.to_s.strip.gsub(/\s+/, " ")
    return nil if text.blank?
    raise Invalid.new("Value must be #{max} characters or fewer.") if text.length > max

    text
  end

  def cast_boolean(value)
    case value
    when true, "true", "1", 1 then true
    when false, "false", "0", 0 then false
    end
  end

  def reject_identifiers!(text, field:)
    if W9Digital.full_tin?(text)
      message = if field == :line7_account_numbers
        "Account numbers can't look like a taxpayer ID. Leave Line 7 blank or shorten the number."
      else
        "Enter the taxpayer ID only in Part I."
      end
      raise Invalid.new(message, field: field)
    end

    HrTaskEvidence.reject_identifiers!(text)
  rescue HrTaskWriter::Invalid => error
    raise Invalid.new(error.message, field: field)
  end
end
