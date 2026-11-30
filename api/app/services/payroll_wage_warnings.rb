# frozen_string_literal: true

# Advisory only. Calculators and lifecycle checks do not consume these warnings.
class PayrollWageWarnings
  REVIEW_ACTION = "review_wage_warning"
  MINIMUM_WAGES = Rails.application.config_for(:guam_minimum_wages).to_h
    .map { |date, amount| [ Date.iso8601(date.to_s), BigDecimal(amount) ] }.sort.freeze

  def initialize(period)
    @period = period
  end

  def warnings(audit_logs: [])
    reviews = audit_logs.select { |log| log.action == REVIEW_ACTION }
                        .sort_by { |log| [ log.created_at, log.id ] }
                        .index_by { |log| log.metadata["warning_key"] }
    [ late_payday, *minimum_wage_warnings ].compact.map do |warning|
      log = reviews[warning.fetch(:key)]
      warning.merge(review: log && { reason: log.metadata.fetch("reason"), owner: log.actor_name, reviewed_at: log.created_at })
    end
  end

  private

  def late_payday
    return unless @period.regular_cycle? && @period.regular_run? && !@period.correction_run?

    days = (@period.pay_date - @period.end_date).to_i
    return if days <= CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS

    warning("late_payday", [ @period.start_date, @period.end_date, @period.pay_date ],
            "Payday is #{days} days after the period ends. Guam generally requires regular wages within 7 days (22 GCA § 3201).")
  end

  def minimum_wage_warnings
    # Compensation for a run resolves at the end of its earning period.
    floor = MINIMUM_WAGES.reverse_each.find { |date, _| date <= @period.end_date }&.last
    return [] unless floor

    ActiveRecord::Associations::Preloader.new(records: @period.payroll_items.to_a, associations: :employee).call
    @period.payroll_items.sort_by(&:id).flat_map do |item|
      next [] if item.correction_entry? || item.timekeeping_source == "correction_reference"

      rates(item).filter_map do |rate_id, label, rate|
        next unless rate && rate < floor

        warning("minimum_wage", [ @period.start_date, @period.end_date, item.employee_id, rate_id, rate.to_s("F"), floor.to_s("F") ],
                "#{item.employee.full_name} (#{label}): \$#{money(rate)}/hr is below Guam’s \$#{money(floor)}/hr minimum (22 GCA § 3105). Tips do not count toward this floor.")
      end
    end.uniq { |entry| entry.fetch(:key) }
  end

  def rates(item)
    case item.employment_type
    when "hourly"
      entries = item.wage_rate_hours
      return [ [ "base", "hourly rate", item.pay_rate ] ] if entries.empty?

      entries.filter_map do |entry|
        next unless entry.values_at("regular_hours", "overtime_hours", "holiday_hours", "pto_hours").any?(&:positive?)

        [ entry["employee_wage_rate_id"] || entry["label"], entry["label"], entry["rate"].to_d ]
      end
    when "salary"
      [ [ "salary", "salary equivalent", salary_rate(item) ] ]
    else
      []
    end
  end

  def salary_rate(item)
    return unless @period.includes_base_salary?

    timekeeping = item.timekeeping_context_snapshot.to_h
    if timekeeping["overtime_status"].present?
      return unless timekeeping["overtime_status"] == "nonexempt"

      covered_hours = timekeeping["salary_covers_weekly_hours"]
    else
      profile = item.employee.work_profile_on(@period.end_date)
      return unless profile&.nonexempt?

      covered_hours = profile.salary_covers_weekly_hours
    end
    return unless covered_hours.to_d.positive?

    basis = item.calculation_context_snapshot.to_h["employee"].to_h
    compensation = item.employee.payroll_compensation_on(@period.end_date) if basis.blank?
    frequency = basis["pay_frequency"] || compensation&.pay_frequency
    periods_per_year = SalaryPayrollCalculator::PERIODS_PER_YEAR[frequency]
    annual_salary = case basis["salary_type"] || compensation&.salary_type
    when "annual" then item.pay_rate
    when "per_period" then item.pay_rate * periods_per_year if periods_per_year
    when "variable" then item.salary_override * periods_per_year if item.salary_override&.positive? && periods_per_year
    end
    annual_salary / (52 * covered_hours.to_d) if annual_salary
  end

  def money(amount)
    # Preserve the small difference when a salary equivalent rounds to the floor.
    rounded = amount.round(2)
    rounded > amount ? format("%.4f", amount.floor(4)) : format("%.2f", amount)
  end

  def warning(code, inputs, message)
    { key: Digest::SHA256.hexdigest([ code, *inputs ].to_json), code: code, message: message }
  end
end
