# frozen_string_literal: true

module W9Digital
  KEY = "hr.w9_digital"
  FORM_REVISION = "2024-03"
  INVITE_LIFETIME = 14.days
  OTP_LIFETIME = 10.minutes
  OTP_MAX_ATTEMPTS = 5
  APPLIED_FOR_FOLLOW_UP_DAYS = 60

  TAX_CLASSIFICATIONS = %w[
    individual_sole_proprietor
    c_corporation
    s_corporation
    partnership
    trust_estate
    llc
    other
  ].freeze

  ENTITY_TAX_CLASSIFICATIONS = (TAX_CLASSIFICATIONS - %w[individual_sole_proprietor]).freeze
  LLC_TAX_CODES = %w[C S P].freeze
  EXEMPT_PAYEE_CODES = (1..13).map(&:to_s).freeze
  FATCA_EXEMPTION_CODES = ("A".."M").to_a.freeze
  TIN_TYPES = %w[ssn ein itin applied_for].freeze

  INVALID_REASONS = {
    "tin_mismatch" => "TIN does not match the name or entity classification",
    "incomplete_or_illegible" => "Form W-9 is incomplete or illegible",
    "foreign_payee_w8_required" => "Payee is not a U.S. person and must furnish Form W-8 or Form 8233",
    "identity_doubt" => "Signer identity or authorization could not be verified",
    "payee_says_false" => "Contractor stated the form is inaccurate or unauthorized",
    "other" => "Other"
  }.freeze

  def self.line3b_applicable?(classification, llc_tax_code = nil)
    return true if %w[partnership trust_estate].include?(classification.to_s)

    classification.to_s == "llc" && llc_tax_code.to_s.upcase == "P"
  end

  def self.allowed_tin_types(classification)
    if classification.to_s == "individual_sole_proprietor"
      %w[ssn itin ein applied_for]
    else
      %w[ein applied_for]
    end
  end
end
