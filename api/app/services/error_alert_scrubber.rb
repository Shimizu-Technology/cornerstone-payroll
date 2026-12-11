# frozen_string_literal: true

require Rails.root.join("lib/sensitive_text_patterns")

# Scrubs personal data, financial identifiers, and secrets from error messages
# before they are included in operational alert emails or run summaries.
# SSN, EIN, grouped account number, Tax Client Portal token/digest, document
# file name, and Postgres value patterns come from SensitiveTextPatterns,
# shared with the Sentry initializer.
module ErrorAlertScrubber
  DEFAULT_MAX_LENGTH = 300

  URI_CREDENTIALS_PATTERN = %r{\b([a-z][a-z0-9+.\-]*://)[^\s/@]+@}i
  URI_QUERY_PATTERN = %r{(\bhttps?://[^\s?#"'<>]+)\?[^\s"'<>#]*}i
  EMAIL_PATTERN = /[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}/i
  KEY_VALUE_SECRET_PATTERN = /["']?\b(?:api[_-]?key|access[_-]?key|secret(?:[_-]?key)?|password|passwd|pwd|token|auth(?:orization)?|cookie|session[_-]?id|ssn|ein|tin|routing(?:[_-]?number)?|account(?:[_-]?number)?)["']?\s*[:=]\s*(?!\[REDACTED_)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s"',;}\]]+)/i
  AUTH_SCHEME_PATTERN = /\b(?:Bearer|Basic|Token)\s+[A-Za-z0-9_\-.~+\/=]{8,}/i
  JWT_PATTERN = /\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b/
  TOKEN_PREFIX_PATTERN = /\b(?:(?:sk|pk|re|whsec|ghp|gho|ghu|ghs|ghr|xox[baprs]|sess|inv|user)_[A-Za-z0-9_\-]{6,}|(?:AKIA|ASIA)[A-Z0-9]{12,})\b/
  HEX_TOKEN_PATTERN = /\b[0-9a-f]{20,}\b/i
  HIGH_ENTROPY_TOKEN_PATTERN = %r{\b(?=[A-Za-z0-9_\-/+]*[A-Za-z])(?=[A-Za-z0-9_\-/+]*\d)[A-Za-z0-9_\-/+]{24,}={0,2}\b}
  PHONE_PATTERN = /(?:\+?1[-.\s]?)?(?:\(\d{3}\)|\b\d{3})[-.\s]\d{3}[-.\s]\d{4}\b/
  GROUPED_DIGITS_PATTERN = /\b\d{3,4}(?:[-\s]\d{3,4}){2,}\b/
  LONG_DIGITS_PATTERN = /\d{6,}/

  module_function

  # Pass db_error: true for a database error: only its first line is kept
  # (later lines carry DETAIL values and SQL) and quoted input values are redacted.
  def scrub(message, max_length: DEFAULT_MAX_LENGTH, db_error: false)
    patterns = SensitiveTextPatterns
    text = message.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?")
    text = patterns.redact_db_values(patterns.first_line(text), "[REDACTED_VALUE]") if db_error
    text = patterns.redact_db_details(text, "[REDACTED_VALUE]")
    text = text.gsub(/[\x00-\x1f\x7f]+/, " ")

    text = text.gsub(URI_CREDENTIALS_PATTERN, '\1[REDACTED_AUTH]@')
    text = text.gsub(URI_QUERY_PATTERN, '\1?[REDACTED_QUERY]')
    text = text.gsub(EMAIL_PATTERN, "[REDACTED_EMAIL]")
    # Auth schemes first, so "Authorization: Bearer <token>" loses the token
    # rather than just the "Authorization: Bearer" prefix.
    text = text.gsub(AUTH_SCHEME_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(KEY_VALUE_SECRET_PATTERN, "[REDACTED_SECRET]")
    text = text.gsub(JWT_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(TOKEN_PREFIX_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::HEX_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::BASE64URL_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(patterns::DOCUMENT_FILENAME_PATTERN) { "[REDACTED_FILE].#{Regexp.last_match(1)}" }
    text = text.gsub(HEX_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    text = text.gsub(HIGH_ENTROPY_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    # The shared SSN/EIN patterns also match bare nine-digit runs (often
    # routing numbers), which keep the generic number label.
    text = text.gsub(patterns::SSN_PATTERN) { |match| match.match?(/\A\d+\z/) ? "[REDACTED_NUMBER]" : "[REDACTED_SSN]" }
    text = text.gsub(patterns::EIN_PATTERN) { |match| match.match?(/\A\d+\z/) ? "[REDACTED_NUMBER]" : "[REDACTED_EIN]" }
    text = text.gsub(PHONE_PATTERN, "[REDACTED_PHONE]")
    text = text.gsub(patterns::GROUPED_ACCOUNT_PATTERN, "[REDACTED_NUMBER]")
    text = text.gsub(GROUPED_DIGITS_PATTERN, "[REDACTED_NUMBER]")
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
