# frozen_string_literal: true

module Section125Configuration
  MESSAGE = "Section 125 pre-tax deductions are unavailable because payroll cannot apply their Social Security and Medicare tax treatment yet."
  BENEFIT_NAME = /\b(?:section[\s_-]*125|sec\.?\s*125|cafeteria|125\s+plan|health|medical|dental|vision|fsa|hsa|flexible spending)\b/i

  def self.covered?(name:, category:, pre_tax:)
    pre_tax && (category == "insurance" || name.to_s.match?(BENEFIT_NAME))
  end
end
