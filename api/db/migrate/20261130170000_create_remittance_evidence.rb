# frozen_string_literal: true

class CreateRemittanceEvidence < ActiveRecord::Migration[8.1]
  TABLES = %i[remittance_settlements remittance_settlement_applications wage_delivery_attestations].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_settlements
    create_applications
    create_attestations
    protect_evidence_history

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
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
    execute "DROP FUNCTION IF EXISTS protect_remittance_evidence_history()"
    execute "DROP FUNCTION IF EXISTS protect_remittance_application_history()"
  end

  private

  def protect_evidence_history
    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_remittance_evidence_history() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP <> 'UPDATE' THEN
          RAISE EXCEPTION 'Remittance and wage delivery evidence must be retained' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.superseded_by_id IS NOT NULL OR NEW.superseded_by_id IS NULL OR NEW.superseded_by_id = OLD.id
          OR (to_jsonb(NEW) - ARRAY['superseded_by_id', 'updated_at'])
            IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['superseded_by_id', 'updated_at'])
        THEN
          RAISE EXCEPTION 'Evidence can only be superseded once' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;
    SQL

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_remittance_application_history() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP <> 'UPDATE' THEN
          RAISE EXCEPTION 'Remittance applications must be retained' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.state <> 'active' OR NEW.state <> 'released'
          OR (to_jsonb(NEW) - ARRAY['state', 'released_reason', 'released_at', 'released_by_id', 'updated_at'])
            IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['state', 'released_reason', 'released_at', 'released_by_id', 'updated_at'])
        THEN
          RAISE EXCEPTION 'An application can only be released once' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER remittance_settlements_supersede_only BEFORE UPDATE OR DELETE ON remittance_settlements
      FOR EACH ROW EXECUTE FUNCTION protect_remittance_evidence_history();
      CREATE TRIGGER remittance_settlements_no_truncate BEFORE TRUNCATE ON remittance_settlements
      FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_evidence_history();
      CREATE TRIGGER wage_delivery_attestations_supersede_only BEFORE UPDATE OR DELETE ON wage_delivery_attestations
      FOR EACH ROW EXECUTE FUNCTION protect_remittance_evidence_history();
      CREATE TRIGGER wage_delivery_attestations_no_truncate BEFORE TRUNCATE ON wage_delivery_attestations
      FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_evidence_history();
      CREATE TRIGGER remittance_applications_release_only BEFORE UPDATE OR DELETE ON remittance_settlement_applications
      FOR EACH ROW EXECUTE FUNCTION protect_remittance_application_history();
      CREATE TRIGGER remittance_applications_no_truncate BEFORE TRUNCATE ON remittance_settlement_applications
      FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_application_history();
    SQL
  end

  def create_settlements
    create_table :remittance_settlements do |t|
      company_reference(t)
      t.string :authority, null: false
      t.string :payer, null: false
      t.string :payer_name, null: false
      t.decimal :amount, precision: 14, scale: 2, null: false
      t.date :settled_on, null: false
      t.string :method, null: false
      t.string :reference, null: false
      t.bigint :instrument_check_id
      t.bigint :issued_reservation_id
      t.string :evidence_kind, null: false
      t.references :verified_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.date :verified_on
      t.string :verification_source
      t.references :date_attested_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.jsonb :intended_allocation, null: false
      t.string :idempotency_key, null: false
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :module_switch_id
      t.bigint :superseded_by_id
      t.string :review_message
      t.datetime :withdrawn_at
      t.string :withdrawal_reason
      t.string :request_fingerprint
      t.datetime :returned_at
      t.text :note
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id idempotency_key], unique: true
      t.index %i[company_id superseded_by_id], unique: true, where: "superseded_by_id IS NOT NULL"
      t.index :instrument_check_id
      t.index :intended_allocation, using: :gin
      t.index %i[company_id issued_reservation_id], where: "superseded_by_id IS NULL"
      t.check_constraint "module_switch_id IS NOT NULL OR returned_at IS NOT NULL", name: "remittance_activation_required"
      t.check_constraint "amount > 0 AND jsonb_typeof(intended_allocation) = 'array'", name: "remittance_proof_shape"
      t.check_constraint "payer IN ('cornerstone', 'client', 'other')", name: "remittance_payer"
      t.check_constraint "method IN ('check', 'client_paper_check', 'ach', 'eftps', 'wire', 'card', 'cash', 'other')", name: "remittance_method"
      t.check_constraint <<~SQL.squish, name: "remittance_evidence_kind"
        evidence_kind IN ('electronic_confirmation', 'reference_only', 'independently_verified')
        AND (evidence_kind <> 'independently_verified'
          OR (verified_by_id IS NOT NULL AND verified_on IS NOT NULL AND verification_source IS NOT NULL))
      SQL
    end
    tenant_fk(:remittance_settlements, :non_employee_checks, :instrument_check_id)
    tenant_fk(:remittance_settlements, :non_employee_checks, :issued_reservation_id)
    tenant_fk(:remittance_settlements, :company_module_switches, :module_switch_id)
    tenant_fk(:remittance_settlements, :remittance_settlements, :superseded_by_id)
  end

  def create_applications
    create_table :remittance_settlement_applications do |t|
      company_reference(t)
      t.bigint :settlement_id, null: false
      t.bigint :non_employee_check_id, null: false
      t.decimal :amount, precision: 14, scale: 2, null: false
      t.string :state, null: false, default: "active"
      t.string :released_reason
      t.datetime :released_at
      t.references :released_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[company_id settlement_id]
      t.index :non_employee_check_id
      t.index %i[settlement_id non_employee_check_id], unique: true, where: "state = 'active'",
        name: "idx_active_remittance_applications"
      t.check_constraint "amount > 0", name: "remittance_application_positive"
      t.check_constraint <<~SQL.squish, name: "remittance_application_release"
        (state = 'active' AND released_reason IS NULL AND released_at IS NULL AND released_by_id IS NULL)
        OR (state = 'released' AND released_reason IS NOT NULL
          AND released_reason IN ('bookkeeping_reallocation', 'payment_returned')
          AND released_at IS NOT NULL AND released_by_id IS NOT NULL)
      SQL
    end
    tenant_fk(:remittance_settlement_applications, :remittance_settlements, :settlement_id)
    tenant_fk(:remittance_settlement_applications, :non_employee_checks, :non_employee_check_id)
  end

  def create_attestations
    create_table :wage_delivery_attestations do |t|
      company_reference(t)
      t.bigint :pay_period_id, null: false
      t.date :delivered_on, null: false
      t.string :basis, null: false
      t.text :note
      t.references :attested_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :module_switch_id, null: false
      t.bigint :superseded_by_id
      t.timestamps

      t.index %i[id company_id], unique: true
      t.index %i[company_id pay_period_id], unique: true, where: "superseded_by_id IS NULL",
        name: "idx_current_wage_delivery_attestations"
      t.index %i[company_id pay_period_id]
      t.check_constraint "basis IN ('signed_receipts', 'client_confirmation', 'bank_statement', 'other')", name: "wage_delivery_basis"
    end
    tenant_fk(:wage_delivery_attestations, :pay_periods, :pay_period_id)
    tenant_fk(:wage_delivery_attestations, :company_module_switches, :module_switch_id)
    tenant_fk(:wage_delivery_attestations, :wage_delivery_attestations, :superseded_by_id, deferrable: :deferred)
  end

  def company_reference(table)
    table.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
  end

  def tenant_fk(from, to, column, **options)
    add_foreign_key from, to, column: [ column, :company_id ], primary_key: %i[id company_id], **options
  end
end
