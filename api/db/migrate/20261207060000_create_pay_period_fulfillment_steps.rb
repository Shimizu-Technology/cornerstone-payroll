# frozen_string_literal: true

# M4.5 p2.04: C-03 post-commit fulfillment steps. Per-company step defaults,
# one row per core step on each committed pay run, and an append-only event
# history. All three tables are company-scoped under RLS.
class CreatePayPeriodFulfillmentSteps < ActiveRecord::Migration[8.1]
  TABLES = %w[company_fulfillment_step_defaults pay_period_fulfillment_steps pay_period_fulfillment_step_events].freeze
  STEP_KEYS_SQL = "('prep_tax_checks', 'drop_tax_checks', 'prep_payroll_checks', 'deliver_payroll_checks')"
  STATUSES_SQL = "('not_started', 'in_progress', 'blocked', 'done', 'not_applicable', 'cancelled')"
  EVENT_TYPES_SQL = "('generated', 'assigned', 'status_changed', 'proof_attached', 'proof_replaced', 'completed', 'reopened', 'cancelled')"
  POSITION_SQL = <<~SQL.squish
    position = CASE step_key
      WHEN 'prep_tax_checks' THEN 1
      WHEN 'drop_tax_checks' THEN 2
      WHEN 'prep_payroll_checks' THEN 3
      WHEN 'deliver_payroll_checks' THEN 4
    END
  SQL

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :company_fulfillment_step_defaults do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :step_key, null: false
      t.boolean :enabled, null: false, default: true
      t.references :default_assignee, foreign_key: { to_table: :users, on_delete: :nullify }
      t.integer :due_offset_days_from_payday, null: false
      t.boolean :proof_required, null: false
      t.references :updated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.timestamps null: false

      t.check_constraint "step_key IN #{STEP_KEYS_SQL}", name: "company_fulfillment_step_defaults_step_key_check"
      t.check_constraint "due_offset_days_from_payday BETWEEN -7 AND 14",
        name: "company_fulfillment_step_defaults_due_offset_check"
    end
    add_index :company_fulfillment_step_defaults, %i[company_id step_key], unique: true,
      name: "idx_company_fulfillment_step_defaults_key"

    create_table :pay_period_fulfillment_steps do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }
      t.bigint :pay_period_id, null: false
      t.string :step_key, null: false
      t.integer :position, null: false
      t.string :status, null: false, default: "not_started"
      t.references :assigned_to, foreign_key: { to_table: :users, on_delete: :nullify }
      t.date :due_on
      # Set when the due date fell back to weekdays because Guam holidays for
      # a year it crossed aren't loaded yet.
      t.text :calendar_warning
      t.boolean :proof_required, null: false, default: false
      t.bigint :proof_document_id
      t.text :proof_note
      t.text :blocker_reason
      t.datetime :started_at
      t.datetime :completed_at
      t.references :completed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.integer :lock_version, null: false, default: 0
      t.timestamps null: false

      t.check_constraint "step_key IN #{STEP_KEYS_SQL}", name: "pay_period_fulfillment_steps_step_key_check"
      t.check_constraint "position BETWEEN 1 AND 4", name: "pay_period_fulfillment_steps_position_check"
      t.check_constraint POSITION_SQL, name: "pay_period_fulfillment_steps_position_order_check"
      t.check_constraint "status IN #{STATUSES_SQL}", name: "pay_period_fulfillment_steps_status_check"
      t.check_constraint "status <> 'blocked' OR length(btrim(coalesce(blocker_reason, ''))) > 0",
        name: "pay_period_fulfillment_steps_blocker_reason_check"
    end
    add_index :pay_period_fulfillment_steps, %i[pay_period_id step_key], unique: true,
      name: "idx_pay_period_fulfillment_steps_key"
    add_index :pay_period_fulfillment_steps, %i[id company_id], unique: true,
      name: "idx_pay_period_fulfillment_steps_tenant_key"
    add_index :pay_period_fulfillment_steps, %i[company_id proof_document_id],
      where: "proof_document_id IS NOT NULL", name: "idx_pay_period_fulfillment_steps_proof_document"
    add_foreign_key :pay_period_fulfillment_steps, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_pay_period_fulfillment_steps_pay_period_tenant", on_delete: :restrict
    add_foreign_key :pay_period_fulfillment_steps, :client_documents,
      column: %i[proof_document_id company_id], primary_key: %i[id company_id],
      name: "fk_pay_period_fulfillment_steps_proof_document_tenant", on_delete: :restrict

    create_table :pay_period_fulfillment_step_events do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }
      t.bigint :pay_period_fulfillment_step_id, null: false
      t.references :actor, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :event_type, null: false
      t.bigint :client_document_id
      t.string :from_status
      t.string :to_status
      t.text :note
      t.datetime :occurred_at, null: false
      t.timestamps null: false

      t.check_constraint "event_type IN #{EVENT_TYPES_SQL}", name: "pay_period_fulfillment_step_events_event_type_check"
      t.check_constraint "from_status IS NULL OR from_status IN #{STATUSES_SQL}",
        name: "pay_period_fulfillment_step_events_from_status_check"
      t.check_constraint "to_status IS NULL OR to_status IN #{STATUSES_SQL}",
        name: "pay_period_fulfillment_step_events_to_status_check"
    end
    add_index :pay_period_fulfillment_step_events, %i[pay_period_fulfillment_step_id occurred_at],
      name: "idx_pay_period_fulfillment_step_events_step"
    add_index :pay_period_fulfillment_step_events, %i[company_id client_document_id],
      where: "client_document_id IS NOT NULL", name: "idx_pay_period_fulfillment_step_events_document"
    add_foreign_key :pay_period_fulfillment_step_events, :pay_period_fulfillment_steps,
      column: %i[pay_period_fulfillment_step_id company_id], primary_key: %i[id company_id],
      name: "fk_pay_period_fulfillment_step_events_step_tenant", on_delete: :restrict
    add_foreign_key :pay_period_fulfillment_step_events, :client_documents,
      column: %i[client_document_id company_id], primary_key: %i[id company_id],
      name: "fk_pay_period_fulfillment_step_events_document_tenant", on_delete: :restrict

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_pay_period_fulfillment_step_event_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'pay_period_fulfillment_step_events are append-only'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_append_only ON pay_period_fulfillment_step_events;
      CREATE TRIGGER pay_period_fulfillment_step_events_append_only
        BEFORE UPDATE OR DELETE ON pay_period_fulfillment_step_events
        FOR EACH ROW EXECUTE FUNCTION prevent_pay_period_fulfillment_step_event_mutation();

      DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_no_truncate ON pay_period_fulfillment_step_events;
      CREATE TRIGGER pay_period_fulfillment_step_events_no_truncate
        BEFORE TRUNCATE ON pay_period_fulfillment_step_events
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_pay_period_fulfillment_step_event_mutation();
    SQL

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    if table_exists?(:pay_period_fulfillment_steps) && table_exists?(:pay_period_fulfillment_step_events)
      execute "LOCK TABLE pay_period_fulfillment_steps, pay_period_fulfillment_step_events IN ACCESS EXCLUSIVE MODE"
      if connection.select_value(<<~SQL)
        SELECT EXISTS (SELECT 1 FROM pay_period_fulfillment_steps) OR EXISTS (SELECT 1 FROM pay_period_fulfillment_step_events)
      SQL
        raise ActiveRecord::IrreversibleMigration,
          "Fulfillment steps and their history exist and must be retained. Turn off payroll.firm_ops and roll back application code instead."
      end
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_no_truncate ON pay_period_fulfillment_step_events;
      DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_append_only ON pay_period_fulfillment_step_events;
      DROP FUNCTION IF EXISTS prevent_pay_period_fulfillment_step_event_mutation();
    SQL
    drop_table :pay_period_fulfillment_step_events, if_exists: true
    drop_table :pay_period_fulfillment_steps, if_exists: true
    drop_table :company_fulfillment_step_defaults, if_exists: true
  end

  private

  # The same company policy RlsDatabase.install! creates for each table.
  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false, NULL, false)"
    end
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    TABLES.each do |table|
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
