# frozen_string_literal: true

module HrTaskEvidence
  UNICODE_DASHES = /[\p{Pd}\u2212\uFE58\uFE63\uFF0D]/
  UNICODE_SPACES = /\p{Zs}/
  ZERO_WIDTH_CHARS = /[\u200B-\u200D\u2060\uFEFF]/

  SSN_PATTERN = /(?<!\d)\d{3}[\s-]*\d{2}[\s-]*\d{4}(?!\d)/
  DOCUMENT_NUMBER_PATTERN = /
    \b(?:passport|document|alien\s+registration|uscis|i-94|driver'?s?\s+licen[cs]e)\s*
    (?:number|no\.?|\#|:)\s*[:\#]?\s*[a-z0-9-]*\d[a-z0-9-]*
    |\bA[\s-]?\d{7,9}\b
  /ix

  def self.normalize_for_scan(value)
    return nil if value.nil?

    value.to_s
      .unicode_normalize(:nfkc)
      .gsub(ZERO_WIDTH_CHARS, "")
      .gsub(UNICODE_DASHES, "-")
      .gsub(UNICODE_SPACES, " ")
  end

  def self.reject_identifiers!(value)
    normalized = normalize_for_scan(value)
    if normalized&.match?(SSN_PATTERN) || normalized&.match?(DOCUMENT_NUMBER_PATTERN)
      raise HrTaskWriter::Invalid, "Remove document numbers and Social Security numbers from the record"
    end
  end
end
