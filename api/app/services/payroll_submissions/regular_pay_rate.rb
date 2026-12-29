# frozen_string_literal: true

module PayrollSubmissions
  # "Regular pay rate": the choice for extra hours when an hourly person has
  # no saved job. Payroll pays such a person every hour at their own hourly
  # rate in force on the pay period's end date
  # (Employee#default_payroll_rate_on, as the importers set
  # PayrollItem#pay_rate), so this resolves exactly that rate. The client
  # never sends a rate: a change row stores rate_source "regular" and the
  # rate it was checked against, and every later step resolves it again.
  #
  # Anyone with a saved job keeps choosing a saved job: this is offered only
  # while the person has none on that date.
  module RegularPayRate
    SOURCE = "regular"
    LABEL = "Regular pay rate"

    # Stands where an EmployeeWageRate stands; it has no row, so no id.
    Rate = Struct.new(:rate) do
      def id = nil
      def label = LABEL
      def is_primary = true
      def active = true
      def active? = true
    end

    module_function

    def regular?(row)
      row = row.to_h
      (row["rate_source"] || row[:rate_source]).to_s == SOURCE
    end

    # The rate payroll uses for the person on the date, or nil when there is
    # none to use (see refusal for why).
    def for(employee, date)
      return nil unless employee && refusal(employee, date).nil?

      Rate.new(employee.default_payroll_rate_on(date).to_d)
    end

    # Hours from the client that go on top of a SAVED paycheck (the person is
    # in neither file) are paid at that paycheck's one rate. nil when that is
    # the regular pay rate; otherwise why not and what to do. Read before the
    # import rewrites anything, so staff's own rate and job lines are seen.
    def saved_paycheck_refusal(item, employee, rate)
      return nil unless item&.persisted? && rate

      name = employee.full_name
      job_hours = Array(item.wage_rate_hours).sum do |entry|
        entry.to_h.stringify_keys.values_at("regular_hours", "overtime_hours").sum(&:to_d)
      end
      if job_hours.nonzero?
        return "#{name}'s saved paycheck has hours on job lines, so these hours can't be added at the regular pay rate. " \
          "Enter them on the worksheet by hand, or decline with a reason."
      end
      hours = item.hours_worked.to_d + item.overtime_hours.to_d
      return nil if hours.zero? || item.pay_rate.to_d == rate.rate

      "#{name}'s saved paycheck pays #{format('%.2f', hours)} hours at $#{format('%.2f', item.pay_rate.to_d)}, " \
        "not the regular pay rate of $#{format('%.2f', rate.rate)}. Change the rate on the worksheet, or enter these hours " \
        "there by hand, then preview again. Nothing was changed."
    end

    # nil when the regular pay rate can be used; otherwise a plain sentence
    # saying why not and what to do.
    def refusal(employee, date)
      name = employee.full_name
      return "#{name} is not active. Choose an active employee for extra hours." unless employee.active?

      compensation = employee.payroll_compensation_on(date)
      unless compensation.hourly_pay_basis?
        return "#{name} is paid a flat fee, not by the hour. Write what to pay in the notes instead." if compensation.employment_type == "contractor"

        return "#{name} is paid a salary, not by the hour. Write what to pay in the notes instead."
      end
      return "#{name} has a saved job. Choose the job these hours were worked in." if employee.wage_rates_on(date).any?
      unless employee.default_payroll_rate_on(date, compensation: compensation).to_d.positive?
        return "#{name} has no hourly rate on file for this payday. Write the hours in the notes and ask your payroll firm to add the rate."
      end

      nil
    end
  end
end
