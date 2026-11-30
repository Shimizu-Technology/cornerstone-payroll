# frozen_string_literal: true

class CreateHrTasks < ActiveRecord::Migration[8.1]
  TABLES = %i[employee_hr_tasks employee_hr_task_events company_hr_task_options].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :employee_hr_tasks do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_id, null: false
      t.bigint :module_switch_id, null: false
      t.string :lifecycle_kind, null: false
      t.string :task_key, null: false
      t.string :owner_party, null: false
      t.date :due_on
      t.text :due_basis
      t.string :status, null: false, default: "open"
      t.date :completed_on
      t.references :completed_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.text :note
      t.string :source_type, null: false
      t.bigint :source_id, null: false
      t.integer :source_version
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id module_switch_id]
      t.index %i[company_id employee_id lifecycle_kind]
      t.index "company_id, employee_id, task_key, source_type, source_id, COALESCE(source_version, 0)",
        unique: true, name: "idx_employee_hr_tasks_source"
      t.check_constraint "lifecycle_kind IN ('onboarding', 'offboarding', 'standing')", name: "employee_hr_tasks_lifecycle"
      t.check_constraint "owner_party IN ('client', 'cornerstone', 'employee')", name: "employee_hr_tasks_owner"
      t.check_constraint "status IN ('open', 'done', 'waived', 'not_applicable', 'cancelled')", name: "employee_hr_tasks_status"
      t.check_constraint "(status = 'open') = (completed_on IS NULL)", name: "employee_hr_tasks_completion_date"
      t.check_constraint "source_type IN ('employee_created', 'status_event', 'policy_version', 'credential')",
        name: "employee_hr_tasks_source_type"
      t.check_constraint "source_id > 0 AND (source_version IS NULL OR source_version > 0)", name: "employee_hr_tasks_source_ids"
    end
    add_foreign_key :employee_hr_tasks, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_hr_tasks_employee"
    add_foreign_key :employee_hr_tasks, :company_module_switches, column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_hr_tasks_activation"

    create_table :employee_hr_task_events do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_hr_task_id, null: false
      t.references :actor, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :status, null: false
      t.text :note
      t.datetime :created_at, null: false
      t.index %i[company_id employee_hr_task_id]
      t.check_constraint "status IN ('open', 'done', 'waived', 'not_applicable', 'cancelled')", name: "employee_hr_task_events_status"
    end
    add_foreign_key :employee_hr_task_events, :employee_hr_tasks, column: %i[employee_hr_task_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_hr_task_events_task"

    create_table :company_hr_task_options do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.string :task_key, null: false
      t.string :owner_party
      t.jsonb :items, null: false, default: []
      t.timestamps
      t.index %i[company_id task_key], unique: true
      t.check_constraint "owner_party IN ('client', 'cornerstone', 'employee')", name: "company_hr_task_options_owner"
      t.check_constraint "jsonb_typeof(items) = 'array'", name: "company_hr_task_options_items"
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_employee_hr_task_identity() RETURNS trigger AS $$
      BEGIN
        IF (NEW.company_id, NEW.employee_id, NEW.module_switch_id, NEW.task_key, NEW.lifecycle_kind,
            NEW.source_type, NEW.source_id, NEW.source_version)
          IS DISTINCT FROM
           (OLD.company_id, OLD.employee_id, OLD.module_switch_id, OLD.task_key, OLD.lifecycle_kind,
            OLD.source_type, OLD.source_id, OLD.source_version)
        THEN
          RAISE EXCEPTION 'HR task identity is immutable' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_hr_tasks_immutable_identity ON employee_hr_tasks;
      CREATE TRIGGER employee_hr_tasks_immutable_identity BEFORE UPDATE ON employee_hr_tasks
      FOR EACH ROW EXECUTE FUNCTION protect_employee_hr_task_identity();

      CREATE OR REPLACE FUNCTION protect_employee_hr_task_event() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'HR task history is append-only' USING ERRCODE = 'check_violation';
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_hr_task_events_append_only ON employee_hr_task_events;
      CREATE TRIGGER employee_hr_task_events_append_only BEFORE UPDATE OR DELETE ON employee_hr_task_events
      FOR EACH ROW EXECUTE FUNCTION protect_employee_hr_task_event();

      DROP TRIGGER IF EXISTS employee_hr_task_events_no_truncate ON employee_hr_task_events;
      CREATE TRIGGER employee_hr_task_events_no_truncate BEFORE TRUNCATE ON employee_hr_task_events
      FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_hr_task_event();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'company_module_switches'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    TABLES.reverse_each { |table| drop_table table }
    execute "DROP FUNCTION IF EXISTS protect_employee_hr_task_identity()"
    execute "DROP FUNCTION IF EXISTS protect_employee_hr_task_event()"
  end
end
