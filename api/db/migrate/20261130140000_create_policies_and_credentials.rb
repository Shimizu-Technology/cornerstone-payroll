# frozen_string_literal: true

class CreatePoliciesAndCredentials < ActiveRecord::Migration[8.1]
  TABLES = %i[
    company_policies
    company_policy_versions
    policy_acknowledgments
    company_credential_types
    employee_credentials
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :company_policies do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.string :title, null: false
      t.string :owner_party, null: false, default: "client"
      t.jsonb :audience_rule, null: false, default: { "scope" => "all_active" }
      t.integer :ack_due_days, null: false, default: 14
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id status]
      t.index "company_id, lower(btrim(title))", unique: true, name: "idx_company_policies_unique_title"
      t.check_constraint "length(btrim(title)) > 0", name: "company_policies_title_present"
      t.check_constraint "owner_party IN ('client', 'cornerstone')", name: "company_policies_owner_party"
      t.check_constraint "jsonb_typeof(audience_rule) = 'object'", name: "company_policies_audience_rule_object"
      t.check_constraint "ack_due_days >= 0 AND ack_due_days <= 365", name: "company_policies_ack_due_days"
      t.check_constraint "status IN ('active', 'archived')", name: "company_policies_status"
      t.check_constraint "(status = 'archived') = (archived_at IS NOT NULL)", name: "company_policies_archived_at"
    end

    create_table :company_policy_versions do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :company_policy_id, null: false
      t.bigint :module_switch_id, null: false
      t.integer :version_number, null: false
      t.string :version_label, null: false
      t.date :effective_on, null: false
      t.text :summary, null: false
      t.string :master_copy_location, null: false
      t.datetime :published_at, null: false
      t.references :published_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.boolean :requires_reacknowledgment, null: false, default: true
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id company_policy_id version_number], unique: true, name: "idx_policy_versions_number"
      t.index "company_id, company_policy_id, lower(btrim(version_label))", unique: true, name: "idx_policy_versions_label"
      t.index %i[company_id module_switch_id]
      t.check_constraint "version_number > 0", name: "company_policy_versions_positive_number"
      t.check_constraint "length(btrim(version_label)) > 0", name: "company_policy_versions_label_present"
      t.check_constraint "length(btrim(summary)) > 0", name: "company_policy_versions_summary_present"
      t.check_constraint "length(btrim(master_copy_location)) > 0", name: "company_policy_versions_location_present"
    end
    add_foreign_key :company_policy_versions, :company_policies,
      column: %i[company_policy_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_company_policy_versions_policy"
    add_foreign_key :company_policy_versions, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_company_policy_versions_activation"

    create_table :policy_acknowledgments do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :company_policy_version_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :module_switch_id, null: false
      t.string :method, null: false, default: "paper_recorded"
      t.date :acknowledged_on, null: false
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :paper_location, null: false
      t.text :note
      t.timestamps

      t.index %i[company_id company_policy_version_id employee_id], unique: true, name: "idx_policy_acks_version_employee"
      t.index %i[company_id employee_id]
      t.index %i[company_id module_switch_id]
      t.check_constraint "method IN ('paper_recorded')", name: "policy_acknowledgments_method"
      t.check_constraint "length(btrim(paper_location)) > 0", name: "policy_acknowledgments_paper_location"
    end
    add_foreign_key :policy_acknowledgments, :company_policy_versions,
      column: %i[company_policy_version_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_policy_acknowledgments_version"
    add_foreign_key :policy_acknowledgments, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_policy_acknowledgments_employee"
    add_foreign_key :policy_acknowledgments, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_policy_acknowledgments_activation"

    create_table :company_credential_types do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.string :name, null: false
      t.string :category, null: false, default: "health_certificate"
      t.string :owner_party, null: false, default: "client"
      t.jsonb :applies_to, null: false, default: { "scope" => "assigned_only" }
      t.jsonb :reminder_days, null: false, default: [ 30, 7, 0 ]
      t.text :renewal_note
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id status]
      t.index "company_id, lower(btrim(name))", unique: true, name: "idx_company_credential_types_unique_name"
      t.check_constraint "length(btrim(name)) > 0", name: "company_credential_types_name_present"
      t.check_constraint "category IN ('health_certificate', 'license', 'certification', 'permit', 'other')",
        name: "company_credential_types_category"
      t.check_constraint "owner_party IN ('client', 'cornerstone')", name: "company_credential_types_owner_party"
      t.check_constraint "jsonb_typeof(applies_to) = 'object'", name: "company_credential_types_applies_to_object"
      t.check_constraint "jsonb_typeof(reminder_days) = 'array'", name: "company_credential_types_reminder_days_array"
      t.check_constraint "status IN ('active', 'archived')", name: "company_credential_types_status"
      t.check_constraint "(status = 'archived') = (archived_at IS NOT NULL)", name: "company_credential_types_archived_at"
    end

    create_table :employee_credentials do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_id, null: false
      t.bigint :company_credential_type_id, null: false
      t.bigint :module_switch_id, null: false
      t.date :issued_on, null: false
      t.date :expires_on
      t.string :identifier_last4, limit: 4
      t.string :paper_location
      t.bigint :client_document_id
      t.references :verified_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :verified_at
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :replaces_credential_id
      t.string :state, null: false, default: "active"
      t.text :state_reason
      t.references :state_changed_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :state_changed_at
      t.bigint :prior_termination_event_id
      t.text :note
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id employee_id company_credential_type_id], name: "idx_employee_credentials_emp_type"
      t.index %i[company_id employee_id company_credential_type_id], unique: true,
        where: "state = 'active'", name: "idx_employee_credentials_one_active"
      t.index %i[company_id replaces_credential_id], unique: true,
        where: "replaces_credential_id IS NOT NULL", name: "idx_employee_credentials_unique_replaces"
      t.index %i[company_id state expires_on], name: "idx_employee_credentials_expiry_scan"
      t.index %i[company_id client_document_id], where: "client_document_id IS NOT NULL",
        name: "idx_employee_credentials_document"
      t.index %i[prior_termination_event_id employee_id company_id],
        where: "prior_termination_event_id IS NOT NULL",
        name: "idx_employee_credentials_prior_termination_event"
      t.index %i[company_id module_switch_id]
      t.check_constraint "expires_on IS NULL OR expires_on >= issued_on", name: "employee_credentials_dates"
      t.check_constraint "identifier_last4 IS NULL OR identifier_last4 ~ '^[A-Za-z0-9]{1,4}$'",
        name: "employee_credentials_identifier_last4"
      t.check_constraint "(verified_by_id IS NULL) = (verified_at IS NULL)", name: "employee_credentials_verification"
      t.check_constraint "replaces_credential_id IS NULL OR replaces_credential_id <> id",
        name: "employee_credentials_not_self_replacing"
      t.check_constraint "state IN ('active', 'replaced', 'waived', 'inactive')", name: "employee_credentials_state"
      t.check_constraint "state NOT IN ('waived', 'inactive') OR (state_reason IS NOT NULL AND length(btrim(state_reason)) > 0)",
        name: "employee_credentials_state_reason"
    end
    add_foreign_key :employee_credentials, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_employee"
    add_foreign_key :employee_credentials, :company_credential_types,
      column: %i[company_credential_type_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_type"
    add_foreign_key :employee_credentials, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_activation"
    add_foreign_key :employee_credentials, :client_documents,
      column: %i[client_document_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_document"
    add_index :employee_status_events, %i[id employee_id company_id],
      unique: true, name: "idx_employee_status_events_id_employee_company"
    add_foreign_key :employee_credentials, :employee_credentials,
      column: %i[replaces_credential_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_replaces"
    add_foreign_key :employee_credentials, :employee_status_events,
      column: %i[prior_termination_event_id employee_id company_id],
      primary_key: %i[id employee_id company_id],
      on_delete: :restrict, name: "fk_employee_credentials_prior_termination_event"

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_company_policy_retention() RETURNS trigger AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Policies are retained and must be archived instead of deleted' USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
          RAISE EXCEPTION 'Policy company is immutable' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS company_policies_retention ON company_policies;
      CREATE TRIGGER company_policies_retention BEFORE UPDATE OR DELETE ON company_policies
      FOR EACH ROW EXECUTE FUNCTION protect_company_policy_retention();

      DROP TRIGGER IF EXISTS company_policies_no_truncate ON company_policies;
      CREATE TRIGGER company_policies_no_truncate BEFORE TRUNCATE ON company_policies
      FOR EACH STATEMENT EXECUTE FUNCTION protect_company_policy_retention();

      CREATE OR REPLACE FUNCTION protect_company_policy_version_immutability() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'Published policy versions are immutable and cannot be changed or deleted' USING ERRCODE = 'check_violation';
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS company_policy_versions_immutable ON company_policy_versions;
      CREATE TRIGGER company_policy_versions_immutable BEFORE UPDATE OR DELETE ON company_policy_versions
      FOR EACH ROW EXECUTE FUNCTION protect_company_policy_version_immutability();

      DROP TRIGGER IF EXISTS company_policy_versions_no_truncate ON company_policy_versions;
      CREATE TRIGGER company_policy_versions_no_truncate BEFORE TRUNCATE ON company_policy_versions
      FOR EACH STATEMENT EXECUTE FUNCTION protect_company_policy_version_immutability();

      CREATE OR REPLACE FUNCTION protect_policy_acknowledgment_append_only() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'Policy acknowledgments are append-only and cannot be changed or deleted' USING ERRCODE = 'check_violation';
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS policy_acknowledgments_append_only ON policy_acknowledgments;
      CREATE TRIGGER policy_acknowledgments_append_only BEFORE UPDATE OR DELETE ON policy_acknowledgments
      FOR EACH ROW EXECUTE FUNCTION protect_policy_acknowledgment_append_only();

      DROP TRIGGER IF EXISTS policy_acknowledgments_no_truncate ON policy_acknowledgments;
      CREATE TRIGGER policy_acknowledgments_no_truncate BEFORE TRUNCATE ON policy_acknowledgments
      FOR EACH STATEMENT EXECUTE FUNCTION protect_policy_acknowledgment_append_only();

      CREATE OR REPLACE FUNCTION protect_company_credential_type_retention() RETURNS trigger AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Credential types are retained and must be archived instead of deleted' USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
          RAISE EXCEPTION 'Credential type company is immutable' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS company_credential_types_retention ON company_credential_types;
      CREATE TRIGGER company_credential_types_retention BEFORE UPDATE OR DELETE ON company_credential_types
      FOR EACH ROW EXECUTE FUNCTION protect_company_credential_type_retention();

      DROP TRIGGER IF EXISTS company_credential_types_no_truncate ON company_credential_types;
      CREATE TRIGGER company_credential_types_no_truncate BEFORE TRUNCATE ON company_credential_types
      FOR EACH STATEMENT EXECUTE FUNCTION protect_company_credential_type_retention();

      CREATE OR REPLACE FUNCTION protect_employee_credential_history() RETURNS trigger AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Credential history is retained and cannot be deleted' USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.company_id, NEW.employee_id, NEW.company_credential_type_id, NEW.module_switch_id,
            NEW.issued_on, NEW.expires_on, NEW.identifier_last4, NEW.replaces_credential_id, NEW.recorded_by_id,
            NEW.prior_termination_event_id)
          IS DISTINCT FROM
           (OLD.company_id, OLD.employee_id, OLD.company_credential_type_id, OLD.module_switch_id,
            OLD.issued_on, OLD.expires_on, OLD.identifier_last4, OLD.replaces_credential_id, OLD.recorded_by_id,
            OLD.prior_termination_event_id)
        THEN
          RAISE EXCEPTION 'Credential printed facts and lineage are immutable' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.client_document_id IS NOT NULL AND NEW.client_document_id IS DISTINCT FROM OLD.client_document_id THEN
          RAISE EXCEPTION 'Linked credential evidence document is immutable once attached' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.state IN ('replaced', 'inactive') AND NEW.state IS DISTINCT FROM OLD.state THEN
          RAISE EXCEPTION 'Replaced or inactive credentials cannot change state' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_credentials_history_integrity ON employee_credentials;
      CREATE TRIGGER employee_credentials_history_integrity BEFORE UPDATE OR DELETE ON employee_credentials
      FOR EACH ROW EXECUTE FUNCTION protect_employee_credential_history();

      DROP TRIGGER IF EXISTS employee_credentials_no_truncate ON employee_credentials;
      CREATE TRIGGER employee_credentials_no_truncate BEFORE TRUNCATE ON employee_credentials
      FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_credential_history();

      CREATE OR REPLACE FUNCTION validate_employee_credential_prior_termination_event() RETURNS trigger AS $$
      BEGIN
        IF NEW.prior_termination_event_id IS NOT NULL AND EXISTS (
          SELECT 1 FROM employee_status_events
          WHERE id = NEW.prior_termination_event_id
            AND employee_id = NEW.employee_id
            AND company_id = NEW.company_id
            AND event_type IS DISTINCT FROM 'terminated'
        ) THEN
          RAISE EXCEPTION 'Credential prior termination event must be a termination event' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_credentials_prior_termination_event_type ON employee_credentials;
      CREATE TRIGGER employee_credentials_prior_termination_event_type BEFORE INSERT OR UPDATE ON employee_credentials
      FOR EACH ROW EXECUTE FUNCTION validate_employee_credential_prior_termination_event();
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
    remove_index :employee_status_events, name: "idx_employee_status_events_id_employee_company", if_exists: true
    execute "DROP FUNCTION IF EXISTS validate_employee_credential_prior_termination_event()"
    execute "DROP FUNCTION IF EXISTS protect_employee_credential_history()"
    execute "DROP FUNCTION IF EXISTS protect_company_credential_type_retention()"
    execute "DROP FUNCTION IF EXISTS protect_policy_acknowledgment_append_only()"
    execute "DROP FUNCTION IF EXISTS protect_company_policy_version_immutability()"
    execute "DROP FUNCTION IF EXISTS protect_company_policy_retention()"
  end
end
