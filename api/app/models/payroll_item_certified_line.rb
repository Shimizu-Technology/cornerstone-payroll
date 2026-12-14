# frozen_string_literal: true

# One frozen line of certified pay on a paycheck (docs/certified-payroll/
# CALCULATION_DESIGN.md §3.1): a certified time entry resolved against the
# setup in force on its work date, with the cents allocated to it. Written only
# by CertifiedPayroll::Lines.sync! inside PayrollItem#calculate!; a database
# trigger refuses any change once the run is approved or committed.
class PayrollItemCertifiedLine < ApplicationRecord
  belongs_to :company
  belongs_to :pay_period
  belongs_to :payroll_item
  belongs_to :employee
  belongs_to :company_module_switch
  belongs_to :time_entry, class_name: "CertifiedPayrollTimeEntry"
  belongs_to :project, class_name: "CertifiedPayrollProject", optional: true
  belongs_to :classification, class_name: "CertifiedPayrollClassification", optional: true
  belongs_to :employee_wage_rate, optional: true

  scope :in_line_order, -> { order(:line_index) }
end
