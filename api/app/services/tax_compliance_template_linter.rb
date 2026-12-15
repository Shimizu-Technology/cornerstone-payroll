# frozen_string_literal: true

# Publish-time Rev. Proc. 2013-14 §5.04 compliance linter for
# TaxComplianceTemplate (p4.01).
#
# Refuses publishing:
# - Use consents missing mandatory §5.04(1)(c) opening, non-conditioning /
#   duration sentences, or verbatim §5.04(1)(d) TIGTA statement, or containing
#   the Disclosure-only third-party clause.
# - Disclosure consents missing mandatory §5.04(1)(a) (or §5.04(1)(b)) opening,
#   non-protection, and non-conditioning/duration sentences, missing verbatim
#   §5.04(1)(d) TIGTA statement, missing {{recipient_name}}, or containing the
#   Use-only clause.
# - Public intake notices that accidentally bundle §5.04(1)(a)/(b)/(c) §7216
#   consent boilerplate (prohibited by Rev. Proc. 2013-14 §5.01).
# - Auxiliary contractor notices missing the required IRC §§ 7216 and 6713
#   references under 26 CFR §301.7216-2(d)(2).
module TaxComplianceTemplateLinter
  FIRM_WE = '(?:we|\{\{firm_name\}\})'
  FIRM_OUR = '(?:our|\{\{firm_name\}\}(?:[\'\u2019]s)?)'

  USE_OPENING = Regexp.new(
    "Federal law requires this consent form be provided to you\\. " \
    "Unless authorized by law, #{FIRM_WE} cannot use your tax return information " \
    "for purposes other than the preparation and filing of your tax return without your consent\\."
  )

  USE_NON_CONDITIONING = Regexp.new(
    "You are not required to complete this form to engage #{FIRM_OUR} tax return preparation services\\. " \
    "If #{FIRM_WE} obtain your signature on this form by conditioning #{FIRM_OUR} tax return preparation services " \
    "on your consent, your consent will not be valid\\. " \
    "Your consent is valid for the amount of time that you specify\\. " \
    "If you do not specify the duration of your consent, your consent is valid for one year from the date of signature\\."
  )

  DISCLOSURE_A_OPENING = Regexp.new(
    "Federal law requires this consent form be provided to you\\. " \
    "Unless authorized by law, #{FIRM_WE} cannot disclose your tax return information to third parties " \
    "for purposes other than the preparation and filing of your tax return without your consent\\. " \
    "If you consent to the disclosure of your tax return information, Federal law may not protect " \
    "your tax return information from further use or distribution\\."
  )

  DISCLOSURE_A_NON_CONDITIONING = Regexp.new(
    "You are not required to complete this form to engage #{FIRM_OUR} tax return preparation services\\. " \
    "If #{FIRM_WE} obtain your signature on this form by conditioning #{FIRM_OUR} tax return preparation services " \
    "on your consent, your consent will not be valid\\. " \
    "If you agree to the disclosure of your tax return information, your consent is valid for the amount of time " \
    "that you specify\\. If you do not specify the duration of your consent, your consent is valid for one year " \
    "from the date of signature\\."
  )

  DISCLOSURE_B_OPENING = Regexp.new(
    "Federal law requires this consent form be provided to you\\. " \
    "Unless authorized by law, #{FIRM_WE} cannot disclose your tax return information to third parties " \
    "for purposes other than those related to the preparation and filing of your tax return without your consent\\. " \
    "If you consent to the disclosure of your tax return information, Federal law may not protect " \
    "your tax return information from further use or distribution\\."
  )

  DISCLOSURE_B_CONDITIONING = Regexp.new(
    "You are not required to complete this form\\. " \
    "Because #{FIRM_OUR} ability to disclose your tax return information to another tax return preparer affects " \
    "the tax return preparation service\\(s\\) that #{FIRM_WE} provide to you and its \\(their\\) cost, " \
    "#{FIRM_WE} may decline to provide you with tax return preparation services or change the terms " \
    "\\(including the cost\\) of the tax return preparation services that #{FIRM_WE} provide to you if you do not " \
    "sign this form\\. If you agree to the disclosure of your tax return information, your consent is valid for " \
    "the amount of time that you specify\\. If you do not specify the duration of your consent, your consent is " \
    "valid for one year from the date of signature\\."
  )

  TIGTA_STATEMENT = Regexp.new(
    "If you believe your tax return information has been disclosed or used improperly in a manner " \
    "unauthorized by law or without your permission, you may contact the Treasury Inspector General " \
    "for Tax Administration \\(TIGTA\\) by telephone at 1-800-366-4484, or by email at " \
    "complaints@tigta\\.treas\\.gov\\."
  )

  DISCLOSURE_ONLY_PHRASE = /disclose your tax return information to third parties/i
  USE_ONLY_PHRASE = /cannot use your tax return information for purposes other than the preparation and filing of your tax return without your consent/i
  CONSENT_BOILERPLATE_PHRASE = /Federal law requires this consent form be provided to you/i
  RECIPIENT_PLACEHOLDER = /\{\{recipient_name\}\}/

  module_function

  # Returns an array of plain-language compliance error messages (empty when valid).
  def validate(template)
    text = normalize(template.body_text)
    return [ "must not be blank" ] if text.empty?

    case template.consent_kind
    when "use"
      validate_use_consent(text)
    when "disclosure"
      validate_disclosure_consent(text)
    else
      validate_notice(template.template_key.to_s, text)
    end
  end

  def normalize(body_text)
    body_text.to_s.gsub(/[[:space:]]+/, " ").strip
  end

  def validate_use_consent(text)
    errors = []
    opening_match = USE_OPENING.match(text)
    non_cond_match = USE_NON_CONDITIONING.match(text)
    tigta_match = TIGTA_STATEMENT.match(text)

    unless opening_match
      errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(c) Use consent opening statement"
    end
    unless non_cond_match
      errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(c) non-conditioning and duration statement"
    end
    unless tigta_match
      errors << "must include the verbatim Rev. Proc. 2013-14 §5.04(1)(d) TIGTA notice (1-800-366-4484 and complaints@tigta.treas.gov)"
    end
    if opening_match && non_cond_match && non_cond_match.begin(0) < opening_match.begin(0)
      errors << "must place the §5.04(1)(c) opening statement before the non-conditioning and duration statement"
    end
    if non_cond_match && tigta_match && tigta_match.begin(0) < non_cond_match.begin(0)
      errors << "must place the §5.04(1)(d) TIGTA statement after the §5.04(1)(c) Use consent statements"
    end
    if DISCLOSURE_ONLY_PHRASE.match?(text)
      errors << "must not include Disclosure-specific third-party language in a Use consent template"
    end

    errors
  end

  def validate_disclosure_consent(text)
    errors = []
    match_a_open = DISCLOSURE_A_OPENING.match(text)
    match_a_cond = DISCLOSURE_A_NON_CONDITIONING.match(text)
    match_b_open = DISCLOSURE_B_OPENING.match(text)
    match_b_cond = DISCLOSURE_B_CONDITIONING.match(text)

    if match_a_open || match_a_cond || (!match_b_open && !match_b_cond)
      unless match_a_open
        errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(a) Disclosure opening and non-protection statement"
      end
      unless match_a_cond
        errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(a) non-conditioning and duration statement"
      end
      opening_match = match_a_open
      cond_match = match_a_cond
    else
      unless match_b_open
        errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(b) Disclosure opening and non-protection statement"
      end
      unless match_b_cond
        errors << "must include the mandatory Rev. Proc. 2013-14 §5.04(1)(b) conditioning and duration statement"
      end
      opening_match = match_b_open
      cond_match = match_b_cond
    end

    tigta_match = TIGTA_STATEMENT.match(text)
    unless tigta_match
      errors << "must include the verbatim Rev. Proc. 2013-14 §5.04(1)(d) TIGTA notice (1-800-366-4484 and complaints@tigta.treas.gov)"
    end
    if opening_match && cond_match && cond_match.begin(0) < opening_match.begin(0)
      errors << "must place the §5.04(1) Disclosure opening statement before the duration statement"
    end
    if cond_match && tigta_match && tigta_match.begin(0) < cond_match.begin(0)
      errors << "must place the §5.04(1)(d) TIGTA statement after the §5.04(1) Disclosure statements"
    end
    unless RECIPIENT_PLACEHOLDER.match?(text)
      errors << "must include the {{recipient_name}} placeholder for Disclosure consents"
    end
    if USE_ONLY_PHRASE.match?(text)
      errors << "must not include Use-only consent language in a Disclosure consent template"
    end

    errors
  end

  IRC_7216_REFERENCE = /\b(?:irc|internal\s+revenue\s+code|26\s+u\.?s\.?c\.?|section|sec\.?)\s*§?\s*7216\b|§\s*7216\b/i
  IRC_6713_REFERENCE = /\b(?:irc|internal\s+revenue\s+code|26\s+u\.?s\.?c\.?|section|sec\.?)\s*§?\s*6713\b|§\s*6713\b/i

  def validate_notice(template_key, text)
    errors = []
    case template_key
    when "public_intake_notice"
      if CONSENT_BOILERPLATE_PHRASE.match?(text) || USE_ONLY_PHRASE.match?(text) || DISCLOSURE_ONLY_PHRASE.match?(text)
        errors << "must not bundle IRS §7216 consent form language into the public intake notice (Rev. Proc. 2013-14 §5.01)"
      end
    when "auxiliary_contractor_notice"
      unless IRC_7216_REFERENCE.match?(text) && IRC_6713_REFERENCE.match?(text)
        errors << "must reference both IRC §7216 and IRC §6713 as required by 26 CFR §301.7216-2(d)(2)"
      end
    end
    errors
  end
end
