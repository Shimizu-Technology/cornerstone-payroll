# frozen_string_literal: true

require_relative "support/timekeeping_breaks_and_recovery_guards"

class CreateTimekeepingBreaksAndRecoveryTables < ActiveRecord::Migration[8.1]
  NEW_TABLES = %w[
    timekeeping_breaks
    timekeeping_shift_exceptions
    timekeeping_recovery_events
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    extend_existing_tables
    create_breaks
    create_shift_exceptions
    create_recovery_events

    execute TimekeepingBreaksAndRecoveryGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{NEW_TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if NEW_TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping break, exception, and recovery evidence must be retained."
    end

    drop_table :timekeeping_recovery_events
    drop_table :timekeeping_shift_exceptions
    drop_table :timekeeping_breaks

    execute "DROP TRIGGER IF EXISTS timekeeping_shifts_break_invariants ON timekeeping_shifts"
    execute "DROP TRIGGER IF EXISTS timekeeping_shifts_entry_source_immutable ON timekeeping_shifts"
    execute "DROP FUNCTION IF EXISTS validate_timekeeping_shift_break_invariants()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_shift_entry_source()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_break_lifecycle()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_recovery_evidence_mutation()"

    revert_existing_tables
  end

  private

  def extend_existing_tables
    add_column :timekeeping_shifts, :entry_source, :string, null: false, default: "phone"
    add_column :timekeeping_shifts, :paid_break_seconds, :integer, null: false, default: 0
    add_column :timekeeping_shifts, :unpaid_break_seconds, :integer, null: false, default: 0

    add_check_constraint :timekeeping_shifts,
      "entry_source IN ('phone', 'manual_recovery')",
      name: :timekeeping_shifts_entry_source_check
    add_check_constraint :timekeeping_shifts,
      "paid_break_seconds >= 0",
      name: :timekeeping_shifts_paid_break_seconds_check
    add_check_constraint :timekeeping_shifts,
      "unpaid_break_seconds >= 0",
      name: :timekeeping_shifts_unpaid_break_seconds_check

    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_channel_check
    add_check_constraint :timekeeping_punches,
      "capture_channel IN ('phone', 'manual_recovery')",
      name: :timekeeping_punches_channel_check

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_channel_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel IN ('phone', 'manual_recovery', 'employer_review')",
      name: :timekeeping_clock_actions_channel_check

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_type_check
    add_check_constraint :timekeeping_clock_actions,
      "action_type IN ('clock_in', 'clock_out', 'break_start', 'break_end', 'record_exception', 'manual_recovery', 'attest_exception')",
      name: :timekeeping_clock_actions_type_check

    add_check_constraint :timekeeping_clock_actions, <<~SQL.squish, name: :timekeeping_clock_actions_attestation_check
      ((action_type = 'attest_exception') = (capture_channel = 'employer_review'))
      AND (capture_channel <> 'employer_review' OR (employee_account_link_id IS NULL AND punch_id IS NULL))
    SQL

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_outcome_check
    add_check_constraint :timekeeping_clock_actions, <<~SQL.squish, name: :timekeeping_clock_actions_outcome_check
      (
        outcome_kind = 'succeeded'
        AND response_status BETWEEN 200 AND 299
        AND shift_id IS NOT NULL
        AND (action_type NOT IN ('clock_in', 'clock_out') OR punch_id IS NOT NULL)
      ) OR (
        outcome_kind = 'rejected'
        AND response_status = 409
        AND shift_id IS NULL
        AND punch_id IS NULL
      )
    SQL
  end

  def revert_existing_tables
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_attestation_check

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_outcome_check
    add_check_constraint :timekeeping_clock_actions, <<~SQL.squish, name: :timekeeping_clock_actions_outcome_check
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

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_type_check
    add_check_constraint :timekeeping_clock_actions,
      "action_type IN ('clock_in', 'clock_out')",
      name: :timekeeping_clock_actions_type_check

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_channel_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel IN ('phone')",
      name: :timekeeping_clock_actions_channel_check

    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_channel_check
    add_check_constraint :timekeeping_punches,
      "capture_channel IN ('phone')",
      name: :timekeeping_punches_channel_check

    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_unpaid_break_seconds_check
    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_paid_break_seconds_check
    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_entry_source_check

    remove_column :timekeeping_shifts, :unpaid_break_seconds
    remove_column :timekeeping_shifts, :paid_break_seconds
    remove_column :timekeeping_shifts, :entry_source
  end

  def create_breaks
    create_table :timekeeping_breaks do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id
      t.string :break_type, null: false
      t.string :capture_channel, null: false, default: "phone"
      t.string :status, null: false, default: "active"
      t.datetime :started_at, null: false
      t.datetime :ended_at
      t.date :start_work_date, null: false
      t.date :end_work_date
      t.date :workweek_started_on, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.integer :duration_seconds
      t.boolean :fully_relieved
      t.boolean :paid, null: false, default: true
      t.boolean :qualifying_unpaid_meal, null: false, default: false
      t.text :notes
      t.string :start_action_key, null: false
      t.string :end_action_key
      t.jsonb :metadata, null: false, default: {}
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_breaks_tenant_key
      t.index %i[company_id shift_id],
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_breaks_one_active_per_shift
      t.index %i[company_id shift_id started_at id],
        name: :idx_timekeeping_breaks_shift_history
      t.index %i[company_id clock_subject_id start_action_key],
        unique: true,
        name: :idx_timekeeping_breaks_scoped_start_key
      t.index %i[company_id clock_subject_id end_action_key],
        unique: true,
        where: "end_action_key IS NOT NULL",
        name: :idx_timekeeping_breaks_scoped_end_key
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_breaks_module_switch
      t.index :employee_account_link_id, name: :index_timekeeping_breaks_on_employee_account_link_id

      t.exclusion_constraint "company_id WITH =, shift_id WITH =, tsrange(started_at, ended_at, '[)') WITH &&",
        using: :gist,
        name: :timekeeping_breaks_no_overlapping_intervals

      t.check_constraint "break_type IN ('paid_rest', 'unpaid_meal', 'on_duty_meal')",
        name: :timekeeping_breaks_type_check
      t.check_constraint "capture_channel IN ('phone', 'manual_recovery')",
        name: :timekeeping_breaks_channel_check
      t.check_constraint "status IN ('active', 'completed')",
        name: :timekeeping_breaks_status_check
      t.check_constraint "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
        name: :timekeeping_breaks_phone_link_check
      t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL",
        name: :timekeeping_breaks_link_employee_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :timekeeping_breaks_timezone_check
      t.check_constraint "workweek_started_on <= start_work_date",
        name: :timekeeping_breaks_workweek_check
      t.check_constraint "char_length(btrim(start_action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_breaks_start_key_check
      t.check_constraint "end_action_key IS NULL OR char_length(btrim(end_action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_breaks_end_key_check
      t.check_constraint "notes IS NULL OR char_length(notes) <= 500",
        name: :timekeeping_breaks_notes_check
      t.check_constraint "jsonb_typeof(metadata) = 'object'",
        name: :timekeeping_breaks_metadata_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_breaks_lifecycle_check
        (
          status = 'active'
          AND ended_at IS NULL
          AND end_work_date IS NULL
          AND duration_seconds IS NULL
          AND end_action_key IS NULL
          AND qualifying_unpaid_meal = false
          AND fully_relieved IS DISTINCT FROM true
        ) OR (
          status = 'completed'
          AND ended_at IS NOT NULL
          AND end_work_date IS NOT NULL
          AND ended_at >= started_at
          AND end_work_date >= start_work_date
          AND duration_seconds IS NOT NULL
          AND duration_seconds >= 0
          AND duration_seconds = floor(EXTRACT(EPOCH FROM (ended_at - started_at)))
          AND end_action_key IS NOT NULL
        )
      SQL
      t.check_constraint <<~SQL.squish, name: :timekeeping_breaks_compensation_check
        (break_type NOT IN ('paid_rest', 'on_duty_meal') OR (paid = true AND qualifying_unpaid_meal = false))
        AND (break_type <> 'on_duty_meal' OR fully_relieved IS DISTINCT FROM true)
        AND (qualifying_unpaid_meal = false OR (
          break_type = 'unpaid_meal'
          AND status = 'completed'
          AND fully_relieved IS TRUE
          AND (ended_at - started_at) >= INTERVAL '30 minutes'
          AND duration_seconds >= 1800
          AND paid = false
        ))
        AND (break_type <> 'unpaid_meal' OR status <> 'completed' OR (
          qualifying_unpaid_meal = (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes')
          AND paid = NOT (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes')
        ))
      SQL
    end

    add_foreign_key :timekeeping_breaks, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_breaks_subject, on_delete: :restrict
    add_foreign_key :timekeeping_breaks, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_breaks_subject_employee, on_delete: :restrict
    add_foreign_key :timekeeping_breaks, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_timekeeping_breaks_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_breaks, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_breaks_shift, on_delete: :restrict
    add_foreign_key :timekeeping_breaks, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_breaks_module_switch, on_delete: :restrict
  end

  def create_shift_exceptions
    create_table :timekeeping_shift_exceptions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id
      t.bigint :shift_id, null: false
      t.bigint :related_shift_id
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id
      t.string :exception_type, null: false
      t.string :authority_kind, null: false, default: "worker_report"
      t.string :capture_channel, null: false, default: "phone"
      t.datetime :recorded_at, null: false
      t.date :work_date, null: false
      t.date :workweek_started_on, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.boolean :worker_consented, null: false, default: false
      t.boolean :employer_consented, null: false, default: false
      t.boolean :extraordinary_emergency, null: false, default: false
      t.text :reason, null: false
      t.text :evidence_summary, null: false
      t.string :client_action_key, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_shift_exceptions_tenant_key
      t.index %i[company_id shift_id exception_type work_date authority_kind],
        unique: true,
        where: "related_shift_id IS NULL",
        name: :idx_timekeeping_shift_exceptions_meal_waiver_unique
      t.index %i[company_id shift_id exception_type related_shift_id authority_kind],
        unique: true,
        where: "related_shift_id IS NOT NULL",
        name: :idx_timekeeping_shift_exceptions_split_unique
      t.index %i[company_id clock_subject_id client_action_key],
        unique: true,
        name: :idx_timekeeping_shift_exceptions_scoped_key
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_shift_exceptions_module_switch
      t.index :employee_account_link_id, name: :index_timekeeping_shift_exceptions_on_employee_account_link_id

      t.check_constraint "exception_type IN ('meal_waiver', 'split_shift_emergency')",
        name: :timekeeping_shift_exceptions_type_check
      t.check_constraint "authority_kind IN ('worker_report', 'employer_attestation')",
        name: :timekeeping_shift_exceptions_authority_check
      t.check_constraint "capture_channel IN ('phone', 'manual_recovery', 'employer_review')",
        name: :timekeeping_shift_exceptions_channel_check
      t.check_constraint "authority_kind <> 'worker_report' OR (capture_channel IN ('phone', 'manual_recovery') AND employer_consented = false)",
        name: :timekeeping_shift_exceptions_worker_report_check
      t.check_constraint "authority_kind <> 'employer_attestation' OR (capture_channel = 'employer_review' AND employee_account_link_id IS NULL)",
        name: :timekeeping_shift_exceptions_employer_attestation_check
      t.check_constraint "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
        name: :timekeeping_shift_exceptions_phone_link_check
      t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL",
        name: :timekeeping_shift_exceptions_link_employee_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :timekeeping_shift_exceptions_timezone_check
      t.check_constraint "workweek_started_on <= work_date",
        name: :timekeeping_shift_exceptions_workweek_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000",
        name: :timekeeping_shift_exceptions_reason_check
      t.check_constraint "char_length(btrim(evidence_summary)) BETWEEN 1 AND 1000",
        name: :timekeeping_shift_exceptions_evidence_check
      t.check_constraint "char_length(btrim(client_action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_shift_exceptions_action_key_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_shift_exceptions_meal_waiver_consent_check
        exception_type <> 'meal_waiver' OR (
          related_shift_id IS NULL
          AND (
            (authority_kind = 'worker_report' AND worker_consented = true AND employer_consented = false)
            OR (authority_kind = 'employer_attestation' AND employer_consented = true)
          )
        )
      SQL
      t.check_constraint "exception_type <> 'split_shift_emergency' OR (extraordinary_emergency = true AND related_shift_id IS NOT NULL AND related_shift_id <> shift_id)",
        name: :timekeeping_shift_exceptions_split_emergency_check
      t.check_constraint "jsonb_typeof(metadata) = 'object'",
        name: :timekeeping_shift_exceptions_metadata_check
    end

    add_foreign_key :timekeeping_shift_exceptions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_shift_exceptions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_exceptions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_shift_exceptions_subject_employee, on_delete: :restrict
    add_foreign_key :timekeeping_shift_exceptions, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_timekeeping_shift_exceptions_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_shift_exceptions, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_shift_exceptions_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_exceptions, :timekeeping_shifts,
      column: %i[related_shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_shift_exceptions_related_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_exceptions, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_shift_exceptions_module_switch, on_delete: :restrict
  end

  def create_recovery_events
    create_table :timekeeping_recovery_events do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id
      t.string :recovery_kind, null: false
      t.string :recovery_source, null: false
      t.text :reason, null: false
      t.datetime :occurred_at, null: false
      t.date :work_date, null: false
      t.date :workweek_started_on, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.string :client_action_key, null: false
      t.jsonb :changes_summary, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_recovery_events_tenant_key
      t.index %i[company_id clock_subject_id client_action_key],
        unique: true,
        name: :idx_timekeeping_recovery_events_scoped_key
      t.index %i[company_id shift_id occurred_at id],
        name: :idx_timekeeping_recovery_events_shift_history
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_recovery_events_module_switch
      t.index :employee_account_link_id, name: :index_timekeeping_recovery_events_on_employee_account_link_id

      t.check_constraint "recovery_kind IN ('outage_shift', 'missed_clock_out')",
        name: :timekeeping_recovery_events_kind_check
      t.check_constraint "recovery_source IN ('outage', 'missed_punch', 'device_offline')",
        name: :timekeeping_recovery_events_source_check
      t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL",
        name: :timekeeping_recovery_events_link_employee_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :timekeeping_recovery_events_timezone_check
      t.check_constraint "workweek_started_on <= work_date",
        name: :timekeeping_recovery_events_workweek_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000",
        name: :timekeeping_recovery_events_reason_check
      t.check_constraint "char_length(btrim(client_action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_recovery_events_action_key_check
      t.check_constraint "jsonb_typeof(changes_summary) = 'object'",
        name: :timekeeping_recovery_events_changes_check
    end

    add_foreign_key :timekeeping_recovery_events, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_recovery_events_subject, on_delete: :restrict
    add_foreign_key :timekeeping_recovery_events, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_recovery_events_subject_employee, on_delete: :restrict
    add_foreign_key :timekeeping_recovery_events, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_timekeeping_recovery_events_employee_account_link, on_delete: :restrict
    add_foreign_key :timekeeping_recovery_events, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_recovery_events_shift, on_delete: :restrict
    add_foreign_key :timekeeping_recovery_events, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_recovery_events_module_switch, on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    NEW_TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
