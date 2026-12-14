# frozen_string_literal: true

# The global tax rule for cash paid in lieu of prevailing-wage fringe benefits
# (docs/certified-payroll/CALCULATION_DESIGN.md §4.2, D13; SR-11 open). Shared
# by the seeding migration and db/seeds for databases built from schema.rb.
module PrevailingWageCashFringeTaxRuleSeed
  KEY = "prevailing_wage_cash_fringe"
  ATTRIBUTES = {
    component_key: KEY, display_name: "Prevailing Wage Cash Fringe", component_kind: "earning",
    fit_treatment: "taxable", social_security_treatment: "taxable", medicare_treatment: "taxable",
    additional_medicare_treatment: "taxable", swica_treatment: "included",
    # The retirement engine's default eligible compensation is gross wages (O9).
    retirement_treatment: "included", reimbursement_treatment: "not_applicable",
    w2_gu_mapping: { "boxes" => [ "1", "3", "5" ] }, form_941_mapping: { "lines" => [ "2", "5a", "5c" ] },
    register_presentation: "separate", effective_from: Date.new(2026, 1, 1),
    source_name: "SR-11 (open): cash in lieu of fringe benefits is wages; docs/certified-payroll/SPECIALIST_REVIEW_LIST.md",
    version: "2026.1", active: true
  }.freeze
end
