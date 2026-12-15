# frozen_string_literal: true

require_relative "support/timekeeping_clock_rule_guards"

# p3.02 (#875): a company's scheduled clocking rules and hours alert
# thresholds, and the append-only history of a worker switching work category
# mid-shift. A company without a clock rules row keeps today's behavior: each
# scheduled shift's own early window, unscheduled clock-ins allowed for review
# and no hours alerts.
class CreateTimekeepingClockRulesAndCategorySwitches < ActiveRecord::Migration[8.1]
  TABLES = TimekeepingClockRuleGuards::TABLES

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_clock_rules
    create_category_switches
    execute TimekeepingClockRuleGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Clock rules and work category switch history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_work_category_switches
    drop_table :timekeeping_clock_rules
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_work_category_switch_insert()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_work_category_switch_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_clock_rules()"
  end

  private

  def create_clock_rules
    create_table :timekeeping_clock_rules do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      # Blank: each scheduled shift's own early window applies.
      t.integer :early_clock_in_minutes
      t.boolean :schedule_required, null: false, default: false
      # Blank: no alert.
      t.integer :daily_alert_minutes
      t.integer :weekly_alert_minutes
      t.references :updated_by_user, foreign_key: { to_table: :users, on_delete: :restrict }, index: { name: :idx_tk_clock_rules_updated_by }
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index :company_id, unique: true, name: :idx_tk_clock_rules_company

      t.check_constraint "early_clock_in_minutes IS NULL OR early_clock_in_minutes BETWEEN 0 AND 120",
        name: :tk_clock_rules_early_window_check
      t.check_constraint "daily_alert_minutes IS NULL OR daily_alert_minutes BETWEEN 1 AND 1440",
        name: :tk_clock_rules_daily_alert_check
      t.check_constraint "weekly_alert_minutes IS NULL OR weekly_alert_minutes BETWEEN 1 AND 10080",
        name: :tk_clock_rules_weekly_alert_check
      t.check_constraint "lock_version >= 0", name: :tk_clock_rules_lock_version_check
    end
  end

  def create_category_switches
    create_table :timekeeping_work_category_switches do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :employee_id, null: false
      t.integer :sequence_number, null: false
      t.bigint :from_work_category_id
      t.string :from_work_category_name
      t.bigint :to_work_category_id, null: false
      t.string :to_work_category_name, null: false
      t.datetime :switched_at, null: false
      t.date :work_date, null: false
      t.string :timezone, null: false
      t.string :capture_channel, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: { name: :idx_tk_category_switches_actor }
      t.references :employee_account_link, index: { name: :idx_tk_category_switches_link }
      t.string :client_action_key, null: false
      t.string :request_fingerprint, null: false
      t.text :reason
      t.datetime :created_at, null: false

      t.index %i[company_id clock_subject_id client_action_key], unique: true, name: :idx_tk_category_switches_action_key
      t.index %i[company_id shift_id sequence_number], unique: true, name: :idx_tk_category_switches_sequence
      t.index %i[company_id shift_id switched_at], unique: true, name: :idx_tk_category_switches_shift_time

      t.check_constraint "sequence_number >= 1", name: :tk_category_switches_sequence_check
      t.check_constraint "capture_channel IN ('phone', 'manual_recovery')", name: :tk_category_switches_channel_check
      t.check_constraint "capture_channel <> 'phone' OR employee_account_link_id IS NOT NULL",
        name: :tk_category_switches_phone_link_check
      t.check_constraint "capture_channel <> 'manual_recovery' OR (reason IS NOT NULL AND char_length(btrim(reason)) BETWEEN 1 AND 1000)",
        name: :tk_category_switches_reason_check
      t.check_constraint "reason IS NULL OR char_length(reason) <= 1000", name: :tk_category_switches_reason_length_check
      t.check_constraint "from_work_category_id IS DISTINCT FROM to_work_category_id",
        name: :tk_category_switches_change_check
      t.check_constraint "char_length(btrim(to_work_category_name)) BETWEEN 1 AND 255",
        name: :tk_category_switches_name_check
      t.check_constraint "char_length(btrim(client_action_key)) BETWEEN 1 AND 128", name: :tk_category_switches_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_category_switches_fingerprint_check
    end

    add_foreign_key :timekeeping_work_category_switches, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_category_switches_subject, on_delete: :restrict
    add_foreign_key :timekeeping_work_category_switches, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_category_switches_shift, on_delete: :restrict
    # Composite so the link must belong to this employee and company and to the
    # acting user. MATCH SIMPLE lets a manual recovery leave the link NULL.
    add_foreign_key :timekeeping_work_category_switches, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id], primary_key: %i[id employee_id company_id user_id],
      name: :fk_tk_category_switches_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_work_category_switches, :timekeeping_work_categories,
      column: %i[from_work_category_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_category_switches_from_category, on_delete: :restrict
    add_foreign_key :timekeeping_work_category_switches, :timekeeping_work_categories,
      column: %i[to_work_category_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_category_switches_to_category, on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
