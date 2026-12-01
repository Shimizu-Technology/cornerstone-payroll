# frozen_string_literal: true

class CreateCompanyModuleSwitches < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :company_module_switches do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.string :key, null: false
      t.datetime :turned_on_at, null: false
      # Staff identities are global principals and can administer several companies.
      t.references :turned_on_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.date :catch_up_from
      t.jsonb :checks, null: false, default: []
      t.datetime :turned_off_at
      t.references :turned_off_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.text :off_reason

      t.index %i[id company_id], unique: true
      t.index %i[company_id key], unique: true, where: "turned_off_at IS NULL", name: "idx_company_module_switches_open"
      t.index %i[company_id key id], name: "idx_company_module_switches_history"
      t.check_constraint <<~SQL.squish, name: "company_module_switches_key_check"
        key IN ('hr.checklists', 'hr.checklists.client_view', 'hr.i9_dates',
          'hr.new_hire_report', 'hr.policies', 'hr.credentials', 'hr.final_pay_proof',
          'hr.w4_summary', 'hr.pto_handoff', 'payroll.remittance_estimates', 'payroll.remittance_recording',
          'payroll.remittance_tax_dates', 'payroll.remittance_client_view', 'payroll.remittance_queue')
      SQL
      t.check_constraint "jsonb_typeof(checks) = 'array'", name: "company_module_switches_checks_array"
      t.check_constraint <<~SQL.squish, name: "company_module_switches_close_fields"
        (turned_off_at IS NULL AND turned_off_by_id IS NULL AND off_reason IS NULL)
        OR (turned_off_at IS NOT NULL AND turned_off_at >= turned_on_at AND turned_off_by_id IS NOT NULL
          AND off_reason IS NOT NULL AND btrim(off_reason) <> '')
      SQL
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_company_module_switch() RETURNS trigger AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Company module switch history must be retained' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.turned_off_at IS NOT NULL OR NEW.turned_off_at IS NULL
          OR (to_jsonb(NEW) - ARRAY['turned_off_at', 'turned_off_by_id', 'off_reason'])
             IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['turned_off_at', 'turned_off_by_id', 'off_reason'])
        THEN
          RAISE EXCEPTION 'A module activation can only be closed once' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS company_module_switches_close_once ON company_module_switches;
      CREATE TRIGGER company_module_switches_close_once BEFORE UPDATE OR DELETE ON company_module_switches
      FOR EACH ROW EXECUTE FUNCTION protect_company_module_switch();

      DROP TRIGGER IF EXISTS company_module_switches_no_truncate ON company_module_switches;
      CREATE TRIGGER company_module_switches_no_truncate BEFORE TRUNCATE ON company_module_switches
      FOR EACH STATEMENT EXECUTE FUNCTION protect_company_module_switch();
    SQL
    add_column :portal_notification_events, :module_switch_id, :bigint
    add_foreign_key :portal_notification_events, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, validate: false, name: "fk_portal_notification_events_module_switch"
    add_column :portal_notification_deliveries, :module_send_authorization_key, :string

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'company_module_switches', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'portal_notification_events'::regclass")

    execute "ALTER TABLE company_module_switches ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE company_module_switches FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :portal_notification_deliveries, :module_send_authorization_key
    remove_foreign_key :portal_notification_events, name: "fk_portal_notification_events_module_switch"
    remove_column :portal_notification_events, :module_switch_id
    drop_table :company_module_switches
    execute "DROP FUNCTION IF EXISTS protect_company_module_switch()"
  end
end
