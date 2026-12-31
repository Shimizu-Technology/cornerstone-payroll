# frozen_string_literal: true

module PayrollSubmissions
  # The hourly rate that pays a person's vacation or other paid time off: their
  # regular rate for the pay period. When their jobs pay different rates and
  # none is clearly the regular one, nothing is selected and staff choose.
  module PaidLeaveRate
    # selected: the option to start on, or nil when staff must choose.
    # error: why these hours can't be added here, and what to do instead.
    Result = Struct.new(:options, :selected, :source, :error, keyword_init: true) do
      def find(id)
        options.find { |option| option[:id].to_s == id.to_s }
      end
    end

    module_function

    def for(employee, pay_period)
      date = pay_period.end_date
      return refused(not_hourly(employee, date)) if not_hourly(employee, date)

      rates = employee.wage_rates_on(date).select { |rate| rate.rate.to_d.positive? }
      return without_jobs(employee, date) if rates.empty?

      usable = rates.select { |rate| rate.rate == rate.rate.round(2) }
      return refused(fractional_cents(employee)) if usable.empty?

      selected, source = regular_job(employee, pay_period, rates)
      selected = nil unless usable.include?(selected)
      Result.new(options: usable.map { |rate| option(rate) }, selected: selected && option(selected), source: (source if selected))
    end

    # Salaried and 1099 people are paid nothing extra for time off here.
    # nil when the person is paid by the hour.
    def not_hourly(employee, date)
      basis = employee.payroll_compensation_on(date)
      name = employee.full_name
      if basis.employment_type == "contractor"
        "#{name} is a 1099 contractor, so paid time off can’t be added to their pay. If something is owed, enter it in the payroll worksheet."
      elsif !basis.hourly_pay_basis?
        "#{name} is paid a salary, so no hours are added for time off. If their pay should change, change it in the payroll worksheet."
      end
    end

    def option(rate)
      { id: rate.id, label: rate.label, rate: rate.rate.to_d.to_s("F") }
    end

    def without_jobs(employee, date)
      rate = RegularPayRate.for(employee, date)
      return Result.new(options: [ option(rate) ], selected: option(rate)) if rate

      refused(employee.default_payroll_rate_on(date).to_d.positive? ? fractional_cents(employee) :
        "#{employee.full_name} has no hourly rate on file for this payday. Add their rate, then open this review again.")
    end

    # Clearly regular: their only work job, one rate for every work job, or
    # one job that both their setup and their last worked payroll point to.
    def regular_job(employee, pay_period, rates)
      work = rates.reject { |rate| PayrollImport::WageRateChoice.leave_job?(rate.label) }
      work = rates if work.empty?
      return work.first if work.one?

      choice = PayrollImport::WageRateChoice.new(employee: employee, pay_period: pay_period).preview
      worked = work.find { |rate| rate.id == choice[:selected_wage_rate_id] } unless choice[:wage_rate_needs_review]
      primary = work.find(&:is_primary)
      return worked || primary || work.min_by(&:id) if work.map(&:rate).uniq.one?

      named = [ worked, primary ].compact.uniq
      return unless named.one?

      [ named.first, worked ? choice[:wage_rate_default_source] : "Primary job" ]
    end

    def fractional_cents(employee)
      "#{employee.full_name}’s pay rate uses fractions of a cent. Enter these hours in the payroll worksheet instead."
    end

    def refused(message)
      Result.new(options: [], error: message)
    end
  end
end
