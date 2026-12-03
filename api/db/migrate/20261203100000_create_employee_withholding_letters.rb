# frozen_string_literal: true

class CreateEmployeeWithholdingLetters < ActiveRecord::Migration[8.1]
  LETTERS = :employee_withholding_letters
  ELECTIONS = :employee_w4_elections
  TASKS = :employee_hr_tasks

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table LETTERS do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :agency, null: false
      t.string :letter_type, null: false
      t.date :letter_date, null: false
      t.date :received_on, null: false
      t.date :begin_on
      t.date :effective_on, null: false
      t.string :filing_status
      t.jsonb :adjustments
      t.string :outcome, null: false
      t.string :reference, null: false, limit: 60
      t.jsonb :comparison_grid
      t.bigint :corrects_letter_id
      t.datetime :created_at, null: false
      t.index %i[id company_id], unique: true
      t.index %i[id company_id employee_id], unique: true, name: :idx_withholding_letters_same_worker
      t.index %i[company_id employee_id effective_on], name: :idx_withholding_letters_timeline
      t.index %i[id company_id employee_id letter_type], unique: true, name: :idx_withholding_letters_same_kind
      t.index :corrects_letter_id, unique: true
      t.check_constraint "agency IN ('irs', 'drt') AND letter_type IN ('lock_in', 'modification', 'release')", name: :withholding_letter_kind
      t.check_constraint "received_on >= letter_date AND effective_on >= letter_date AND " \
        "((begin_on IS NULL AND letter_type = 'modification') OR (begin_on IS NOT NULL AND begin_on = effective_on))", name: :withholding_letter_dates
      t.check_constraint <<~SQL.squish, name: :withholding_letter_election_shape
        (letter_type = 'release' AND filing_status IS NULL AND adjustments IS NULL OR
          letter_type <> 'release' AND filing_status IS NOT NULL AND
          filing_status IN ('single', 'married', 'married_separate', 'head_of_household') AND
          adjustments IS NOT NULL AND jsonb_typeof(adjustments) = 'object')
        AND (outcome = 'election_appended' OR (outcome = 'current_w4_kept' AND letter_type = 'lock_in'))
        AND corrects_letter_id IS DISTINCT FROM id
      SQL
      t.check_constraint "reference ~ '^[A-Za-z0-9][A-Za-z0-9 ./_-]{0,59}$' AND " \
        "regexp_replace(reference, '[^0-9]', '', 'g') !~ '[0-9]{9}'", name: :withholding_letter_reference
    end

    add_foreign_key LETTERS, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_withholding_letters_worker, on_delete: :restrict
    add_foreign_key LETTERS, LETTERS, column: %i[corrects_letter_id company_id employee_id letter_type],
      primary_key: %i[id company_id employee_id letter_type], name: :fk_withholding_letters_correction, on_delete: :restrict
    add_column ELECTIONS, :employee_withholding_letter_id, :bigint
    add_foreign_key ELECTIONS, LETTERS, column: %i[employee_withholding_letter_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_w4_elections_withholding_letter, on_delete: :restrict, validate: false
    add_check_constraint ELECTIONS, "(source IN ('agency_lock_in', 'agency_release')) = (employee_withholding_letter_id IS NOT NULL)",
      name: :w4_elections_agency_evidence, validate: false
    remove_check_constraint TASKS, name: :employee_hr_tasks_source_type
    add_check_constraint TASKS, "source_type IN ('employee_created', 'status_event', 'policy_version', 'credential', 'withholding_letter')",
      name: :employee_hr_tasks_source_type, validate: false

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'employee_withholding_letters', NULL, NULL, false)"
    if connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
      execute "ALTER TABLE employee_withholding_letters ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE employee_withholding_letters FORCE ROW LEVEL SECURITY"
    end
    install_evidence_triggers
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Withholding letter evidence must be retained"
  end

  private

  def install_evidence_triggers
    execute <<~SQL
      CREATE OR REPLACE FUNCTION validate_w4_agency_election() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        letter employee_withholding_letters%ROWTYPE;
      BEGIN
        IF NEW.employee_withholding_letter_id IS NULL THEN RETURN NEW; END IF;
        SELECT * INTO letter FROM employee_withholding_letters
        WHERE id = NEW.employee_withholding_letter_id
          AND company_id = NEW.company_id AND employee_id = NEW.employee_id;
        IF FOUND AND (
          letter.outcome <> 'election_appended' OR
          (letter.letter_type = 'release') IS DISTINCT FROM (NEW.source = 'agency_release') OR
          NEW.receipt_method IS DISTINCT FROM 'agency_letter' OR
          NEW.received_on IS DISTINCT FROM letter.received_on OR NEW.effective_on IS DISTINCT FROM letter.effective_on
        ) THEN
          RAISE EXCEPTION 'Agency W-4 election does not match its letter' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER w4_agency_election_matches_letter BEFORE INSERT ON employee_w4_elections
        FOR EACH ROW
        EXECUTE FUNCTION validate_w4_agency_election();

      CREATE TRIGGER employee_withholding_letters_append_only BEFORE UPDATE OR DELETE ON employee_withholding_letters
        FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();
      CREATE TRIGGER employee_withholding_letters_no_truncate BEFORE TRUNCATE ON employee_withholding_letters
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();
    SQL
  end
end
