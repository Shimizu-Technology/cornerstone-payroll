# frozen_string_literal: true

module CertifiedPayroll
  # The certified hours still on a company's open payrolls, for the staff
  # recovery controls (docs/certified-payroll/CALCULATION_DESIGN.md §5.6):
  # one row per worker and payroll, with whether the paycheck is missing,
  # ordinary, or paid from certified hours (and so needs Reset). Read only;
  # works with the switch on or off.
  module Recovery
    module_function

    def rows(company)
      entries = CertifiedPayrollTimeEntry.where(company_id: company.id)
        .joins(:pay_period).merge(PayPeriod.where(status: TimeEntries::OPEN_STATUSES, committed_at: nil))
        .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
        .group(:pay_period_id, :employee_id).sum(:hours_worked)
      return [] if entries.empty?

      periods = PayPeriod.where(company_id: company.id, id: entries.keys.map(&:first)).index_by(&:id)
      employees = Employee.where(company_id: company.id, id: entries.keys.map(&:last)).index_by(&:id)
      items = PayrollItem.where(company_id: company.id, pay_period_id: periods.keys, employee_id: employees.keys)
        .index_by { |item| [ item.pay_period_id, item.employee_id ] }

      entries.map do |(period_id, employee_id), hours|
        period = periods.fetch(period_id)
        item = items[[ period_id, employee_id ]]
        {
          pay_period_id: period_id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601, status: period.status,
          employee_id: employee_id, name: employees[employee_id]&.full_name || "Employee #{employee_id}",
          hours: hours.to_d.to_s("F"), payroll_item_id: item&.id,
          paycheck: paycheck_state(item)
        }
      end.sort_by { |row| [ row[:start_date], row[:pay_period_id], row[:name] ] }
    end

    def paycheck_state(item)
      return "none" unless item

      item.certified_calculated_at.present? ? "certified" : "ordinary"
    end
  end
end
