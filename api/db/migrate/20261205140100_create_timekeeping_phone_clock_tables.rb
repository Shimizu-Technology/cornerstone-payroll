# frozen_string_literal: true

require_relative "support/timekeeping_phone_clock_guards"

class CreateTimekeepingPhoneClockTables < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_clock_subjects
    timekeeping_shifts
    timekeeping_punches
    timekeeping_clock_actions
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_index :employee_account_links, %i[id employee_id company_id user_id],
      unique: true,
      if_not_exists: true,
      name: :idx_employee_account_links_actor_key
    create_clock_subjects
    create_shifts
    create_punches
    create_clock_actions
    execute TimekeepingPhoneClockGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping clock evidence and history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_clock_actions
    drop_table :timekeeping_punches
    drop_table :timekeeping_shifts
    drop_table :timekeeping_clock_subjects
    remove_index :employee_account_links, name: :idx_employee_account_links_actor_key, if_exists: true
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_evidence_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_shift_lifecycle()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_clock_subject_lifecycle()"
  end

  private

  def create_clock_subjects
    create_table :timekeeping_clock_subjects do |t|
      t.references :company, null: false, index: true, foreign_key: { on_delete: :restrict }
      t.string :subject_kind, null: false, default: "employee"
      t.bigint :employee_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_clock_subjects_tenant_key
      t.index %i[id company_id employee_id], unique: true, name: :idx_timekeeping_clock_subjects_employee_key
      t.index %i[company_id employee_id],
        unique: true,
        where: "employee_id IS NOT NULL",
        name: :idx_timekeeping_clock_subjects_company_employee

      t.check_constraint "subject_kind = 'employee' AND employee_id IS NOT NULL",
        name: :timekeeping_clock_subjects_kind_check
    end

    add_foreign_key :timekeeping_clock_subjects, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_clock_subjects_employee, on_delete: :restrict
  end

  def create_shifts
    create_table :timekeeping_shifts do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :module_switch_id, null: false
      t.string :status, null: false, default: "working"
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.datetime :clocked_in_at, null: false
      t.datetime :clocked_out_at
      t.date :clock_in_work_date, null: false
      t.date :clock_out_work_date
      t.date :workweek_started_on, null: false
      t.integer :worked_seconds
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_shifts_tenant_key
      t.index %i[id company_id clock_subject_id], unique: true, name: :idx_timekeeping_shifts_subject_key
      t.index %i[company_id clock_subject_id],
        unique: true,
        where: "status IN ('working', 'on_break')",
        name: :idx_timekeeping_shifts_one_active_per_subject
      t.index %i[company_id clock_subject_id clocked_in_at id],
        order: { clocked_in_at: :desc, id: :desc },
        name: :idx_timekeeping_shifts_subject_history
      t.index %i[company_id clock_in_work_date], name: :idx_timekeeping_shifts_company_work_date
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_shifts_module_switch

      t.exclusion_constraint "company_id WITH =, clock_subject_id WITH =, tsrange(clocked_in_at, clocked_out_at, '[)') WITH &&",
        using: :gist,
        name: :timekeeping_shifts_no_overlapping_intervals

      t.check_constraint "status IN ('working', 'on_break', 'completed')",
        name: :timekeeping_shifts_status_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :timekeeping_shifts_timezone_check
      t.check_constraint "workweek_started_on <= clock_in_work_date",
        name: :timekeeping_shifts_workweek_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_shifts_lifecycle_check
        (
          status IN ('working', 'on_break')
          AND clocked_out_at IS NULL
          AND clock_out_work_date IS NULL
          AND worked_seconds IS NULL
        ) OR (
          status = 'completed'
          AND clocked_out_at IS NOT NULL
          AND clock_out_work_date IS NOT NULL
          AND clocked_out_at >= clocked_in_at
          AND clock_out_work_date >= clock_in_work_date
          AND worked_seconds IS NOT NULL
          AND worked_seconds >= 0
        )
      SQL
    end

    add_foreign_key :timekeeping_shifts, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_shifts_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shifts, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_shifts_module_switch, on_delete: :restrict
  end

  def create_punches
    create_table :timekeeping_punches do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id
      t.string :punch_type, null: false
      t.string :capture_channel, null: false, default: "phone"
      t.datetime :occurred_at, null: false
      t.date :work_date, null: false
      t.date :workweek_started_on, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.string :client_action_key, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_punches_tenant_key
      t.index %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key actor_user_id],
        unique: true,
        name: :idx_timekeeping_punches_action_target_key
      t.index %i[id company_id employee_account_link_id],
        unique: true,
        name: :idx_timekeeping_punches_action_link_key
      t.index %i[company_id clock_subject_id client_action_key],
        unique: true,
        name: :idx_timekeeping_punches_scoped_action_key
      t.index %i[company_id shift_id punch_type], unique: true, name: :idx_timekeeping_punches_shift_type
      t.index %i[company_id clock_subject_id occurred_at id],
        order: { occurred_at: :desc, id: :desc },
        name: :idx_timekeeping_punches_subject_history
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_punches_module_switch
      t.index :employee_account_link_id, name: :index_timekeeping_punches_on_employee_account_link_id

      t.check_constraint "punch_type IN ('clock_in', 'clock_out')",
        name: :timekeeping_punches_type_check
      t.check_constraint "capture_channel IN ('phone')",
        name: :timekeeping_punches_channel_check
      t.check_constraint "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
        name: :timekeeping_punches_phone_link_check
      t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL",
        name: :timekeeping_punches_link_employee_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :timekeeping_punches_timezone_check
      t.check_constraint "workweek_started_on <= work_date",
        name: :timekeeping_punches_workweek_check
      t.check_constraint "char_length(btrim(client_action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_punches_action_key_check
      t.check_constraint "jsonb_typeof(metadata) = 'object'",
        name: :timekeeping_punches_metadata_check
    end

    add_foreign_key :timekeeping_punches, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_punches_subject, on_delete: :restrict
    add_foreign_key :timekeeping_punches, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_punches_subject_employee, on_delete: :restrict
    add_foreign_key :timekeeping_punches, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_timekeeping_punches_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_punches, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_punches_shift, on_delete: :restrict
    add_foreign_key :timekeeping_punches, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_punches_module_switch, on_delete: :restrict
  end

  def create_clock_actions
    create_table :timekeeping_clock_actions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id
      t.bigint :shift_id
      t.bigint :punch_id
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id
      t.string :capture_channel, null: false, default: "phone"
      t.string :action_type, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.string :outcome_kind, null: false, default: "succeeded"
      t.integer :response_status, null: false
      t.jsonb :outcome_payload, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[company_id clock_subject_id action_key],
        unique: true,
        name: :idx_timekeeping_clock_actions_scoped_key
      t.index :punch_id,
        unique: true,
        where: "punch_id IS NOT NULL",
        name: :idx_timekeeping_clock_actions_unique_punch
      t.index %i[company_id shift_id],
        where: "shift_id IS NOT NULL",
        name: :idx_timekeeping_clock_actions_shift
      t.index %i[punch_id company_id],
        where: "punch_id IS NOT NULL",
        name: :idx_timekeeping_clock_actions_punch
      t.index :employee_account_link_id, name: :index_timekeeping_clock_actions_on_employee_account_link_id

      t.check_constraint "capture_channel IN ('phone')",
        name: :timekeeping_clock_actions_channel_check
      t.check_constraint "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
        name: :timekeeping_clock_actions_phone_link_check
      t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL",
        name: :timekeeping_clock_actions_link_employee_check
      t.check_constraint "action_type IN ('clock_in', 'clock_out')",
        name: :timekeeping_clock_actions_type_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_clock_actions_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :timekeeping_clock_actions_fingerprint_check
      t.check_constraint "outcome_kind IN ('succeeded', 'rejected')",
        name: :timekeeping_clock_actions_outcome_kind_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_clock_actions_outcome_check
        (
          outcome_kind = 'succeeded'
          AND response_status BETWEEN 200 AND 299
          AND shift_id IS NOT NULL
          AND punch_id IS NOT NULL
        ) OR (
          outcome_kind = 'rejected'
          AND response_status = 409
          AND shift_id IS NULL
          AND punch_id IS NULL
        )
      SQL
      t.check_constraint "jsonb_typeof(outcome_payload) = 'object'",
        name: :timekeeping_clock_actions_payload_check
    end

    add_foreign_key :timekeeping_clock_actions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_clock_actions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_clock_actions_subject_employee, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_timekeeping_clock_actions_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_clock_actions_shift, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_punches,
      column: %i[punch_id company_id clock_subject_id shift_id action_type capture_channel action_key actor_user_id],
      primary_key: %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key actor_user_id],
      name: :fk_timekeeping_clock_actions_punch, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_punches,
      column: %i[punch_id company_id employee_account_link_id],
      primary_key: %i[id company_id employee_account_link_id],
      name: :fk_timekeeping_clock_actions_punch_link, on_delete: :restrict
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
