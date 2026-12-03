# frozen_string_literal: true

class ClientCompensationEffectiveDatesSerializer
  def initialize(employee)
    @employee = employee
  end

  def as_json
    options = EmployeeCompensationChangeService.effective_date_options(@employee, client_view: true)
    periods = PayPeriod.where(company_id: @employee.company_id, id: options.fetch(:open_payrolls).pluck(:id))
      .where(parallel_run: false).index_by(&:id)
    visible, warnings = options.fetch(:open_payrolls).filter_map do |option|
      period = periods[option[:id]]
      next unless period && option[:effective_on] <= option[:end_date]

      serialize_payroll(period, option)
    end.partition { |option| option[:id].present? }

    next_payroll = options[:next_payroll]
    if next_payroll&.fetch(:id)
      period = periods.fetch(next_payroll[:id])
      next_payroll = serialize_payroll(period, next_payroll)
    end

    visible_lock = EmployeeCompensationChangeService.locking_periods(@employee).where(parallel_run: false)
      .order(end_date: :desc).detect(&:client_visible?)&.end_date
    options.merge(
      locked_through: visible_lock,
      earliest_allowed: visible_lock&.next_day,
      next_uncommitted_period: visible_lock&.next_day || EmployeeCompensationChangeService.baseline_effective_on(@employee),
      open_payrolls: visible,
      open_payroll_warnings: warnings,
      next_payroll: next_payroll
    )
  end

  private

  def serialize_payroll(period, option)
    return warning(option) unless period.client_visible?

    option[:recalculation_required] ? option : option.except(:saved_rate, :saved_rate_unit)
  end

  def warning(option)
    option.slice(:start_date, :end_date, :pay_date, :effective_on).merge(
      id: nil, status: "open payroll", acknowledgement_key: acknowledgement_key(option)
    )
  end

  def acknowledgement_key(option)
    data = [ @employee.company_id, @employee.id, option[:id], option[:start_date], option[:end_date], option[:pay_date] ].join(":")
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("client payroll timing"), data)
  end
end
