# frozen_string_literal: true

class PayrollCompensationImpact
  OPEN_STATUSES = %w[draft calculated].freeze
  RECALCULATION_KEY = "compensation_recalculation_required".freeze
  SAVED_RATE_BASIS_KEY = "saved_rate_basis".freeze
  RECALCULATION_REASON = "Pay changed for this period. Recalculate to use the updated pay setup.".freeze

  def self.open_periods(employee, include_parallel: employee.company.practice_copy?)
    scope = PayPeriod.where(company_id: employee.company_id, status: OPEN_STATUSES,
      run_purpose: EmployeeCompensationChangeService::LOCKING_RUN_PURPOSES, correction_status: nil).without_training_baselines
    scope = scope.where(parallel_run: false) unless include_parallel
    saved_period_ids = PayrollItem.financially_reportable.where(company_id: employee.company_id, employee_id: employee.id, pay_period_id: scope.select(:id))
      .pluck(:pay_period_id).to_set
    scope.where(id: saved_period_ids.to_a).or(scope.where(status: "draft", cycle: "regular", run_purpose: "regular"))
      .order(:start_date, :end_date, :id).select do |period|
        # Initial drafts may include the employee even before their row is saved.
        saved_period_ids.include?(period.id) || PayPeriodDefaultRoster.new(period).employee_ids.include?(employee.id)
      end
  end

  def self.payroll_option(employee, period, earliest:, compensation: employee.payroll_compensation_on(period.end_date))
    option = {
      id: period.try(:id),
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
      status: period.try(:status) || "scheduled",
      effective_on: [ period.start_date, earliest ].compact.max
    }
    return option.merge(variable_salary: true) if compensation.variable_salary?

    option.merge(rate: employee.default_payroll_rate_on(period.end_date, compensation: compensation),
      rate_unit: compensation_rate_unit(compensation))
  end

  # Corrections and finalized imports use source pricing instead of employee setup.
  def self.applies_to?(item)
    item.timekeeping_source != "correction_reference" && !PayrollWageRateInput.source_locked?(item)
  end

  def self.recalculation_required?(item)
    item.calculation_context_snapshot.to_h[RECALCULATION_KEY] == true
  end

  def self.explanation(item, period: item.pay_period)
    return unless period.run_purpose.in?(EmployeeCompensationChangeService::LOCKING_RUN_PURPOSES)
    return if period.voided? || item.payroll_reversed_at.present? || item.pay_rate.nil?

    employee = item.employee
    end_date = period.end_date
    reviewable = employee && period.status.in?(%w[draft calculated approved])
    compensation = employee.payroll_compensation_on(end_date) if reviewable
    stale = recalculation_required?(item) && applies_to?(item)
    saved_basis = saved_rate_basis(item)
    return if saved_basis.fetch("salary_type") { compensation&.salary_type unless stale } == "variable"

    applied_unit = saved_rate_unit(item, fallback: compensation)
    if reviewable && !compensation.variable_salary?
      period_end_unit = compensation_rate_unit(compensation)
      rate = employee.default_payroll_rate_on(end_date, compensation: compensation)
    end
    basis = if stale || !reviewable || item.timekeeping_source == "correction_reference"
      "saved"
    elsif item.wage_rate_hours.size > 1
      "multiple"
    elsif item.pay_rate == rate && applied_unit == period_end_unit
      "period_end"
    else
      "saved"
    end

    details = {
      period_end: end_date, applied_rate: item.pay_rate, basis: basis, rate_unit: applied_unit,
      recalculation_required: stale,
      next_change: (next_rate_change(employee, end_date, compensation, rate, period_end_unit) if reviewable)
    }
    return details.merge(updated_variable_salary: true) if stale && compensation&.variable_salary?

    details.merge(updated_rate: (rate if stale), updated_rate_unit: (period_end_unit if stale))
  end

  def self.saved_rate_unit(item, fallback: nil)
    basis = saved_rate_basis(item)
    employment_type = basis["employment_type"] || item.employment_type
    fallback = nil if recalculation_required?(item) || fallback&.employment_type != item.employment_type || employment_type != item.employment_type
    rate_unit(employment_type,
      basis.fetch("contractor_pay_type") { fallback&.contractor_pay_type },
      basis.fetch("salary_type") { item.timekeeping_context_snapshot.to_h["salary_type"] || fallback&.salary_type })
  end

  def self.saved_rate_basis(item)
    snapshot = item.calculation_context_snapshot.to_h
    draft_basis = snapshot[SAVED_RATE_BASIS_KEY] if recalculation_required?(item)
    snapshot["employee"].presence || draft_basis.to_h
  end
  private_class_method :saved_rate_basis

  def self.compensation_rate_unit(compensation)
    rate_unit(compensation.employment_type, compensation.contractor_pay_type, compensation.salary_type)
  end

  def self.rate_unit(employment_type, contractor_pay_type, salary_type)
    if employment_type == "hourly" || (employment_type == "contractor" && contractor_pay_type == "hourly")
      "per hour"
    elsif employment_type == "salary" && salary_type == "annual"
      "annual salary"
    else
      "per pay period"
    end
  end
  private_class_method :rate_unit

  def self.next_rate_change(employee, end_date, current_compensation, rate, unit)
    changes = employee.employee_compensation_changes.to_a + employee.employee_wage_rate_versions.to_a
    other_rates = current_compensation.hourly_pay_basis? ? employee.wage_rates_on(end_date).index_by(&:id) : {}
    changes.reject(&:historical_correction?).map(&:effective_on).uniq.sort.each do |date|
      next unless date > end_date

      compensation = employee.payroll_compensation_on(date)
      if compensation.variable_salary?
        next if current_compensation.variable_salary?

        return { effective_on: date, old_rate: rate, old_rate_unit: unit, rate: nil, variable_salary: true }
      end
      new_rate = employee.default_payroll_rate_on(date, compensation: compensation)
      new_unit = compensation_rate_unit(compensation)
      if new_rate != rate || new_unit != unit
        return { effective_on: date, old_rate: rate, old_rate_unit: unit, rate: new_rate, rate_unit: new_unit }
      end
      next unless compensation.hourly_pay_basis?

      changed = employee.wage_rates_on(date).find do |wage_rate|
        old_rate = other_rates[wage_rate.id]
        old_rate && old_rate.rate != wage_rate.rate
      end
      if changed
        return { effective_on: date, old_rate: other_rates.fetch(changed.id).rate, old_rate_unit: unit,
          rate: changed.rate, rate_unit: new_unit, label: changed.label }
      end
    end
    nil
  end
  private_class_method :next_rate_change

  def initialize(employee, effective_on:)
    @employee = employee
    periods = PayPeriod.without_training_baselines
    periods = periods.where(parallel_run: false) unless employee.company.practice_copy?
    @items = PayrollItem.financially_reportable.where(employee_id: employee.id, company_id: employee.company_id)
      .joins(:pay_period).where(pay_periods: {
        status: OPEN_STATUSES, run_purpose: EmployeeCompensationChangeService::LOCKING_RUN_PURPOSES, correction_status: nil,
        end_date: effective_on..
      }).merge(periods).includes(:pay_period, :time_tracking_entry_allocations).to_a
      .select { |item| self.class.applies_to?(item) }
    @before = @items.to_h { |item| [ item.id, setup(item.pay_period.end_date) ] }
  end

  def flag_changed!
    @items.each do |item|
      before = @before.fetch(item.id)
      next if self.class.recalculation_required?(item) || before == setup(item.pay_period.end_date)

      # The compensation writer holds the Company lock. Payroll calculations
      # and approval take it before locking the PayPeriod.
      snapshot = item.calculation_context_snapshot.to_h.merge(RECALCULATION_KEY => true)
      compensation = before.first
      if snapshot["employee"].blank? && compensation["employment_type"] == item.employment_type
        # Drafts have no calculation basis yet. Preserve the basis for display only.
        snapshot[SAVED_RATE_BASIS_KEY] = {
          "employment_type" => item.employment_type,
          "salary_type" => item.timekeeping_context_snapshot.to_h["salary_type"] || compensation["salary_type"],
          "contractor_pay_type" => compensation["contractor_pay_type"]
        }
      end
      item.update_columns(calculation_context_snapshot: snapshot)
      item.pay_period.supersede_current_review_package!(reason: RECALCULATION_REASON)
    end
  end

  private

  def setup(date)
    compensation = EmployeeCompensationChangeService.snapshot(@employee, date)
    wage_rates = if @employee.payroll_compensation_on(date).hourly_pay_basis?
      @employee.wage_rates_on(date).map do |rate|
        [ rate.id, rate.rate, rate.label, rate.is_primary ]
      end
    end
    [ compensation, wage_rates ]
  end
end
