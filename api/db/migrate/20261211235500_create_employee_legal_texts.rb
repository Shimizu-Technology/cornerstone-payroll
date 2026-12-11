# frozen_string_literal: true

# Admin-edited wording for the Employee App Terms, the Privacy Notice and the
# two electronic-delivery consents. A draft can be edited or deleted and gets
# its version number when published; once published, a row is a legal record
# and never changes. Publishing also writes the matching
# employee_terms_versions or delivery_disclosures row, so the existing
# acceptance flows read the new version unchanged.
class CreateEmployeeLegalTexts < ActiveRecord::Migration[8.1]
  def up
    create_table :employee_legal_texts do |t|
      t.string :kind, null: false, limit: 30
      t.integer :version_number
      t.string :status, null: false, default: "draft", limit: 20
      t.string :title, null: false, limit: 200
      t.text :body, null: false
      t.string :review_status, null: false, default: "pending", limit: 20
      t.text :review_notes
      t.datetime :effective_at
      t.datetime :published_at
      t.references :created_by, foreign_key: { to_table: :users }, index: false
      t.references :updated_by, foreign_key: { to_table: :users }, index: false
      t.references :published_by, foreign_key: { to_table: :users }, index: false
      t.timestamps null: false

      t.index %i[kind version_number], unique: true, name: "idx_employee_legal_texts_kind_version"
      t.index %i[kind status effective_at id], name: "idx_employee_legal_texts_current"
      t.index :kind, unique: true, where: "status = 'draft'", name: "idx_employee_legal_texts_one_draft"
      t.check_constraint "kind IN ('terms', 'privacy', 'pay_statements', 'w2gu')", name: "employee_legal_texts_kind_check"
      t.check_constraint "status IN ('draft', 'published')", name: "employee_legal_texts_status_check"
      t.check_constraint "review_status IN ('pending', 'approved')", name: "employee_legal_texts_review_status_check"
      t.check_constraint "version_number > 0", name: "employee_legal_texts_version_positive"
      t.check_constraint "status = 'draft' OR (version_number IS NOT NULL AND effective_at IS NOT NULL AND published_at IS NOT NULL)",
        name: "employee_legal_texts_published_dates"
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_published_employee_legal_text_mutation() RETURNS trigger AS $$
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          IF EXISTS (SELECT 1 FROM employee_legal_texts WHERE status = 'published') THEN
            RAISE EXCEPTION 'published employee_legal_texts rows are immutable; they cannot be truncated'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NULL;
        END IF;
        IF OLD.status = 'published' THEN
          RAISE EXCEPTION 'published employee_legal_texts rows are immutable; create a new version instead'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_legal_texts_immutable ON employee_legal_texts;
      CREATE TRIGGER employee_legal_texts_immutable
      BEFORE UPDATE OR DELETE ON employee_legal_texts
      FOR EACH ROW
      EXECUTE FUNCTION prevent_published_employee_legal_text_mutation();

      DROP TRIGGER IF EXISTS employee_legal_texts_no_truncate ON employee_legal_texts;
      CREATE TRIGGER employee_legal_texts_no_truncate
      BEFORE TRUNCATE ON employee_legal_texts
      FOR EACH STATEMENT
      EXECUTE FUNCTION prevent_published_employee_legal_text_mutation();
    SQL
  end

  def down
    drop_table :employee_legal_texts
    execute "DROP FUNCTION IF EXISTS prevent_published_employee_legal_text_mutation()"
  end
end
