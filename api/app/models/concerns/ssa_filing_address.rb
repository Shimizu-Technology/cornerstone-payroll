# frozen_string_literal: true

# The optional "Address for SSA filing" street lines staff enter when a stored
# address line does not fit the SSA e-file's 22-character field even after
# USPS abbreviation. Only Efw2Formatting#filing_address_line reads them.
module SsaFilingAddress
  extend ActiveSupport::Concern

  FIELDS = Efw2Formatting::SSA_ADDRESS_FIELDS.values.freeze

  included do
    before_validation { FIELDS.each { |field| self[field] = self[field].to_s.squish.presence } }
    validate :ssa_address_lines_fit_efile
  end

  private

  def ssa_address_lines_fit_efile
    FIELDS.each do |field|
      value = self[field]
      next if value.nil?

      text = Efw2Formatting.transliterated(value)
      if text.include?("?") || text.match?(/[^\x00-\x7F]/)
        errors.add(field, "contains letters that cannot be written in the e-file")
      elsif Efw2Formatting.clean(value).blank?
        errors.add(field, "has no characters that can be written in the e-file")
      elsif Efw2Formatting.clean(value).length > Efw2Formatting::ADDRESS_LINE_WIDTH
        errors.add(field, "must be #{Efw2Formatting::ADDRESS_LINE_WIDTH} characters or fewer for the SSA e-file")
      elsif W9Digital.full_tin?(value)
        errors.add(field, EmployeeContactValidator::ADDRESS_TIN_ERROR)
      end
    end
  end
end
