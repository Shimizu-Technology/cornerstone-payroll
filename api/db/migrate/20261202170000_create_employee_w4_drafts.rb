# frozen_string_literal: true

class CreateEmployeeW4Drafts < ActiveRecord::Migration[8.1]
  TABLE = :employee_w4_drafts
  LINK_FK = :fk_w4_drafts_employee_link

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table TABLE do |t|
      t.references :company, null: false, index: false
      t.bigint :employee_id, null: false
      t.references :employee_account_link, null: false, index: { unique: true }
      t.references :user, null: false
      t.integer :form_year, null: false
      t.jsonb :entries, null: false, default: {}
      t.string :ssn_last4
      t.string :ssn_fingerprint
      t.integer :ssn_fingerprint_key_version
      t.datetime :ssn_checked_at
      t.jsonb :visited_steps, null: false, default: {}
      t.string :confirmation_session_sha256
      t.datetime :expires_at, null: false
      t.timestamps
      t.index %i[id company_id], unique: true
      t.index %i[company_id employee_id]
      t.index :expires_at
      t.check_constraint <<~SQL.squish, name: :w4_draft_masked_entries_check
        jsonb_typeof(entries) = 'object' AND jsonb_typeof(visited_steps) = 'object'
        AND NOT entries ?| ARRAY['ssn', 'ssn_encrypted', 'ssn_last4', 'ssn_fingerprint', 'ssn_fingerprint_key_version', 'tin', 'tin_encrypted']
        AND (num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 0 OR
          (num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 4 AND
            ssn_last4 ~ '^[0-9]{4}$' AND ssn_fingerprint ~ '^[0-9a-f]{64}$' AND ssn_fingerprint_key_version > 0))
        AND (confirmation_session_sha256 IS NULL OR confirmation_session_sha256 ~ '^[0-9a-f]{64}$')
      SQL
    end

    add_foreign_key TABLE, :employee_account_links, column: %i[employee_account_link_id employee_id company_id],
      primary_key: %i[id employee_id company_id], name: LINK_FK, on_delete: :cascade, validate: false
    add_foreign_key TABLE, :users, name: :fk_w4_drafts_user, on_delete: :cascade, validate: false

    install_policy
    install_link_cleanup
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "DROP TRIGGER employee_account_links_discard_w4_draft ON employee_account_links"
    execute "DROP FUNCTION discard_ended_employee_w4_draft()"
    drop_table TABLE
  end

  private

  def install_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'employee_w4_drafts', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE employee_w4_drafts ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE employee_w4_drafts FORCE ROW LEVEL SECURITY"
  end

  def install_link_cleanup
    execute <<~SQL
      CREATE OR REPLACE FUNCTION discard_ended_employee_w4_draft() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF OLD.status = 'active' AND (NEW.status <> 'active' OR OLD.user_id IS DISTINCT FROM NEW.user_id) THEN
          DELETE FROM employee_w4_drafts
          WHERE employee_account_link_id = OLD.id AND company_id = OLD.company_id;
        END IF;
        RETURN NEW;
      END;
      $$;
    SQL
    execute <<~SQL
      CREATE TRIGGER employee_account_links_discard_w4_draft
        AFTER UPDATE OF status, user_id ON employee_account_links
        FOR EACH ROW
        EXECUTE FUNCTION discard_ended_employee_w4_draft();
    SQL
  end
end
