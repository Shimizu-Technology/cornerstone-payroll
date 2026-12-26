# frozen_string_literal: true

# Read-only projection over the same payroll facts used by calculation.
class PayrollExpectedEntries
  def initialize(pay_period)
    @period = pay_period
  end

  def payload
    # Only open runs need entries: commit checks them while the run is still approved.
    return { fields: [], missing_regulars: [], outstanding: [], added_back: [], people: nil } unless @period.regular_cycle? && @period.regular_run? &&
      @period.status.in?(%w[draft calculated approved])

    fields = PayrollStandingChange.where(company_id: @period.company_id).active.ordered
      .preload(:employee_wage_rate, employee: %i[employee_wage_rates employee_wage_rate_versions employee_compensation_changes]).map do |field|
      value = field_value(field)
      period_rate = period_wage_rate(field)
      exclusion = exclusions.find { |row| row.employee_id == field.employee_id }
      resolution = resolutions.find { |row| row.payroll_standing_change_id == field.id && row.employee_id == field.employee_id }
      status = exclusion ? "excluded" : value.to_d.positive? ? "filled" : resolution && field.allow_none? ? "none" : "missing"
      { id: field.id, employee_id: field.employee_id, employee_wage_rate_id: field.employee_wage_rate_id,
        wage_rate: period_rate&.rate, wage_rate_label: period_rate&.label, label: field.display_label, help_text: field.help_text, kind: field.kind, required: field.required?,
        saved_wage_rate_hours: items.select { |item| item.employee_id == field.employee_id }.flat_map(&:wage_rate_hours),
        allow_none: field.allow_none?, availability_error: field.availability_error(rates_on: @period.end_date), status: status, value: value,
        source_revision: client_revision(field, status, resolution),
        note: exclusion&.reason || resolution&.note, inline_save_error: inline_save_error(field) }
    end
    # A field that can't be filled (deactivated job, changed pay setup) no
    # longer covers its employee, so the missing-regulars check still applies.
    regulars = missing_regulars(fields.select { |field| field[:availability_error].blank? }.map { |field| field[:employee_id] })
    outstanding = fields.select { |field| field[:required] && field[:status] == "missing" && field[:availability_error].blank? }.map { |field| field[:label] } +
      regulars.reject { |row| row[:resolved] }.map { |row| row[:label] }
    { fields: fields, missing_regulars: regulars, outstanding: outstanding, added_back: added_back, people: people(regulars) }
  end

  # The people "Add their usual pay" may calculate, and nobody else.
  def usual_pay_employee_ids
    payload[:missing_regulars].select { |row| row[:usual_pay] }.map { |row| row[:employee_id] }
  end

  private

  def client_revision(field, status, resolution)
    return resolution.source_evidence["revision"] if status == "none"
    return unless status == "filled"

    item = items.find { |item| item.employee_id == field.employee_id }
    evidence = item&.custom_columns_data.to_h.fetch("client_change_evidence", {}).to_h
    return unless evidence["standing_change_id"] == field.id
    return if field.kind == "owner_pay" && item.custom_columns_data.to_h.dig("period_pay_evidence", "source_type") != "client_submission"

    evidence["revision"]
  end

  def items
    @items ||= @period.payroll_items.financially_reportable.to_a
  end

  def exclusions
    @exclusions ||= @period.pay_period_excluded_employees.to_a
  end

  # Wage rates as they stand on the pay period end date (M3-4).
  def period_rates(employee)
    (@period_rates ||= {})[employee.id] ||= employee.wage_rates_on(@period.end_date)
  end

  def period_wage_rate(field)
    field.wage_rate_on(@period.end_date)
  end

  def inline_save_error(field)
    return unless field.kind == "extra_hours" && period_rates(field.employee).many?
    return unless items.any? { |item| item.employee_id == field.employee_id && item.wage_rate_hours.blank? &&
      (item.hours_worked.to_d + item.overtime_hours.to_d + item.holiday_hours.to_d + item.pto_hours.to_d).positive? }

    "Saved hours are not assigned to jobs. Assign them in the worksheet before saving hours here."
  end

  def resolutions
    @resolutions ||= PayrollEntryResolution.where(pay_period: @period).to_a
  end

  def field_value(field)
    employee_items = items.select { |item| item.employee_id == field.employee_id }
    return employee_items.sum(0.to_d) { |item| item.salary_override.to_d }.to_s("F") if field.kind == "owner_pay"

    employee_items.sum(0.to_d) do |item|
      if item.wage_rate_hours.present?
        Array(item.wage_rate_hours).select { |row| row["employee_wage_rate_id"].to_s == field.employee_wage_rate_id.to_s }
          .sum { |row| %w[regular_hours overtime_hours holiday_hours pto_hours].sum { |key| row[key].to_d } }
      elsif period_rates(field.employee).one? && period_rates(field.employee).first.id == field.employee_wage_rate_id
        item.hours_worked.to_d + item.overtime_hours.to_d + item.holiday_hours.to_d + item.pto_hours.to_d
      else
        0.to_d
      end
    end.to_s("F")
  end

  # What each add-back brought back from the import, kept until the worker's
  # hours are in and nothing is left for staff to enter.
  def added_back
    PayrollImport::AddBackRestore.recent(@period).values.filter_map do |result|
      next if result[:restored].empty? && result[:not_restored].empty?

      hours = items.any? { |item| item.employee_id == result[:employee_id] && hours_or_pay?(item) }
      no_hours = resolutions.any? { |row| row.employee_id == result[:employee_id] && row.payroll_standing_change_id.nil? }
      next if (hours || no_hours) && result[:not_restored].empty?

      result.merge(hours_entered: hours, no_hours: no_hours && !hours)
    end
  end

  def awaiting_hours?(item)
    item.custom_columns_data.to_h["import_add_back"].present? && item.employment_type != "salary" && !hours_or_pay?(item)
  end

  def hours_or_pay?(item)
    item.salary_override.to_d.positive? ||
      %i[hours_worked overtime_hours holiday_hours pto_hours].any? { |field| item.public_send(field).to_d.positive? }
  end

  # Before the first calculation, salaried people on the default roster get
  # their usual salary, so they aren't missing. Variable salary still needs
  # period pay, and anyone left off the roster still shows.
  def salary_default_ids(candidates)
    return [] if candidates.empty? || !@period.draft? || !@period.includes_base_salary?

    roster = PayPeriodDefaultRoster.new(@period).employee_ids
    candidates.select do |employee|
      compensation = employee.payroll_compensation_on(@period.end_date)
      roster.include?(employee.id) && compensation.employment_type == "salary" && compensation.salary_type != "variable"
    end.map(&:id)
  end

  # "23 of 25 people are in this payroll": who has pay in it, against
  # them plus everyone still listed as missing and not yet answered.
  def people(regulars)
    open_rows = regulars.reject { |row| row[:resolved] }
    in_run = (items.map(&:employee_id).uniq - open_rows.map { |row| row[:employee_id] }).size
    { in_run: in_run, expected: in_run + open_rows.size }
  end

  def compensation(employee)
    (@compensation ||= {})[employee.id] ||= employee.payroll_compensation_on(@period.end_date)
  end

  def fixed_salary?(employee)
    pay = compensation(employee)
    pay.employment_type == "salary" && pay.salary_type != "variable"
  end

  # Active staff on a fixed salary on the period's end date who can be paid
  # in it. They are expected on every run that pays base salary, even before
  # their first payroll, so a run made from hourly files can't leave them out.
  def fixed_salary_ids
    return [] unless @period.includes_base_salary?

    @period.company.employees.where(status: "active").eligible_for_period(@period.start_date, @period.end_date)
      .preload(:employee_compensation_changes).select { |employee| fixed_salary?(employee) }.map(&:id)
  end

  # "Add their usual pay" runs the standard calculation with this person's
  # salary. Offered only where that calculation would pay them: a run that
  # pays base salary and can still be calculated, a fixed salary above zero,
  # nobody already paid or answered, and nothing in their setup blocking pay.
  def usual_pay?(employee, resolved)
    return false if resolved || !@period.includes_base_salary? || !@period.status.in?(%w[draft calculated]) || !@period.can_edit?
    return false unless fixed_salary?(employee) && compensation(employee).pay_rate.to_d.positive?
    return false if @period.payroll_items.exists?(employee_id: employee.id)

    usual_pay_eligible_ids.include?(employee.id)
  end

  def usual_pay_eligible_ids
    @usual_pay_eligible_ids ||= Employee.where(company_id: @period.company_id)
      .eligible_for_payroll_run(@period).where(status: "active").pluck(:id).to_set
  end

  def missing_regulars(covered)
    company = @period.company
    recent = PayPeriod.where(company_id: company.id, status: "committed", cycle: "regular", run_purpose: "regular",
      correction_status: nil, parallel_run: false).where("pay_date < ?", @period.pay_date)
      .order(pay_date: :desc, id: :desc).limit(company.regular_pay_lookback).pluck(:id)
    counts = PayrollItem.financially_reportable.where(pay_period_id: recent).where("gross_pay > 0")
      .group(:employee_id).having("COUNT(DISTINCT pay_period_id) >= ?", company.regular_pay_threshold).count
    # A worker added back with the import's amounts but no hours yet is still
    # missing until staff enter their hours.
    awaiting = items.select { |item| awaiting_hours?(item) }.map(&:employee_id)
    paid = items.map(&:employee_id) - awaiting
    candidates = Employee.where(company_id: company.id, status: "active", id: counts.keys + fixed_salary_ids).where.not(id: covered + paid)
      .preload(:employee_compensation_changes).order(:last_name, :first_name).to_a
    salaried = salary_default_ids(candidates)
    candidates.reject { |employee| salaried.include?(employee.id) }.map do |employee|
        resolution = resolutions.find { |row| row.employee_id == employee.id && row.payroll_standing_change_id.nil? }
        exclusion = exclusions.find { |row| row.employee_id == employee.id }
        resolved = resolution.present? || exclusion.present?
        { employee_id: employee.id, label: employee.full_name, resolved: resolved, excluded: exclusion.present?,
          awaiting_hours: awaiting.include?(employee.id), note: exclusion&.reason || resolution&.note,
          salaried: compensation(employee).employment_type == "salary", usual_pay: usual_pay?(employee, resolved) }
      end
  end
end
