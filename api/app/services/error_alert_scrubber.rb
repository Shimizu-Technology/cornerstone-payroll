# frozen_string_literal: true

require Rails.root.join("lib/sensitive_text_patterns")

# Scrubs personal data, financial identifiers, and secrets from error messages
# before they are included in operational alert emails or run summaries.
# Shared shapes (emails, secrets, SSN, EIN, grouped account and phone numbers,
# Tax Client Portal tokens and digests, document file names, and Postgres
# values) come from SensitiveTextPatterns, used by the Sentry initializer too.
# The patterns here are email-only extras and stay linear on long inputs:
# every unbounded run starts only where the previous character can't extend it.
module ErrorAlertScrubber
  DEFAULT_MAX_LENGTH = 300

  URI_CREDENTIALS_PATTERN = %r{(?<![a-z0-9+.\-])([a-z][a-z0-9+.\-]*://)[^\s/@]+@}i
  URI_QUERY_PATTERN = %r{(\bhttps?://[^\s?#"'<>]+)\?[^\s"'<>#]*}i
  URI_FRAGMENT_PATTERN = %r{(\bhttps?://[^\s#"'<>]+)#[^\s"'<>]*}i
  HEX_TOKEN_PATTERN = /\b[0-9a-f]{20,}\b/i
  # 24+ characters counting Base64 `=` padding (`tokenvalue+12345abcdefg==`).
  HIGH_ENTROPY_TOKEN_PATTERN = %r{(?<![A-Za-z0-9_\-/+=])(?=[A-Za-z0-9_\-/+=]{24})(?=[A-Za-z0-9_\-/+]*[A-Za-z])(?=[A-Za-z0-9_\-/+]*\d)[A-Za-z0-9_\-/+]+={0,2}(?![A-Za-z0-9_\-/+=])}
  GROUPED_DIGITS_PATTERN = /\b\d{3,4}(?:[-\s]\d{3,4}){2,}\b/
  LONG_DIGITS_PATTERN = /\d{6,}/
  SCRUBBER_ERROR_MESSAGE = "[Message omitted: scrubber error]"

  module_function

  # Pass db_error: true for a database error: only its first line is kept
  # (later lines carry DETAIL values and SQL) and quoted input values are redacted.
  def scrub(message, max_length: DEFAULT_MAX_LENGTH, db_error: false)
    patterns = SensitiveTextPatterns
    text = patterns.utf8(message)
    text = patterns.redact_db_values(patterns.first_line(text), "[REDACTED_VALUE]") if db_error
    # Before newlines collapse, so a multi-line DETAIL value is found whole.
    text = patterns.redact_db_details(text, "[REDACTED_VALUE]")
    text = text.gsub(/[\x00-\x1f\x7f]+/, " ")

    text = text.gsub(URI_CREDENTIALS_PATTERN, '\1[REDACTED_AUTH]@')
    text = text.gsub(URI_QUERY_PATTERN, '\1?[REDACTED_QUERY]')
    text = text.gsub(URI_FRAGMENT_PATTERN, '\1#[REDACTED_FRAGMENT]')
    text = text.gsub(patterns::BCRYPT_HASH_PATTERN, "[REDACTED_SECRET]")
    text = text.gsub(patterns::EMAIL_PATTERN, "[REDACTED_EMAIL]")
    text = text.gsub(patterns::AUTH_SCHEME_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::KEY_VALUE_SECRET_PATTERN, "[REDACTED_SECRET]")
    text = text.gsub(patterns::JWT_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::TOKEN_PREFIX_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::HEX_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    text = patterns.apply_pattern(text, "BASE64URL_TOKEN_PATTERN", "[REDACTED_TOKEN]")
    text = patterns.apply_pattern(text, "DOCUMENT_FILENAME_PATTERN", "[REDACTED_FILE]")
    text = text.gsub(HEX_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(HIGH_ENTROPY_TOKEN_PATTERN) { |match| patterns.identifier_like?(match) ? match : "[REDACTED_TOKEN]" }
    text = text.gsub(patterns::URL_ENCODED_SSN_PATTERN, "[REDACTED_SSN]")
    # The shared SSN/EIN patterns also match bare nine-digit runs (often
    # routing numbers), which keep the generic number label.
    text = text.gsub(patterns::SSN_PATTERN) { |match| match.match?(/\A\d+\z/) ? "[REDACTED_NUMBER]" : "[REDACTED_SSN]" }
    text = text.gsub(patterns::EIN_PATTERN) { |match| match.match?(/\A\d+\z/) ? "[REDACTED_NUMBER]" : "[REDACTED_EIN]" }
    text = text.gsub(patterns::PHONE_PATTERN, "[REDACTED_PHONE]")
    text = patterns.apply_pattern(text, "GROUPED_ACCOUNT_PATTERN", "[REDACTED_NUMBER]")
    text = text.gsub(GROUPED_DIGITS_PATTERN) { |match| patterns.year_run?(match) ? match : "[REDACTED_NUMBER]" }
    text = text.gsub(LONG_DIGITS_PATTERN, "[REDACTED_NUMBER]")

    text = text.gsub(/\s+/, " ").strip
    truncate(text, max_length)
  end

  def truncate(text, max_length)
    limit = Integer(max_length.to_s, 10)
    return "" if limit <= 0
    return text if text.length <= limit
    return text[0, limit] if limit <= 3

    "#{text[0, limit - 3]}..."
  end
end
