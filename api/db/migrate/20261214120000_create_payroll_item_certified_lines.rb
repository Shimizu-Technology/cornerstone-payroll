# frozen_string_literal: true

require_relative "support/certified_payroll_line_guards"

# Certified payroll CP-1.3a (docs/certified-payroll/CALCULATION_DESIGN.md §1.4,
# §1.5, §3.1-§3.3). Additive only.
#
# payroll_item_certified_lines holds the frozen output of a certified
# calculation: one row per certified time entry on a paycheck, with the rates
# the resolver applied, the regime floors it read and the cents allocated to
# the line. The calculator builds lines in memory; PayrollItem#calculate!
# saves them. They change only while their run is a draft or calculated run
# that was never committed, and the wage determination rates, revisions and
# regime layers a frozen line names can't change (CertifiedPayrollLineGuards).
#
# payroll_items gains the certified-calculated marker (certified_calculated_at
# and the switch row it was calculated under). A trigger keeps a marked
# paycheck's worked hours calculator-written and lets only an audited Reset
# clear the marker.
#
# certified_payroll_time_entries gains employee_wage_rate_id: which of the
# employee's own wage rates the hours are paid at (§1.5 step 1), kept on the
# employee by a two-column foreign key.
#
# Nothing calculates certified pay unless the demo-only
# payroll.certified_payroll switch is open, so other companies see no change.
#
# payroll_items and certified_payroll_time_entries already hold rows, so their
# new columns are nullable with no default, their foreign keys and check are
# added NOT VALID (20261214120060 validates them without blocking writes), and
# their indexes are built concurrently (20261214120030).
class CreatePayrollItemCertifiedLines < ActiveRecord::Migration[8.1]
  TABLE = :payroll_item_certified_lines
  # payroll_items_certified_marker_pair keeps the two marker columns set or
  # unset together, so the switch id's partial index answers "any marked
  # paycheck".
  RETENTION_TABLES = %i[payroll_items certified_payroll_time_entries payroll_item_certified_lines].freeze
  ROLLBACK_LOCK_ORDER = %i[
    companies company_module_switches employees employee_wage_rates pay_periods payroll_items
    certified_payroll_projects certified_payroll_project_regimes certified_payroll_classifications
    certified_payroll_wage_determinations certified_payroll_wd_rates certified_payroll_time_entries payroll_item_certified_lines
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :certified_payroll_time_entries, :employee_wage_rate_id, :bigint
    add_foreign_key :certified_payroll_time_entries, :employee_wage_rates, column: %i[employee_wage_rate_id employee_id],
      primary_key: %i[id employee_id], name: "fk_certified_payroll_time_entries_wage_rate", on_delete: :restrict, validate: false

    add_column :payroll_items, :certified_calculated_at, :datetime
    add_column :payroll_items, :certified_calculated_switch_id, :bigint
    add_foreign_key :payroll_items, :company_module_switches, column: %i[certified_calculated_switch_id company_id],
      primary_key: %i[id company_id], name: "fk_payroll_items_certified_switch", on_delete: :restrict, validate: false
    add_check_constraint :payroll_items, "(certified_calculated_at IS NULL) = (certified_calculated_switch_id IS NULL)",
      name: "payroll_items_certified_marker_pair", validate: false

    create_lines
    execute CertifiedPayrollLineGuards.schema_sql(connection.select_value("SELECT current_schema()"))
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    # The retention check runs before the exclusive lock (review round 2,
    # GPT 3): SHARE stops writes, so no certified data can appear between the
    # check and the drop, while reads carry on. Each check is a bounded EXISTS
    # the partial indexes from 20261214120030 can answer (they stay until the
    # columns go below), never a scan under ACCESS EXCLUSIVE.
    execute "LOCK TABLE #{RETENTION_TABLES.join(', ')} IN SHARE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_items WHERE certified_calculated_switch_id IS NOT NULL)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM certified_payroll_time_entries WHERE employee_wage_rate_id IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Certified pay must be retained. Reset certified pay and remove the lines' payrolls, then roll back the application code."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"

    drop_table TABLE
    execute CertifiedPayrollLineGuards.drop_sql
    remove_check_constraint :payroll_items, name: "payroll_items_certified_marker_pair"
    remove_foreign_key :payroll_items, name: "fk_payroll_items_certified_switch"
    remove_index :payroll_items, name: "idx_payroll_items_certified_switch", if_exists: true
    remove_column :payroll_items, :certified_calculated_switch_id
    remove_column :payroll_items, :certified_calculated_at
    remove_foreign_key :certified_payroll_time_entries, name: "fk_certified_payroll_time_entries_wage_rate"
    remove_index :certified_payroll_time_entries, name: "idx_certified_payroll_time_entries_wage_rate", if_exists: true
    remove_column :certified_payroll_time_entries, :employee_wage_rate_id
  end

  private

  def create_lines
    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_item_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :company_module_switch_id, null: false
      t.bigint :time_entry_id, null: false
      t.bigint :project_id
      t.bigint :classification_id
      # NULL when the base came from the compensation pay rate.
      t.bigint :employee_wage_rate_id
      # Frozen label inputs: the project code and classification name stay editable in Setup.
      t.string :project_code, limit: 40
      t.string :classification_code, limit: 40
      t.string :classification_name, limit: 200
      t.date :work_date, null: false
      t.date :workweek_started_on, null: false
      t.datetime :started_at
      t.integer :sequence_in_day, null: false
      # 0-based position in the paycheck's line order.
      t.integer :line_index, null: false
      t.decimal :hours_worked, precision: 8, scale: 4, null: false
      t.decimal :regular_hours, precision: 8, scale: 4, null: false
      t.decimal :overtime_hours, precision: 8, scale: 4, null: false
      t.jsonb :rule_set_versions, null: false, default: {}
      t.jsonb :regime_floors, null: false, default: []
      t.text :binding_regime_keys, array: true, null: false, default: []
      t.decimal :employee_base_rate, precision: 12, scale: 4, null: false
      t.decimal :applied_basic_rate, precision: 12, scale: 4, null: false
      t.decimal :actual_plan_fringe_credit, precision: 12, scale: 4, null: false
      t.decimal :applied_wd_fringe_credit, precision: 12, scale: 4, null: false
      t.decimal :applied_cash_fringe_rate, precision: 12, scale: 4, null: false
      # NULL until CP-4.3 (H-2B, parity) and CP-1.3b (overtime).
      t.decimal :h2b_ccpwr_floor_rate, precision: 12, scale: 4
      t.decimal :parity_floor_rate, precision: 12, scale: 4
      t.decimal :ot_basic_rate, precision: 12, scale: 4
      t.decimal :ot_premium_rate, precision: 12, scale: 4
      # After per-workweek allocation (§6).
      t.decimal :st_basic_amount, precision: 12, scale: 2, null: false
      t.decimal :cash_fringe_amount, precision: 12, scale: 2, null: false
      t.decimal :ot_premium_amount, precision: 12, scale: 2, null: false
      t.string :overtime_method, limit: 40
      t.string :weighted_ot_floor_mode, limit: 40
      t.string :excess_cash_fringe_ot_treatment, limit: 40
      t.boolean :ccpwr_offsets_fringe, null: false
      t.boolean :is_apprentice, null: false, default: false
      t.boolean :apprentice_ratio_override_to_journeyworker, null: false, default: false
      t.string :apprentice_level, limit: 40
      # Derived from regime_floors by trigger.
      t.bigint :project_regime_ids, array: true, null: false, default: []
      t.bigint :wage_determination_ids, array: true, null: false, default: []
      t.bigint :wd_rate_ids, array: true, null: false, default: []
      t.jsonb :trace, null: false, default: {}
      t.timestamps null: false

      t.index %i[payroll_item_id line_index], unique: true, name: "idx_certified_lines_item_index"
      t.index %i[payroll_item_id time_entry_id], unique: true, name: "idx_certified_lines_item_entry"
      t.index %i[company_id pay_period_id employee_id], name: "idx_certified_lines_period_employee"
      t.index %i[company_id employee_id workweek_started_on], name: "idx_certified_lines_employee_week"
      t.index %i[time_entry_id company_id], name: "idx_certified_lines_time_entry"
      t.index %i[company_module_switch_id company_id], name: "idx_certified_lines_switch"
      t.index %i[employee_wage_rate_id employee_id], where: "employee_wage_rate_id IS NOT NULL", name: "idx_certified_lines_wage_rate"
      t.index %i[project_id company_id], where: "project_id IS NOT NULL", name: "idx_certified_lines_project"
      t.index %i[classification_id company_id], where: "classification_id IS NOT NULL", name: "idx_certified_lines_classification"
      t.index :project_regime_ids, using: :gin, name: "idx_certified_lines_project_regime_ids"
      t.index :wage_determination_ids, using: :gin, name: "idx_certified_lines_wd_ids"
      t.index :wd_rate_ids, using: :gin, name: "idx_certified_lines_wd_rate_ids"

      t.check_constraint "hours_worked > 0 AND regular_hours >= 0 AND overtime_hours >= 0 AND regular_hours + overtime_hours = hours_worked",
        name: "certified_lines_hours_check"
      t.check_constraint "st_basic_amount >= 0 AND cash_fringe_amount >= 0 AND ot_premium_amount >= 0",
        name: "certified_lines_amounts_check"
      t.check_constraint <<~SQL.squish, name: "certified_lines_rates_check"
        employee_base_rate >= 0 AND applied_basic_rate >= 0 AND actual_plan_fringe_credit >= 0
        AND applied_wd_fringe_credit >= 0 AND applied_cash_fringe_rate >= 0
      SQL
      t.check_constraint <<~SQL.squish, name: "certified_lines_finite_check"
        hours_worked <> 'NaN' AND st_basic_amount <> 'NaN' AND cash_fringe_amount <> 'NaN' AND ot_premium_amount <> 'NaN'
        AND employee_base_rate <> 'NaN' AND applied_basic_rate <> 'NaN' AND applied_cash_fringe_rate <> 'NaN'
      SQL
      t.check_constraint "jsonb_typeof(regime_floors) = 'array'", name: "certified_lines_regime_floors_check"
      t.check_constraint "jsonb_typeof(rule_set_versions) = 'object' AND jsonb_typeof(trace) = 'object'",
        name: "certified_lines_json_check"
      t.check_constraint <<~SQL.squish, name: "certified_lines_id_arrays_check"
        array_position(project_regime_ids, NULL) IS NULL AND array_position(wage_determination_ids, NULL) IS NULL
        AND array_position(wd_rate_ids, NULL) IS NULL AND array_position(binding_regime_keys, NULL) IS NULL
      SQL
      t.check_constraint "line_index >= 0 AND sequence_in_day BETWEEN 1 AND 99", name: "certified_lines_order_check"
      t.check_constraint "project_id IS NULL OR classification_id IS NOT NULL", name: "certified_lines_classification_check"
      t.check_constraint "workweek_started_on <= work_date AND work_date - workweek_started_on < 7", name: "certified_lines_workweek_check"
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    { pay_periods: %i[pay_period_id fk_certified_lines_pay_period], payroll_items: %i[payroll_item_id fk_certified_lines_payroll_item],
      employees: %i[employee_id fk_certified_lines_employee], company_module_switches: %i[company_module_switch_id fk_certified_lines_switch],
      certified_payroll_projects: %i[project_id fk_certified_lines_project],
      certified_payroll_classifications: %i[classification_id fk_certified_lines_classification] }.each do |parent, (column, name)|
      add_foreign_key TABLE, parent, column: [ column, :company_id ], primary_key: %i[id company_id], name: name.to_s, on_delete: :restrict
    end
    # replace! deletes and reinserts entries; the freeze trigger refuses the cascade once the run is approved.
    add_foreign_key TABLE, :certified_payroll_time_entries, column: %i[time_entry_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_lines_time_entry", on_delete: :cascade
    add_foreign_key TABLE, :employee_wage_rates, column: %i[employee_wage_rate_id employee_id], primary_key: %i[id employee_id],
      name: "fk_certified_lines_wage_rate", on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
