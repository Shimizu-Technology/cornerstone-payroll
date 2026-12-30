# frozen_string_literal: true

module PayrollSubmissions
  # "Regular pay rate": the choice for extra hours when an hourly person has
  # no saved job. Payroll pays such a person every hour at their own hourly
  # rate in force on the pay period's end date
  # (Employee#default_payroll_rate_on, as the importers set
  # PayrollItem#pay_rate), so this resolves exactly that rate. The client
  # sends the displayed rate for comparison. The server stores its own rate
  # and checks it again before import.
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
      rate = employee.default_payroll_rate_on(date).to_d
      unless rate.positive?
        return "#{name} has no hourly rate on file for this payday. Write the hours in the notes and ask your payroll firm to add the rate."
      end
      unless rate == rate.round(2)
        return "#{name}’s regular pay rate uses fractions of a cent. Write the extra hours in the notes instead."
      end

      nil
    end
  end
end
