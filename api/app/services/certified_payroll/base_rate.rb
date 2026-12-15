# frozen_string_literal: true

module CertifiedPayroll
  # The employee base rate for one certified line (docs/certified-payroll/
  # CALCULATION_DESIGN.md §1.5, D3): the employee's hourly W-2 rate for that
  # work on that date.
  #
  # 0. The work date must fall on hourly W-2 compensation.
  # 1. The entry's recorded wage rate, as its version stood on the date.
  # 2. Otherwise the single active wage rate on the date, or the hourly
  #    compensation pay rate when the employee has no wage rates at all.
  # 3. Otherwise fail until staff choose a rate on the entry.
  # 4. Whatever is picked must be in effect on the date and above zero; a zero
  #    rate is never replaced by the WD base.
  class BaseRate
    Choice = Data.define(:rate, :employee_wage_rate_id, :source, :label)

    def initialize(employee)
      @employee = employee
      @cache = {}
    end

    def for(work_date:, employee_wage_rate_id:)
      @cache[[ work_date, employee_wage_rate_id ]] ||= choose(work_date, employee_wage_rate_id)
    end

    private

    attr_reader :employee

    def choose(date, rate_id)
      require_hourly!(date)
      choice = rate_id ? recorded(date, rate_id) : fallback(date)
      unless choice.rate&.positive?
        raise CalculationError, "#{name}'s pay rate on #{CertifiedPayroll::LongDate.call(date)} is missing or zero. " \
          "Set the rate before calculating certified hours."
      end

      choice
    end

    def require_hourly!(date)
      compensation = employee.payroll_compensation_on(date)
      return if compensation.employment_type == "hourly" && compensation.hourly_pay_basis?

      basis = compensation.employment_type == "contractor" ? "as a contractor" : "salary"
      raise CalculationError, "#{name} was paid #{basis} on #{CertifiedPayroll::LongDate.call(date)}. " \
        "Certified hours can only be paid on dates the worker is paid hourly."
    end

    def recorded(date, rate_id)
      row = employee.employee_wage_rates.find { |candidate| candidate.id == rate_id }
      raise CalculationError, "The pay rate chosen for #{name}'s certified hours isn't one of #{name}'s pay rates." unless row

      version = employee.wage_rates_on(date, include_inactive: true).find { |rate| rate.id == rate_id }
      unless version&.active?
        raise CalculationError, "#{name}'s pay rate #{row.label} isn't in effect on #{CertifiedPayroll::LongDate.call(date)}. " \
          "Choose a pay rate in effect that day."
      end

      Choice.new(rate: decimal(version.rate), employee_wage_rate_id: rate_id, source: "entry_wage_rate", label: version.label)
    end

    def fallback(date)
      if employee.employee_wage_rates.none?
        rate = employee.payroll_compensation_on(date).pay_rate
        return Choice.new(rate: decimal(rate), employee_wage_rate_id: nil, source: "compensation_pay_rate", label: nil)
      end

      rates = employee.wage_rates_on(date)
      if rates.one?
        return Choice.new(rate: decimal(rates.first.rate), employee_wage_rate_id: rates.first.id, source: "single_active_wage_rate",
          label: rates.first.label)
      end
      if rates.none?
        raise CalculationError, "#{name}'s pay rate on #{CertifiedPayroll::LongDate.call(date)} is missing or zero. " \
          "Set the rate before calculating certified hours."
      end

      listed = rates.map { |rate| "#{rate.label} #{format('%.2f', rate.rate.to_d)}" }.join(", ")
      raise CalculationError, "Choose which pay rate applies to #{name}'s certified hours on #{CertifiedPayroll::LongDate.call(date)} (#{listed})."
    end

    def decimal(value)
      value.nil? ? nil : BigDecimal(value.to_s)
    end

    def name
      employee.full_name
    end
  end
end
