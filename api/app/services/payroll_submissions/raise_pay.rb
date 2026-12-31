# frozen_string_literal: true

module PayrollSubmissions
  # What a person is paid, as the Raises list shows it on both sides: the
  # amount payroll uses (Employee#default_payroll_rate_on) and what it is for.
  module RaisePay
    HOURLY = "hourly"
    SALARY = "salary"
    PERS = %w[hour year payday flat_fee].freeze

    module_function

    # nil when there's no one amount to raise: pay set each payday, or none on file.
    def now(employee, date = PayrollBusinessClock.today)
      compensation = employee.payroll_compensation_on(date)
      return if compensation.variable_salary?

      amount = employee.default_payroll_rate_on(date, compensation: compensation).to_d
      return unless amount.positive?

      { amount: format("%.2f", amount.round(2)), unit: unit(compensation), per: per(compensation) }
    end

    # A client's row says hourly or salary; anyone not paid by the hour is "salary".
    def unit(compensation) = compensation.hourly_pay_basis? ? HOURLY : SALARY

    def per(compensation)
      return "hour" if compensation.hourly_pay_basis?
      return "flat_fee" if compensation.employment_type == "contractor"

      compensation.salary_type == "per_period" ? "payday" : "year"
    end

    # How someone is paid, to say a raise no longer fits it.
    def paid_words(per)
      { "hour" => "by the hour", "year" => "a yearly salary", "payday" => "a set amount each payday", "flat_fee" => "a flat fee" }.fetch(per.to_s)
    end

    # "$16.50 an hour": the one way both sides word an amount.
    def words(amount, per)
      after = { "hour" => " an hour", "year" => " a year", "payday" => " each payday", "flat_fee" => " flat fee" }.fetch(per.to_s, "")
      "$#{ActiveSupport::NumberHelper.number_to_delimited(format('%.2f', amount.to_d))}#{after}"
    end
  end
end
