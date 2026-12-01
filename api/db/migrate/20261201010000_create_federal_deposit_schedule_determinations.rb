# frozen_string_literal: true

class CreateFederalDepositScheduleDeterminations < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :federal_deposit_schedule_determinations do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.integer :tax_year, null: false
      t.string :basis, null: false
      t.jsonb :lookback_quarters, null: false, default: {}
      t.decimal :form_944_line9, precision: 12, scale: 2
      t.text :basis_source
      t.date :employer_started_on
      t.string :schedule
      t.date :next_day_trigger_on
      t.text :next_day_trigger_source
      t.date :prior_year_trigger_on
      t.boolean :prior_year_no_trigger, null: false, default: false
      t.text :prior_year_trigger_source
      t.references :last_edited_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.jsonb :confirmation_history, null: false, default: []
      t.integer :lock_version, null: false, default: 0
      t.jsonb :prior_quarter_overrides, null: false, default: {}
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :reviewed_at
      t.timestamps

      t.index %i[company_id tax_year], unique: true, name: "idx_federal_deposit_determinations_company_year"
      t.check_constraint "schedule IN ('monthly', 'semiweekly')", name: "federal_deposit_determinations_schedule_check"
      t.check_constraint "basis IN ('filed_941', 'form_944', 'new_employer')", name: "federal_deposit_determinations_basis_check"
    end

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'federal_deposit_schedule_determinations', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")

    execute "ALTER TABLE federal_deposit_schedule_determinations ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE federal_deposit_schedule_determinations FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :federal_deposit_schedule_determinations
  end
end
