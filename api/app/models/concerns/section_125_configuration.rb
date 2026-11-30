# frozen_string_literal: true

module Section125Configuration
  MESSAGE = "Only retirement deductions can be set up pre-tax. Section 125 and other pre-tax benefits need tax treatment Cornerstone does not yet support."
  BENEFIT_NAME = /(?<![[:alnum:]])(?:(?:section[\s_-]*|sec\.?[\s_-]*)?125|cafeteria|health|healthcare|insurance|life|cancer|aflac|premium[\s_-]+only|medical|dental|vision|fsa|hsa|flexible[\s_-]+spending)(?![[:alnum:]])/i
  RETIREMENT_NAME = /(?<![[:alnum:]])(?:retirement|401[\s(-]*k\)?|403[\s(-]*b\)?|457[\s(-]*b\)?|simple[\s_-]+ira)(?![[:alnum:]])/i
  INACTIVE_IMPORT_CONTEXT = :inactive_pretax_import

  def self.covered?(name:, category:, pre_tax:)
    pre_tax && (category != "retirement" || name.to_s.match?(BENEFIT_NAME))
  end

  def self.recurring_adjustment_covered?(entry)
    label = entry["label"].to_s
    category = "retirement" if label.match?(RETIREMENT_NAME)
    covered?(name: label, category: category, pre_tax: entry["treatment"] == "pre_tax_deduction")
  end

  def self.review_message(name)
    "#{name}: imported inactive. Cornerstone must confirm the tax treatment before this deduction is used."
  end
end
