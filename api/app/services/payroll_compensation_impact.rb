# frozen_string_literal: true

class PayrollCompensationImpact
  OPEN_STATUSES = %w[draft calculated].freeze
  RECALCULATION_KEY = "compensation_recalculation_required".freeze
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

  def self.payroll_option(employee, period, earliest:)
    {
      id: period.try(:id),
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
      status: period.try(:status) || "scheduled",
      effective_on: [ period.start_date, earliest ].compact.max,
      rate: employee.default_payroll_rate_on(period.end_date)
    }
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
    saved_basis = item.calculation_context_snapshot.to_h["employee"].to_h
    reviewable = employee && period.status.in?(%w[draft calculated approved])
    if reviewable && !saved_basis.key?("salary_type") && !saved_basis.key?("contractor_pay_type")
      compensation = employee.payroll_compensation_on(period.end_date)
    end
    return if (saved_basis["salary_type"] || compensation&.salary_type) == "variable"

    employment_type = saved_basis["employment_type"] || item.employment_type
    contractor_pay_type = saved_basis["contractor_pay_type"] || compensation&.contractor_pay_type
    salary_type = saved_basis["salary_type"] || compensation&.salary_type
    rate_unit = if employment_type == "hourly" || (employment_type == "contractor" && contractor_pay_type == "hourly")
      "per hour"
    elsif employment_type == "salary" && salary_type == "annual"
      "annual salary"
    else
      "per pay period"
    end

    end_date = period.end_date
    stale = recalculation_required?(item) && applies_to?(item)
    rate = employee.default_payroll_rate_on(end_date) if reviewable
    basis = if stale || !reviewable || item.timekeeping_source == "correction_reference"
      "saved"
    elsif item.wage_rate_hours.size > 1
      "multiple"
    elsif item.pay_rate == rate
      "period_end"
    else
      "saved"
    end

    {
      period_end: end_date, applied_rate: item.pay_rate, basis: basis, rate_unit: rate_unit,
      recalculation_required: stale,
      updated_rate: (rate if stale),
      next_change: (next_rate_change(employee, end_date, rate) if reviewable)
    }
  end

  def self.next_rate_change(employee, end_date, rate)
    changes = employee.employee_compensation_changes.to_a + employee.employee_wage_rate_versions.to_a
    other_rates = employee.payroll_compensation_on(end_date).hourly_pay_basis? ? employee.wage_rates_on(end_date).index_by(&:id) : {}
    changes.reject(&:historical_correction?).map(&:effective_on).uniq.sort.each do |date|
      next unless date > end_date

      new_rate = employee.default_payroll_rate_on(date)
      return { effective_on: date, old_rate: rate, rate: new_rate } if new_rate != rate
      next unless employee.payroll_compensation_on(date).hourly_pay_basis?

      changed = employee.wage_rates_on(date).find do |wage_rate|
        old_rate = other_rates[wage_rate.id]
        old_rate && old_rate.rate != wage_rate.rate
      end
      if changed
        return { effective_on: date, old_rate: other_rates.fetch(changed.id).rate, rate: changed.rate, label: changed.label }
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
      next if self.class.recalculation_required?(item) || @before.fetch(item.id) == setup(item.pay_period.end_date)

      # Approval and calculation take the same company lock as compensation writes.
      snapshot = item.calculation_context_snapshot.to_h.merge(RECALCULATION_KEY => true)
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
