# frozen_string_literal: true

# Version 1 of each certified payroll regime's rule set, for databases built
# from schema.rb (CreateCertifiedPayrollRuleSets inserts the same rows on
# migrated databases). Adds only missing (regime_key, version) rows.
require Rails.root.join("db/migrate/support/certified_payroll_rule_set_seeds")

CertifiedPayrollRuleSetSeeds::ROWS.each do |row|
  CertifiedPayrollRuleSet.find_or_create_by!(regime_key: row.fetch(:regime_key), version: row.fetch(:version)) do |rule_set|
    rule_set.effective_from = row.fetch(:effective_from)
    rule_set.params = row.fetch(:params)
    rule_set.source_citations = row.fetch(:source_citations)
    rule_set.review_refs = row.fetch(:review_refs)
    rule_set.approved_at = Time.current
  end
end
