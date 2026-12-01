# frozen_string_literal: true

# FICA-only staging. Final withholding uses tax:import_worksheet_1a after the
# approved publication review. Retirement limits have their own approval flow.
AnnualTaxConfig.find_or_create_by!(tax_year: 2027) do |config|
  config.assign_attributes(
    ss_wage_base: 192_300,
    ss_rate: 0.062,
    medicare_rate: 0.0145,
    additional_medicare_rate: 0.009,
    additional_medicare_threshold: 200_000,
    is_active: false,
    verification_status: "draft",
    source_references: "2027 FICA only: https://www.ssa.gov/oact/COLA/cbb.html and https://www.irs.gov/taxtopics/tc751 (checked 2026-10-24). " \
      "HOLD: import reviewed final 2027 Worksheet 1A rules from https://www.irs.gov/publications/p15t."
  )
end
