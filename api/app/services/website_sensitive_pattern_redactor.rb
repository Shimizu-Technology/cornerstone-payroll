# frozen_string_literal: true

# Removes what looks like an SSN/ITIN, EIN, bank routing or account number, or
# payment card number from public Website form text before it is stored
# (#988). The public forms ask visitors never to send these; this catches the
# ones that arrive anyway. Phone-length numbers (up to 8 digits in one run, or
# a formatted phone number) are left alone so callback numbers survive.
module WebsiteSensitivePatternRedactor
  REDACTED = "[REDACTED]"

  # Hyphen, space, dot, en dash, or em dash between digit groups.
  SEPARATOR = "[- .\u2013\u2014]"
  # "account 12345678", "routing #: 021000021", "account number is 1234-5678".
  BANK_CONTEXT = /\b(?:account|acct|routing|aba|iban|bank)\b(?:\s*(?:number|num|no\.?|#))?(?:\s+is)?[\s:#.-]{0,4}(\d(?:[\d -]{2,32}\d))/i
  # 123-45-6789, 123 45 6789, 123.45.6789, or (123) 45-6789 (SSN and ITIN).
  TAXPAYER_ID = /(?<!\d)(?:\(\d{3}\)\s?|\d{3}#{SEPARATOR})\d{2}#{SEPARATOR}\d{4}(?!\d)/
  # 12-3456789 or 12 3456789 (EIN).
  EMPLOYER_ID = /(?<!\d)\d{2}[- \u2013\u2014]\d{7}(?!\d)/
  # A bare 9-17 digit run: a 9-digit SSN, a routing number, or an account number.
  LONG_DIGIT_RUN = /(?<!\d)\d{9,17}(?!\d)/
  # 13-19 digits with optional single spaces or dashes, checked with Luhn.
  CARD_CANDIDATE = /(?<![\d-])(?:\d[ -]?){12,18}\d(?![\d-])/

  module_function

  # Returns [redacted_text, redacted?]. Non-strings pass through unchanged.
  def redact(text)
    return [ text, false ] unless text.is_a?(String)

    redacted = text.gsub(BANK_CONTEXT) { |match| match.sub(Regexp.last_match(1), REDACTED) }
    redacted = redacted.gsub(CARD_CANDIDATE) { |match| luhn?(match.delete("^0-9")) ? REDACTED : match }
    redacted = redacted.gsub(TAXPAYER_ID, REDACTED).gsub(EMPLOYER_ID, REDACTED).gsub(LONG_DIGIT_RUN, REDACTED)
    [ redacted, redacted != text ]
  end

  # A phone field keeps a phone number (7, 10, or 11 digits, or an
  # international number with separators) and is replaced whole when it holds
  # an SSN/ITIN or EIN shape, a bare 9-digit or 12-19 digit run, or a card number.
  def redact_phone(text)
    return [ text, false ] unless text.is_a?(String)

    stripped = text.strip
    sensitive = [ TAXPAYER_ID, EMPLOYER_ID ].any? { |pattern| stripped.match?(/\A#{pattern.source}\z/) } ||
      stripped.match?(/\A(?:\d{9}|\d{12,19})\z/) ||
      (stripped.match?(/\A#{CARD_CANDIDATE.source}\z/) && luhn?(stripped.delete("^0-9")))
    sensitive ? [ REDACTED, true ] : [ text, false ]
  end

  def luhn?(digits)
    return false unless digits.length.between?(13, 19)

    sum = digits.reverse.each_char.each_with_index.sum do |char, index|
      value = char.to_i
      next value if index.even?

      value *= 2
      value > 9 ? value - 9 : value
    end
    (sum % 10).zero?
  end
end
