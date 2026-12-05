# frozen_string_literal: true

class CreateTimekeepingPhoneClockTables < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_clock_subjects
    timekeeping_shifts
    timekeeping_punches
    timekeeping_clock_actions
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_clock_subjects
    create_shifts
    create_punches
    create_clock_actions
    install_protections
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping clock evidence and history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_clock_actions
    drop_table :timekeeping_punches
    drop_table :timekeeping_shifts
    drop_table :timekeeping_clock_subjects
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
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :employee_account_link, null: true, foreign_key: { on_delete: :restrict }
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
      t.index %i[company_id shift_id punch_type], unique: true, name: :idx_timekeeping_punches_shift_type
      t.index %i[company_id clock_subject_id occurred_at id],
        order: { occurred_at: :desc, id: :desc },
        name: :idx_timekeeping_punches_subject_history
      t.index %i[module_switch_id company_id], name: :idx_timekeeping_punches_module_switch

      t.check_constraint "punch_type IN ('clock_in', 'clock_out')",
        name: :timekeeping_punches_type_check
      t.check_constraint "capture_channel IN ('phone')",
        name: :timekeeping_punches_channel_check
      t.check_constraint "capture_channel <> 'phone' OR employee_account_link_id IS NOT NULL",
        name: :timekeeping_punches_phone_link_check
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
      t.bigint :shift_id, null: false
      t.bigint :punch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :employee_account_link, null: true, foreign_key: { on_delete: :restrict }
      t.string :capture_channel, null: false, default: "phone"
      t.string :action_type, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.integer :response_status, null: false
      t.jsonb :outcome_payload, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[company_id clock_subject_id action_key],
        unique: true,
        name: :idx_timekeeping_clock_actions_scoped_key
      t.index %i[company_id shift_id], name: :idx_timekeeping_clock_actions_shift
      t.index %i[punch_id company_id], name: :idx_timekeeping_clock_actions_punch

      t.check_constraint "capture_channel IN ('phone')",
        name: :timekeeping_clock_actions_channel_check
      t.check_constraint "capture_channel <> 'phone' OR employee_account_link_id IS NOT NULL",
        name: :timekeeping_clock_actions_phone_link_check
      t.check_constraint "action_type IN ('clock_in', 'clock_out')",
        name: :timekeeping_clock_actions_type_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128",
        name: :timekeeping_clock_actions_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :timekeeping_clock_actions_fingerprint_check
      t.check_constraint "response_status BETWEEN 200 AND 299",
        name: :timekeeping_clock_actions_status_check
      t.check_constraint "jsonb_typeof(outcome_payload) = 'object'",
        name: :timekeeping_clock_actions_payload_check
    end

    add_foreign_key :timekeeping_clock_actions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_clock_actions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_timekeeping_clock_actions_shift, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_punches,
      column: %i[punch_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_clock_actions_punch, on_delete: :restrict
  end

  def install_protections
    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_clock_subject_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping clock subjects are retained for history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.subject_kind, NEW.employee_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.subject_kind, OLD.employee_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping clock subject identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_clock_subjects_lifecycle ON timekeeping_clock_subjects;
      CREATE TRIGGER timekeeping_clock_subjects_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_clock_subjects
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_clock_subject_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_clock_subjects_no_truncate ON timekeeping_clock_subjects;
      CREATE TRIGGER timekeeping_clock_subjects_no_truncate
        BEFORE TRUNCATE ON timekeeping_clock_subjects
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_clock_subject_lifecycle();

      CREATE OR REPLACE FUNCTION protect_timekeeping_shift_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping shifts are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.module_switch_id, NEW.timezone,
            NEW.clocked_in_at, NEW.clock_in_work_date, NEW.workweek_started_on, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.module_switch_id, OLD.timezone,
            OLD.clocked_in_at, OLD.clock_in_work_date, OLD.workweek_started_on, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping shift start facts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'completed' THEN
          RAISE EXCEPTION 'Completed timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shifts_lifecycle ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_shifts
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_shift_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_shifts_no_truncate ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_no_truncate
        BEFORE TRUNCATE ON timekeeping_shifts
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_shift_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping punch and action evidence is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_punches_append_only ON timekeeping_punches;
      CREATE TRIGGER timekeeping_punches_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_punches
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_punches_no_truncate ON timekeeping_punches;
      CREATE TRIGGER timekeeping_punches_no_truncate
        BEFORE TRUNCATE ON timekeeping_punches
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_clock_actions_append_only ON timekeeping_clock_actions;
      CREATE TRIGGER timekeeping_clock_actions_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_clock_actions
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_clock_actions_no_truncate ON timekeeping_clock_actions;
      CREATE TRIGGER timekeeping_clock_actions_no_truncate
        BEFORE TRUNCATE ON timekeeping_clock_actions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();
    SQL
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
