# frozen_string_literal: true

require "set"

# Text patterns for personal data, financial identifiers, Tax Client Portal
# tokens, and Postgres-echoed input values. Shared by the Sentry initializer
# (config/initializers/sentry.rb) and the error alert email scrubber
# (ErrorAlertScrubber) so both outbound error paths redact the same shapes.
#
# Keep the text patterns identical to web/src/lib/sentry.ts. Both sides'
# tests read api/spec/fixtures/files/sentry_redaction_vectors.json.
module SensitiveTextPatterns
  # Hex runs of 32+ characters cover Tax Client Portal invite tokens, other
  # SecureRandom.hex tokens, and SHA-256 digests. Base64url runs of 32+
  # characters mixing upper case, lower case and digits cover
  # SecureRandom.urlsafe_base64 tokens; requiring all three keeps snake_case
  # identifiers readable. Run both before the digit patterns so a digit run
  # inside a token can't split it.
  HEX_TOKEN_PATTERN = /(?<![0-9A-Za-z])[0-9A-Fa-f]{32,}(?![0-9A-Za-z])/
  BASE64URL_TOKEN_PATTERN = /(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*\d)(?=[A-Za-z0-9_-]*[a-z])(?=[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])/
  # Document file names (tax documents, uploads); group 1 is the extension.
  DOCUMENT_FILENAME_PATTERN = /(?<![A-Za-z0-9._-])[A-Za-z0-9._-]+\.(pdf|jpe?g|png|gif|heic|heif|tiff?|webp|bmp|docx?|xlsx?|csv|txt|rtf|zip|qbo|qfx|ofx)(?![A-Za-z0-9])/i
  SSN_PATTERN = /(?<!\d)(?:\d{3}[-\s]?\d{2}[-\s]?\d{4}|\d{3}\.\d{2}\.\d{4})(?!\d)/
  EIN_PATTERN = /(?<!\d)\d{2}[-\s]?\d{7}(?!\d)/
  # 4-4-4(-4) grouped account and card numbers; runs of years ("2024 2025 2026") stay readable.
  GROUPED_ACCOUNT_PATTERN = /(?<!\d)(?!(?:(?:19|20)\d{2}[-\s]){2,}(?:19|20)\d{2}(?!\d))\d{4}(?:[-\s]\d{4}){2,}(?!\d)/
  LONG_DIGIT_PATTERN = /(?<!\d)\d{8,}(?!\d)/
  EMAIL_PATTERN = /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/

  # Postgres errors echo input values: `invalid input syntax for type integer: "<value>"`,
  # `value "<value>" is out of range`, `DETAIL:  Key (col)=(<value>) already exists`,
  # and `Failing row contains (<values>)`. Quoted identifiers after the words in
  # PG_IDENTIFIER_WORDS (constraint, column, relation names) stay readable.
  PG_KEY_VALUE_PATTERN = /(Key \([^)\n]*\)=\()[^\n]*\)/
  PG_FAILING_ROW_PATTERN = /(Failing row contains \()[^\n]*\)/
  PG_TRAILING_QUOTED_VALUE_PATTERN = /(:\s*)"[^\n]*"/
  PG_QUOTED_VALUE_PATTERN = /(?<!\w)"[^"\n]*"/
  PG_IDENTIFIER_WORDS = %w[
    constraint relation table column index type function operator schema sequence
    encoding database role trigger view extension collation domain
  ].freeze

  module_function

  # Redacts `Key (col)=(value)` and `Failing row contains (...)` details.
  def redact_db_details(text, replacement)
    text
      .gsub(PG_KEY_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{replacement})" }
      .gsub(PG_FAILING_ROW_PATTERN) { "#{Regexp.last_match(1)}#{replacement})" }
  end

  # Redacts quoted input values in a database error's first line while keeping
  # quoted identifiers. Only meant for messages from database errors.
  def redact_db_values(text, replacement)
    quoted_replacement = "\"#{replacement}\""
    text
      .gsub(PG_TRAILING_QUOTED_VALUE_PATTERN) { "#{Regexp.last_match(1)}#{quoted_replacement}" }
      .gsub(PG_QUOTED_VALUE_PATTERN) do
        match = Regexp.last_match
        preceding_word = match.pre_match[/(\w+)\s+\z/, 1].to_s.downcase
        PG_IDENTIFIER_WORDS.include?(preceding_word) || match[0] == quoted_replacement ? match[0] : quoted_replacement
      end
  end

  def first_line(text)
    text.to_s.split(/\r?\n/, 2).first.to_s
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
