# frozen_string_literal: true

# Upload malware scanning prerequisites (design 2026-12-06 §1, gap 1). Signed
# W-4, I-9 and W-9 scans are append-only retained evidence: a trigger refuses
# every UPDATE, so their scan_status column can never move off the status
# recorded at upload. Scanner results go in this separate table instead, one
# row per upload, and the evidence row is never touched. Rows are created only
# when a real scanner starts an upload pending, so this table stays empty while
# the no-op scanner is in place.
class CreateEmployeeSignedFormUploadScans < ActiveRecord::Migration[8.1]
  TABLE = :employee_signed_form_upload_scans

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_signed_form_upload_id, null: false
      t.string :scan_status, null: false, default: "pending"
      t.timestamps

      t.index :employee_signed_form_upload_id, unique: true, name: "idx_signed_form_upload_scans_upload"
      t.index %i[scan_status updated_at], name: "idx_signed_form_upload_scans_status_updated"
      t.check_constraint "scan_status IN ('not_scanned', 'pending', 'clean', 'infected', 'error')",
        name: "signed_form_upload_scans_scan_status_check"
    end

    add_foreign_key TABLE, :employee_signed_form_uploads,
      column: %i[employee_signed_form_upload_id company_id], primary_key: %i[id company_id], on_delete: :restrict

    execute <<~SQL
      CREATE OR REPLACE FUNCTION guard_employee_signed_form_upload_scan_change() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP <> 'UPDATE' THEN
          RAISE EXCEPTION 'Signed form upload scan results must be retained' USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.id IS DISTINCT FROM OLD.id
          OR NEW.company_id IS DISTINCT FROM OLD.company_id
          OR NEW.employee_signed_form_upload_id IS DISTINCT FROM OLD.employee_signed_form_upload_id
          OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
          RAISE EXCEPTION 'Only the scan status of a signed form upload can change' USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.scan_status = 'infected' AND NEW.scan_status <> 'infected' THEN
          RAISE EXCEPTION 'An infected signed form upload stays infected' USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.scan_status = 'not_scanned' AND OLD.scan_status <> 'not_scanned' THEN
          RAISE EXCEPTION 'A scanned signed form upload cannot return to not scanned' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_signed_form_upload_scans_guard ON employee_signed_form_upload_scans;
      CREATE TRIGGER employee_signed_form_upload_scans_guard BEFORE UPDATE OR DELETE ON employee_signed_form_upload_scans
        FOR EACH ROW EXECUTE FUNCTION guard_employee_signed_form_upload_scan_change();

      DROP TRIGGER IF EXISTS employee_signed_form_upload_scans_no_truncate ON employee_signed_form_upload_scans;
      CREATE TRIGGER employee_signed_form_upload_scans_no_truncate BEFORE TRUNCATE ON employee_signed_form_upload_scans
        FOR EACH STATEMENT EXECUTE FUNCTION guard_employee_signed_form_upload_scan_change();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # Under forced RLS the check below would otherwise see no rows and drop
    # recorded results. With row_security off it sees them all or errors.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    # Dropping the table would erase recorded scanner results.
    if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration, "Signed form upload scan results exist; roll forward instead."
    end
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS guard_employee_signed_form_upload_scan_change()"
  end
end
