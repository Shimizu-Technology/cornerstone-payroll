# frozen_string_literal: true

require "set"

# Text patterns for personal data, financial identifiers, secrets, Tax Client
# Portal tokens, and Postgres-echoed input values. Shared by the Sentry
# initializer (config/initializers/sentry.rb) and the error alert email
# scrubber (ErrorAlertScrubber) so both outbound error paths redact the same
# shapes.
#
# Keep the text patterns and `redact_text` order identical to
# web/src/lib/sentry.ts. Both sides' tests read
# api/spec/fixtures/files/sentry_redaction_vectors.json.
#
# Every pattern must stay linear on long inputs: no nested or repeated
# lookarounds over unbounded runs. spec/lib/sensitive_text_patterns_spec.rb
# times 50 KB adversarial inputs.
module SensitiveTextPatterns
  # bcrypt digests ("$2a$12$" and 53 characters), such as AIRE kiosk PIN
  # digests. Runs first so the hex and base64 patterns can't split one, and
  # takes the rest of the token too (up to a space, quote or closing
  # bracket), so nothing glued to the digest survives.
  # %r!! so the closing brace in the class needs no escape (sentry.ts parity).
  BCRYPT_HASH_PATTERN = %r!\$2[aby]\$\d{2}\$[./A-Za-z0-9]{53}[^\s"'`,;)\]}>]*!
  EMAIL_PATTERN = /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/
  # Secrets in "Authorization: Bearer x", "password=x", JSON `"token":"x"`
  # (also when cut off before its closing quote), JWTs, and vendor-prefixed
  # keys. Auth schemes run first so the token goes, not just the
  # "Authorization: Bearer" prefix.
  AUTH_SCHEME_PATTERN = %r{\b(?:Bearer|Basic|Token)\s+[A-Za-z0-9_\-.~+/=]{8,}}i
  KEY_VALUE_SECRET_PATTERN = /["']?\b(?:api[_-]?key|access[_-]?key|secret(?:[_-]?key)?|password|passwd|pwd|token|auth(?:orization)?|cookie|session[_-]?id|ssn|ein|tin|routing(?:[_-]?number)?|account(?:[_-]?number)?)["']?\s*[:=]\s*(?!\[REDACTED)(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|[^\s"',;}\]]+)/i
  JWT_PATTERN = /(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/
  TOKEN_PREFIX_PATTERN = /\b(?:(?:sk|pk|re|whsec|ghp|gho|ghu|ghs|ghr|xox[baprs]|sess|inv|user)_[A-Za-z0-9_-]{6,}|(?:AKIA|ASIA)[A-Z0-9]{12,})\b/
  # Hex runs of 32+ characters (optionally 0x-prefixed) cover Tax Client
  # Portal invite tokens, other SecureRandom.hex tokens, and SHA-256 digests.
  # Base64url runs of 32+ characters mixing upper case, lower case and digits
  # cover SecureRandom.urlsafe_base64 tokens; identifier_like? keeps
  # CamelCase class names readable. Both run before the digit patterns so a
  # digit run inside a token can't split it.
  HEX_TOKEN_PATTERN = /(?<![0-9A-Za-z])(?:0x)?[0-9A-Fa-f]{32,}(?![0-9A-Za-z])/
  BASE64URL_TOKEN_PATTERN = /(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*\d)(?=[A-Za-z0-9_-]*[a-z])(?=[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])/
  # Document file names (tax documents, uploads), with any letters
  # (José_García_W2.pdf) and up to four words before them ("María Peña 2025
  # W-2.pdf", "jane doe w2.pdf", "Smith W-2 (final).pdf"). Common lead-in
  # words ("failed for", "scan of") end the name. Group 1 is the extension,
  # which stays. DOCUMENT_EXTENSION_PATTERN skips texts with no document
  # extension, where the file-name pattern would only cost time.
  DOCUMENT_FILENAME_PATTERN = /(?<![\p{L}\p{N}._()-])(?:(?!(?:for|of|from|to|in|on|at|by|the|a|an|and|or|with|file|named|upload|uploaded|uploading|failed|scan|scanning|could|not|document|attachment|is|was)\s)[\p{L}\p{N}._()-]+ ){0,4}[\p{L}\p{N}._()-]+\.(pdf|jpe?g|png|gif|heic|heif|tiff?|webp|bmp|docx?|xlsx?|csv|txt|rtf|zip|qbo|qfx|ofx)(?![\p{L}\p{N}])/i
  DOCUMENT_EXTENSION_PATTERN = /\.(?:pdf|jpe?g|png|gif|heic|heif|tiff?|webp|bmp|docx?|xlsx?|csv|txt|rtf|zip|qbo|qfx|ofx)(?![\p{L}\p{N}])/i
  URL_ENCODED_SSN_PATTERN = /(?<!\d)\d{3}(?:%20|%2D|%2E|\+)\d{2}(?:%20|%2D|%2E|\+)\d{4}(?!\d)/i
  SSN_PATTERN = /(?<!\d)(?:\d{3}[-\s]?\d{2}[-\s]?\d{4}|\d{3}\.\d{2}\.\d{4})(?!\d)/
  EIN_PATTERN = /(?<!\d)\d{2}[-\s]?\d{7}(?!\d)/
  # 4-4-4(-4) grouped account and card numbers. A run made only of years
  # ("2024 2025 2026") is skipped by the replacement, not the pattern.
  GROUPED_ACCOUNT_PATTERN = /(?<!\d)\d{4}(?:[-\s]\d{4}){2,}(?!\d)/
  YEAR_RUN_PATTERN = /\A(?:19|20)\d{2}(?:[-\s](?:19|20)\d{2})*\z/
  PHONE_PATTERN = /(?:\+?1[-.\s]?)?(?:\(\d{3}\)[-.\s]?|\b\d{3}[-.\s])\d{3}[-.\s]\d{4}\b/
  LONG_DIGIT_PATTERN = /(?<!\d)\d{8,}(?!\d)/
  # The order redact_text applies the patterns in; web/src/lib/sentry.ts
  # exports the same list.
  REDACTION_ORDER = %w[
    BCRYPT_HASH_PATTERN EMAIL_PATTERN AUTH_SCHEME_PATTERN KEY_VALUE_SECRET_PATTERN JWT_PATTERN TOKEN_PREFIX_PATTERN
    HEX_TOKEN_PATTERN BASE64URL_TOKEN_PATTERN DOCUMENT_FILENAME_PATTERN URL_ENCODED_SSN_PATTERN
    SSN_PATTERN EIN_PATTERN GROUPED_ACCOUNT_PATTERN PHONE_PATTERN LONG_DIGIT_PATTERN
  ].freeze

  # Postgres errors echo input values: `invalid input syntax for type integer: "<value>"`,
  # `value "<value>" is out of range`, `DETAIL:  Key (col)=(<value>) already exists`
  # (exclusion constraints add `conflicts with existing key (col)=(<value>)`),
  # and `Failing row contains (<values>)`. Values can hold newlines and
  # parentheses, and a message can be cut short, so a value runs until a
  # known DETAIL ending, a `)` closing the line before a Postgres section
  # header (`HINT:`, `CONTEXT:`, ...), Active Record's `: INSERT ...`, or
  # `LINE 1:`, or the end of the text. Key column lists may nest parentheses
  # (`lower(btrim((name)::text))`).
  PG_VALUE_END = '(?=\)(?: (?:already exists|is not present in table|is still referenced from table|conflicts with existing key)|\.?[ \t]*(?:\r?\n(?:(?:HINT|DETAIL|CONTEXT|STATEMENT|QUERY|LOCATION|WHERE):|:|LINE \d)|\z))|\z)'
  PG_KEY_VALUE_PATTERN = /(\b[Kk]ey \([^\n]{0,200}?\)=\()(.*?)#{PG_VALUE_END}/m
  PG_FAILING_ROW_PATTERN = /(Failing row contains \()(.*?)#{PG_VALUE_END}/m
  # A value can itself hold quotes (`value "Jane "Secret" Doe" is out of
  # range`), so the two Postgres messages that echo one mid-line run to the
  # last quote before their known ending. Both are anchored to the start of
  # the message to stay linear.
  PG_MESSAGE_START = '\A(?:[\w:]+:[ \t]+)?(?:ERROR:[ \t]+)?'
  PG_OUT_OF_RANGE_VALUE_PATTERN = /(#{PG_MESSAGE_START}value[ \t]+)"[^\n]*"(?=[ \t]+is out of range)/
  PG_NEAR_VALUE_PATTERN = /(#{PG_MESSAGE_START}syntax error at or near[ \t]+)"(?:[^\n]*"|[^\n]*)/
  # A quoted value after a colon runs to its last quote on the line, or to the
  # end of the line when cutting a database error to its first line left the
  # quote open. Other quoted values keep only identifiers after these words.
  PG_TRAILING_QUOTED_VALUE_PATTERN = /(:[ \t]*)"(?:[^\n]*"|[^\n]*)/
  PG_QUOTED_VALUE_PATTERN = /(?<!\w)(?:(\w+)(\s+))?"[^"]*(?:"|\z)/
  PG_IDENTIFIER_WORDS = %w[
    constraint relation table column index type function operator schema sequence
    encoding database role trigger view extension collation domain
  ].to_set.freeze

  module_function

  # Returns valid UTF-8 so a binary or malformed message can't make a regex raise.
  def utf8(text)
    string = text.to_s
    return string if string.encoding == Encoding::UTF_8 && string.valid_encoding?

    string.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?")
  end

  # The Sentry text redaction; ErrorAlertScrubber applies the same patterns
  # with labelled replacements. Mirrors redactSensitiveText in
  # web/src/lib/sentry.ts.
  def redact_text(text, replacement)
    REDACTION_ORDER.reduce(utf8(text)) { |result, name| apply_pattern(result, name, replacement) }
  end

  # Applies one shared pattern. A few keep part of their match: CamelCase
  # class names, a run of years, and a document's extension.
  def apply_pattern(text, name, replacement)
    pattern = const_get(name)
    case name
    when "BASE64URL_TOKEN_PATTERN"
      text.gsub(pattern) { |match| identifier_like?(match) ? match : replacement }
    when "DOCUMENT_FILENAME_PATTERN"
      return text unless text.match?(DOCUMENT_EXTENSION_PATTERN)

      text.gsub(pattern) { "#{replacement}.#{Regexp.last_match(1)}" }
    when "GROUPED_ACCOUNT_PATTERN"
      text.gsub(pattern) { |match| year_run?(match) ? match : replacement }
    else
      text.gsub(pattern, replacement)
    end
  end

  # CamelCase class names (EmployeeW4AssistedSessionsController) are letters
  # and digits only, with long lower-case runs (averaging 4+ letters); random
  # tokens aren't.
  def identifier_like?(match)
    return false if match.match?(/[^A-Za-z0-9]/)

    runs = match.scan(/[a-z]+/)
    !runs.empty? && runs.sum(&:length) >= 4 * runs.size
  end

  def year_run?(match)
    match.match?(YEAR_RUN_PATTERN)
  end

  # Redacts `Key (col)=(value)` and `Failing row contains (...)` details.
  def redact_db_details(text, replacement)
    utf8(text)
      .gsub(PG_KEY_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{replacement}" }
      .gsub(PG_FAILING_ROW_PATTERN) { "#{Regexp.last_match(1)}#{replacement}" }
  end

  # Redacts quoted input values in a database error's first line while keeping
  # quoted identifiers. Only meant for messages from database errors.
  def redact_db_values(text, replacement)
    quoted_replacement = "\"#{replacement}\""
    utf8(text)
      .gsub(PG_OUT_OF_RANGE_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{quoted_replacement}" }
      .gsub(PG_NEAR_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{quoted_replacement}" }
      .gsub(PG_TRAILING_QUOTED_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{quoted_replacement}" }
      .gsub(PG_QUOTED_VALUE_PATTERN) do
        word = Regexp.last_match(1)
        if word && PG_IDENTIFIER_WORDS.include?(word.downcase)
          Regexp.last_match(0)
        else
          "#{word}#{Regexp.last_match(2)}#{quoted_replacement}"
        end
      end
  end

  def first_line(text)
    utf8(text).split(/\r?\n/, 2).first.to_s
  end

  def db_error_type?(type_name)
    name = type_name.to_s
    return false if name.empty?
    return true if name.start_with?("PG::")

    klass = name.safe_constantize
    return false unless klass.is_a?(Class)

    (defined?(ActiveRecord::StatementInvalid) && klass <= ActiveRecord::StatementInvalid) ||
      (defined?(PG::Error) && klass <= PG::Error)
  end

  def db_error_in_chain?(exception)
    seen = Set.new
    current = exception
    while current && !seen.include?(current.object_id)
      seen << current.object_id
      return true if defined?(ActiveRecord::StatementInvalid) && current.is_a?(ActiveRecord::StatementInvalid)
      return true if defined?(PG::Error) && current.is_a?(PG::Error)

      current = current.respond_to?(:cause) ? current.cause : nil
    end
    false
  end
end
