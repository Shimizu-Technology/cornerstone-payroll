# frozen_string_literal: true

require_relative "support/prevailing_wage_cash_fringe_tax_rule_seed"

# Certified payroll CP-1.3a (docs/certified-payroll/CALCULATION_DESIGN.md
# §4.2, D13). Cash paid in lieu of prevailing-wage fringe benefits is wages:
# taxable for federal income tax withholding, Social Security and Medicare,
# W-2GU boxes 1, 3 and 5 and Form 941-GU lines 2, 5a and 5c (SR-11, open).
#
# One global rule row. PayComponentRuleSnapshotBuilder shows it only to
# companies that use certified payroll (include_certified_payroll:), and a
# company's own override row still wins, so other companies' posting
# snapshots and rules screen don't change.
class SeedPrevailingWageCashFringeTaxRule < ActiveRecord::Migration[8.1]
  KEY = PrevailingWageCashFringeTaxRuleSeed::KEY

  def up
    execute "SET LOCAL row_security = off"
    attributes = PrevailingWageCashFringeTaxRuleSeed::ATTRIBUTES
    columns = attributes.keys + %i[created_at updated_at]
    values = attributes.values.map { |value| value.is_a?(Hash) ? "#{quote(value.to_json)}::jsonb" : quote(value) } + %w[now() now()]
    execute <<~SQL
      INSERT INTO pay_component_tax_rules (#{columns.join(', ')})
      SELECT #{values.join(', ')}
      WHERE NOT EXISTS (SELECT 1 FROM pay_component_tax_rules WHERE company_id IS NULL AND component_key = #{quote(KEY)})
    SQL
  end

  def down
    execute "SET LOCAL row_security = off"
    if connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM payroll_liability_entries e JOIN pay_component_tax_rules r ON r.id = e.pay_component_tax_rule_id
        WHERE r.company_id IS NULL AND r.component_key = #{quote(KEY)}
      )
    SQL
      raise ActiveRecord::IrreversibleMigration, "The cash fringe tax rule was used by a liability posting and must be kept."
    end

    execute "DELETE FROM pay_component_tax_rules WHERE company_id IS NULL AND component_key = #{quote(KEY)}"
  end

  private

  def quote(value)
    connection.quote(value)
  end
end
