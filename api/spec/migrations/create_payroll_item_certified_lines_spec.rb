# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_payroll_item_certified_lines.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_seed_prevailing_wage_cash_fringe_tax_rule.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards. The spec isn't
# transactional itself, so every record it needs is created inside the
# rolled-back block.
RSpec.describe CreatePayrollItemCertifiedLines, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:seed) { SeedPrevailingWageCashFringeTaxRule.new.tap { |m| m.verbose = false } }
  let(:table) { described_class::TABLE.to_s }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ PayrollItemCertifiedLine, PayrollItem, CertifiedPayrollTimeEntry ].each(&:reset_column_information)
  end

  def exists?(sql) = connection.select_value("SELECT #{sql} IS NOT NULL")

  it "rolls back cleanly and comes back with its table, columns, company policy, triggers and registered guards" do
    rolled_back do
      migration.down
      expect(exists?("to_regclass('payroll_item_certified_lines')")).to be(false)
      expect(connection.column_exists?(:payroll_items, :certified_calculated_at)).to be(false)
      expect(connection.column_exists?(:certified_payroll_time_entries, :employee_wage_rate_id)).to be(false)
      expect(exists?("to_regproc('protect_certified_payroll_item_hours')")).to be(false)

      migration.up
      expect(exists?("to_regclass('payroll_item_certified_lines')")).to be(true)
      expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
        .to eq([ "company_isolation" ])
      triggers = connection.select_values(<<~SQL)
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
        WHERE c.relname IN ('payroll_item_certified_lines', 'payroll_items', 'certified_payroll_wd_rates',
          'certified_payroll_wage_determinations', 'certified_payroll_project_regimes') AND NOT t.tgisinternal
      SQL
      expect(triggers).to include("payroll_item_certified_lines_derive_ids", "payroll_item_certified_lines_freeze",
        "payroll_item_certified_lines_no_truncate", "payroll_items_certified_hours", "certified_payroll_wd_rates_frozen",
        "certified_payroll_wage_determinations_frozen", "certified_payroll_project_regimes_frozen")
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a paycheck is marked" do
    rolled_back do
      company = create(:company)
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
      switch = CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::CERTIFIED_PAYROLL_KEY, turned_on_at: Time.current, turned_on_by: actor)
      create(:payroll_item, company: company, employee: employee, pay_period: period,
        certified_calculated_at: Time.current, certified_calculated_switch_id: switch.id)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end

  it "seeds one global cash fringe rule that is taxable for FIT, Social Security and Medicare, and removes it on rollback" do
    rolled_back do
      seed.down
      expect(PayComponentTaxRule.where(company_id: nil, component_key: "prevailing_wage_cash_fringe")).to be_empty
      seed.up
      seed.up # Idempotent.
      rule = PayComponentTaxRule.find_by!(company_id: nil, component_key: "prevailing_wage_cash_fringe")
      expect(rule).to have_attributes(fit_treatment: "taxable", social_security_treatment: "taxable", medicare_treatment: "taxable",
        additional_medicare_treatment: "taxable", swica_treatment: "included", retirement_treatment: "included",
        w2_gu_mapping: { "boxes" => %w[1 3 5] }, form_941_mapping: { "lines" => %w[2 5a 5c] }, effective_from: Date.new(2026, 1, 1))
      expect(rule).to be_valid
      expect(PayComponentTaxRule.where(company_id: nil, component_key: "prevailing_wage_cash_fringe").count).to eq(1)
    end
  end
end
