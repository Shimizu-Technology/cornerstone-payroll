# frozen_string_literal: true

class CreateHrComplianceRecords < ActiveRecord::Migration[8.1]
  TABLES = %i[employee_i9_records new_hire_report_submissions new_hire_report_submission_items].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :employee_i9_records do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_id, null: false
      t.bigint :employment_event_id
      t.date :employment_span_start
      t.date :first_work_day
      t.boolean :expected_short_employment, null: false, default: false
      t.string :form_choice
      t.date :section1_completed_on
      t.string :section1_completed_by_name
      t.date :section2_completed_on
      t.string :section2_completed_by_name
      t.date :reverification_due_on
      t.date :reverified_on
      t.bigint :prior_i9_record_id
      t.date :supplement_b_completed_on
      t.string :paper_location
      t.text :note
      t.timestamps
      t.index %i[id company_id], unique: true
      t.index %i[company_id employee_id employment_event_id], unique: true, nulls_not_distinct: true,
        name: "idx_employee_i9_records_span"
      t.check_constraint "form_choice IN ('new_form', 'supplement_b')", name: "employee_i9_records_form_choice"
      t.check_constraint "form_choice IS DISTINCT FROM 'supplement_b' OR prior_i9_record_id IS NOT NULL",
        name: "employee_i9_records_supplement_prior"
    end
    tenant_key :employee_i9_records, :employees, :employee_id, "fk_i9_employee"
    tenant_key :employee_i9_records, :employee_status_events, :employment_event_id, "fk_i9_employment_event"
    tenant_key :employee_i9_records, :employee_i9_records, :prior_i9_record_id, "fk_i9_prior"

    create_table :new_hire_report_submissions do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.date :submitted_on, null: false
      t.string :channel, null: false
      t.string :submitted_by_name, null: false
      t.string :reference
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps
      t.index %i[id company_id], unique: true
      t.check_constraint "channel IN ('mail', 'fax', 'electronic', 'other')", name: "new_hire_report_submissions_channel"
    end

    create_table :new_hire_report_submission_items do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :new_hire_report_submission_id
      t.bigint :employee_hr_task_id, null: false
      t.bigint :employment_event_id
      t.date :first_work_day, null: false
      t.date :first_compensated_on, null: false
      t.string :result
      t.timestamps
      t.index %i[company_id employee_hr_task_id]
      t.index %i[company_id new_hire_report_submission_id employee_hr_task_id], unique: true,
        nulls_not_distinct: true, name: "idx_csed_item_once_per_submission"
      t.check_constraint "result IN ('submitted', 'accepted', 'rejected', 'resubmit')", name: "csed_submission_items_result"
      t.check_constraint "(result IS NULL) = (new_hire_report_submission_id IS NULL)", name: "csed_submission_items_evidence"
    end
    tenant_key :new_hire_report_submission_items, :new_hire_report_submissions, :new_hire_report_submission_id, "fk_csed_item_submission"
    tenant_key :new_hire_report_submission_items, :employee_hr_tasks, :employee_hr_task_id, "fk_csed_item_task"
    tenant_key :new_hire_report_submission_items, :employee_status_events, :employment_event_id, "fk_csed_item_employment_event"

    install_integrity_guards!
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_hr_tasks'::regclass")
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
    execute "DROP FUNCTION prevent_new_hire_report_submission_mutation()"
    execute "DROP FUNCTION guard_new_hire_report_item_evidence()"
    execute "DROP FUNCTION guard_completed_paper_i9_identity()"
  end

  private

  def install_integrity_guards!
    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_new_hire_report_submission_mutation()
      RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'Guam new-hire report submissions are immutable';
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS new_hire_report_submissions_immutable ON new_hire_report_submissions;
      CREATE TRIGGER new_hire_report_submissions_immutable
      BEFORE UPDATE OR DELETE ON new_hire_report_submissions
      FOR EACH ROW EXECUTE FUNCTION prevent_new_hire_report_submission_mutation();

      DROP TRIGGER IF EXISTS new_hire_report_submissions_no_truncate ON new_hire_report_submissions;
      CREATE TRIGGER new_hire_report_submissions_no_truncate
      BEFORE TRUNCATE ON new_hire_report_submissions
      FOR EACH STATEMENT EXECUTE FUNCTION prevent_new_hire_report_submission_mutation();

      CREATE OR REPLACE FUNCTION guard_new_hire_report_item_evidence()
      RETURNS trigger AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Guam new-hire report items cannot be deleted';
        END IF;

        IF TG_OP = 'INSERT' THEN
          IF NEW.result IS NOT NULL AND NEW.result <> 'submitted' THEN
            RAISE EXCEPTION 'A Guam new-hire report item must be submitted before recording an outcome';
          END IF;
          RETURN NEW;
        END IF;

        IF OLD.result IS NULL THEN
          IF NEW.result IS NOT NULL AND NEW.result <> 'submitted' THEN
            RAISE EXCEPTION 'A Guam new-hire report item must be submitted before recording an outcome';
          END IF;
          RETURN NEW;
        END IF;

        IF (NEW.id, NEW.company_id, NEW.employee_hr_task_id, NEW.employment_event_id,
            NEW.new_hire_report_submission_id, NEW.first_work_day, NEW.first_compensated_on, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.employee_hr_task_id, OLD.employment_event_id,
            OLD.new_hire_report_submission_id, OLD.first_work_day, OLD.first_compensated_on, OLD.created_at) THEN
          RAISE EXCEPTION 'Submitted Guam new-hire report evidence is immutable';
        END IF;
        IF NEW.result IS DISTINCT FROM OLD.result AND
           (OLD.result <> 'submitted' OR NEW.result IS NULL OR NEW.result NOT IN ('accepted', 'rejected', 'resubmit')) THEN
          RAISE EXCEPTION 'A Guam new-hire report outcome can only be recorded once';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS new_hire_report_items_guard_evidence ON new_hire_report_submission_items;
      CREATE TRIGGER new_hire_report_items_guard_evidence
      BEFORE INSERT OR UPDATE OR DELETE ON new_hire_report_submission_items
      FOR EACH ROW EXECUTE FUNCTION guard_new_hire_report_item_evidence();

      DROP TRIGGER IF EXISTS new_hire_report_items_no_truncate ON new_hire_report_submission_items;
      CREATE TRIGGER new_hire_report_items_no_truncate
      BEFORE TRUNCATE ON new_hire_report_submission_items
      FOR EACH STATEMENT EXECUTE FUNCTION guard_new_hire_report_item_evidence();

      CREATE OR REPLACE FUNCTION guard_completed_paper_i9_identity()
      RETURNS trigger AS $$
      BEGIN
        IF COALESCE(OLD.section1_completed_on, OLD.section2_completed_on, OLD.supplement_b_completed_on, OLD.reverified_on) IS NOT NULL
           AND (NEW.id, NEW.company_id, NEW.employee_id, NEW.employment_event_id, NEW.prior_i9_record_id, NEW.form_choice)
             IS DISTINCT FROM
               (OLD.id, OLD.company_id, OLD.employee_id, OLD.employment_event_id, OLD.prior_i9_record_id, OLD.form_choice) THEN
          RAISE EXCEPTION 'Completed paper I-9 identity cannot change';
        END IF;
        IF (OLD.section1_completed_on IS NOT NULL AND NEW.section1_completed_on IS NULL)
           OR (OLD.section2_completed_on IS NOT NULL AND NEW.section2_completed_on IS NULL)
           OR (OLD.supplement_b_completed_on IS NOT NULL AND NEW.supplement_b_completed_on IS NULL)
           OR (OLD.reverified_on IS NOT NULL AND NEW.reverified_on IS NULL) THEN
          RAISE EXCEPTION 'Recorded paper I-9 completion cannot be cleared';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS employee_i9_records_guard_completed_identity ON employee_i9_records;
      CREATE TRIGGER employee_i9_records_guard_completed_identity
      BEFORE UPDATE ON employee_i9_records
      FOR EACH ROW EXECUTE FUNCTION guard_completed_paper_i9_identity();
    SQL
  end

  def tenant_key(table, parent, column, name)
    add_foreign_key table, parent, column: [ column, :company_id ], primary_key: %i[id company_id],
      on_delete: :restrict, name: name
  end
end
