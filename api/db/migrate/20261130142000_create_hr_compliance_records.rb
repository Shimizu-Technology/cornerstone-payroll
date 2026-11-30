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
  end

  private

  def tenant_key(table, parent, column, name)
    add_foreign_key table, parent, column: [ column, :company_id ], primary_key: %i[id company_id],
      on_delete: :restrict, name: name
  end
end
