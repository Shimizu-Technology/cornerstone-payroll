# frozen_string_literal: true

# M4.5 p2.01 (C-01): additive, nullable columns for firm operational run
# deadlines and cycle-deduped reminders. CompanyPaySchedule's locked 7-day
# payroll_cutoff_days_before is untouched; these offsets only apply while a
# company has payroll.firm_ops turned on.
#   company_pay_schedules: "Files due" and "Approve by" offsets in calendar
#     days before payday (nil means the default of 4 and 2).
#   payroll_submission_periods: per-period manual deadline overrides.
#   payroll_reminder_logs: the reminder's pay cycle and the payday it was sent
#     for, kept even if the pay period's payday is edited later.
class AddFirmOpsRunDeadlinesAndReminderCycles < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :company_pay_schedules, :client_files_due_days_before_payday, :integer
    add_column :company_pay_schedules, :client_approval_due_days_before_payday, :integer
    add_check_constraint :company_pay_schedules,
      "client_files_due_days_before_payday IS NULL OR client_files_due_days_before_payday BETWEEN 0 AND 31",
      name: "company_pay_schedules_files_due_offset_check"
    add_check_constraint :company_pay_schedules,
      "client_approval_due_days_before_payday IS NULL OR client_approval_due_days_before_payday BETWEEN 0 AND 31",
      name: "company_pay_schedules_approval_due_offset_check"
    add_check_constraint :company_pay_schedules,
      "client_files_due_days_before_payday IS NULL OR client_approval_due_days_before_payday IS NULL " \
      "OR client_files_due_days_before_payday >= client_approval_due_days_before_payday",
      name: "company_pay_schedules_deadline_offsets_ordered"

    add_column :payroll_submission_periods, :files_due_on, :date
    add_column :payroll_submission_periods, :approval_due_on, :date
    add_check_constraint :payroll_submission_periods,
      "(files_due_on IS NULL OR (files_due_on >= end_date AND (pay_date IS NULL OR files_due_on <= pay_date))) " \
      "AND (approval_due_on IS NULL OR (approval_due_on >= end_date AND (pay_date IS NULL OR approval_due_on <= pay_date))) " \
      "AND (files_due_on IS NULL OR approval_due_on IS NULL OR files_due_on <= approval_due_on)",
      name: "payroll_submission_periods_deadlines_ordered"

    add_column :payroll_reminder_logs, :cycle_start_date, :date
    add_column :payroll_reminder_logs, :cycle_end_date, :date
    add_column :payroll_reminder_logs, :scheduled_pay_date, :date
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_column :payroll_reminder_logs, :scheduled_pay_date
    remove_column :payroll_reminder_logs, :cycle_end_date
    remove_column :payroll_reminder_logs, :cycle_start_date

    remove_check_constraint :payroll_submission_periods, name: "payroll_submission_periods_deadlines_ordered"
    remove_column :payroll_submission_periods, :approval_due_on
    remove_column :payroll_submission_periods, :files_due_on

    remove_check_constraint :company_pay_schedules, name: "company_pay_schedules_deadline_offsets_ordered"
    remove_check_constraint :company_pay_schedules, name: "company_pay_schedules_approval_due_offset_check"
    remove_check_constraint :company_pay_schedules, name: "company_pay_schedules_files_due_offset_check"
    remove_column :company_pay_schedules, :client_approval_due_days_before_payday
    remove_column :company_pay_schedules, :client_files_due_days_before_payday
  end
end
