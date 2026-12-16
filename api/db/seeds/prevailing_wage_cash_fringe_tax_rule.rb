# frozen_string_literal: true

# The global cash fringe tax rule for databases built from schema.rb
# (SeedPrevailingWageCashFringeTaxRule inserts the same row on migrated
# databases). Adds it only when missing.
require Rails.root.join("db/migrate/support/prevailing_wage_cash_fringe_tax_rule_seed")

TenantScope.as_system(reason: "Seed the global cash fringe tax rule") do
  attributes = PrevailingWageCashFringeTaxRuleSeed::ATTRIBUTES
  PayComponentTaxRule.find_or_create_by!(company_id: nil, component_key: attributes.fetch(:component_key)) do |rule|
    rule.assign_attributes(attributes)
  end
end
