# frozen_string_literal: true

# One line of certified hours input (docs/certified-payroll/BUILD_PLAN.md
# CP-1.1, SPEC.md §4.2 item 6): an employee's hours on one local work date, on
# a project (none for private or shop work) as a classification, in its order
# that day. Overtime is derived from these rows in CP-1.3b, never entered.
# Written only through CertifiedPayroll::TimeEntries, which replaces one
# employee's entries for one pay period at a time. A database trigger
# (CertifiedPayrollGuards) refuses any change while the pay period is approved,
# committed or voided.
class CertifiedPayrollTimeEntry < ApplicationRecord
  SOURCE_TYPES = %w[native_timekeeping foreman_sheet manual_entry csv_import external_time_tracking].freeze
  MAX_SEQUENCE = 99
  MAX_HOURS = 24

  belongs_to :company
  belongs_to :pay_period
  belongs_to :employee
  belongs_to :project, class_name: "CertifiedPayrollProject", optional: true
  belongs_to :classification, class_name: "CertifiedPayrollClassification", optional: true
  belongs_to :entered_by, class_name: "User", foreign_key: :entered_by_user_id

  validates :work_date, :workweek_started_on, presence: true
  validates :sequence_in_day, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: MAX_SEQUENCE }
  validates :hours_worked, numericality: { greater_than: 0, less_than_or_equal_to: MAX_HOURS }
  validates :source_type, inclusion: { in: SOURCE_TYPES }
  validates :classification, presence: { message: "is required for hours on a project" }, if: :project_id?

  # SPEC §4.2: the order that drives overtime attribution, the same for manual and CSV entries.
  scope :in_day_order, -> {
    order(:work_date, Arel.sql("started_at ASC NULLS LAST"), :sequence_in_day, :pay_period_id, :id)
  }

  def covered?
    project_id.present?
  end
end
