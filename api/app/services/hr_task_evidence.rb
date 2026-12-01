# frozen_string_literal: true

module HrTaskEvidence
  SSN_PATTERN = /(?<!\d)\d{3}[\s-]*\d{2}[\s-]*\d{4}(?!\d)/
  DOCUMENT_NUMBER_PATTERN = /
    \b(?:passport|document|alien\s+registration|uscis|i-94|driver'?s?\s+licen[cs]e)\s*
    (?:number|no\.?|\#|:)\s*[:\#]?\s*[a-z0-9-]*\d[a-z0-9-]*
    |\bA[\s-]?\d{7,9}\b
  /ix

  def self.reject_identifiers!(value)
    if value&.match?(SSN_PATTERN) || value&.match?(DOCUMENT_NUMBER_PATTERN)
      raise HrTaskWriter::Invalid, "Remove document numbers and Social Security numbers from the record"
    end
  end
end
