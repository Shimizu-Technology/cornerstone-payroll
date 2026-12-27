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
    { fields: fields, missing_regulars: regulars, outstanding: outstanding, added_back: added_back, people: people(regulars, fields) }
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
    @items ||= @period.payroll_items.financially_reportable.preload(employee: :employee_compensation_changes).to_a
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

  # "23 of 25 people are in this payroll": who has hours or pay in it,
  # against them plus everyone still missing or still owed a required entry
  # (owner pay, say). A row with no hours or pay is named, not counted in.
  def people(regulars, fields)
    open_ids = regulars.reject { |row| row[:resolved] }.map { |row| row[:employee_id] }
    owed = fields.select { |field| field[:required] && field[:status] == "missing" && field[:availability_error].blank? }
    owed_ids = owed.map { |field| field[:employee_id] }.uniq - open_ids
    by_employee = items.group_by(&:employee_id).except(*open_ids, *owed_ids)
    with_pay, without_pay = by_employee.partition { |_id, rows| rows.any? { |item| counts_as_paid?(item) } }
    names = without_pay.map { |_id, rows| rows.first.employee&.full_name }.compact.sort
    { in_run: with_pay.size, expected: with_pay.size + without_pay.size + open_ids.size + owed_ids.size,
      owed: owed.reject { |field| open_ids.include?(field[:employee_id]) }.map { |field| field[:label] }, no_hours_or_pay: names }
  end

  # Hours, pay or a fixed salary this run will pay. Before calculation a
  # salaried row has no amounts yet, so its salary is what counts.
  def counts_as_paid?(item)
    return true if hours_or_pay?(item) || %i[gross_pay non_taxable_pay bonus reported_tips].any? { |field| item.public_send(field).to_d.positive? }

    item.employment_type == "salary" && @period.includes_base_salary? && item.employee.present? && fixed_salary?(item.employee)
  end

  def compensation(employee)
    (@compensation ||= {})[employee.id] ||= employee.payroll_compensation_on(@period.end_date)
  end

  # A salary above zero that isn't set per payroll. A $0 salary pays
  # nothing, so nobody expects it.
  def fixed_salary?(employee)
    pay = compensation(employee)
    pay.employment_type == "salary" && pay.salary_type != "variable" && pay.pay_rate.to_d.positive?
  end

  # Active staff on a fixed salary on the period's end date who can be paid
  # in it. They are expected on every calculated run that pays base salary,
  # even before their first payroll, so a run made from hourly files can't
  # leave them out. A draft not yet calculated lists nobody new: its first
  # calculation adds salaried staff from the default roster. Someone whose
  # salary another payroll for these dates already pays isn't expected here,
  # nor is someone payroll can't pay yet because their setup isn't finished:
  # the pay run lists them under "Not included — incomplete setup", and they
  # don't block approval, as before.
  def fixed_salary_ids
    return [] unless @period.includes_base_salary?
    return [] if @period.draft? && @period.calculated_at.nil?

    @period.company.employees.where(status: "active").eligible_for_period(@period.start_date, @period.end_date)
      .where(id: usual_pay_eligible_ids.to_a).where.not(id: salary_paid_elsewhere.keys)
      .preload(:employee_compensation_changes).select { |employee| fixed_salary?(employee) }.map(&:id)
  end

  # The other live payrolls (drafts too: both would pay once committed) for
  # any of these dates, by who is in them. What each one means is in
  # OtherRun; the table is in the specs ("paid in another payroll").
  OtherRun = Data.define(:id, :run_purpose, :includes_base_salary) do
    # It pays base salary, whatever its purpose: the salary calculation pays
    # it on any run that includes base salary.
    def pays_salary? = includes_base_salary

    # A final paycheck settles what they're owed, salary or not: never a
    # second full salary beside it.
    def final? = run_purpose == "final"

    # Regular, correction and final runs pay hours too.
    def pays_hours? = run_purpose.in?(%w[regular correction final])
  end

  def other_runs
    @other_runs ||= begin
      runs = PayPeriod.where(company_id: @period.company_id, cycle: "regular", parallel_run: false, test_workspace_role: nil,
        status: %w[draft calculated approved committed])
        .where.not(id: @period.id).where("correction_status IS DISTINCT FROM 'voided'")
        .where("start_date <= ? AND end_date >= ?", @period.end_date, @period.start_date)
      PayrollItem.financially_reportable.where(pay_period_id: runs.select(:id)).joins(:pay_period).order(:pay_period_id)
        .pluck(:employee_id, :pay_period_id, "pay_periods.run_purpose", "pay_periods.includes_base_salary")
        .each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(employee_id, run_id, purpose, base_salary), found|
          found[employee_id] << OtherRun.new(id: run_id, run_purpose: purpose, includes_base_salary: base_salary)
        end
    end
  end

  # Employee => the first other payroll that pays their salary.
  def salary_paid_elsewhere
    @salary_paid_elsewhere ||= other_runs.filter_map do |employee_id, runs|
      run = runs.find(&:pays_salary?)
      [ employee_id, run.id ] if run
    end.to_h
  end

  # The other payroll to name on someone's row, if any. For a fixed salary:
  # one that pays their salary, else a final paycheck run (kept listed, so
  # staff decide). For anyone else: one that pays hours.
  def elsewhere_for(employee)
    runs = other_runs.fetch(employee.id, [])
    run = if fixed_salary?(employee)
      runs.find(&:pays_salary?) || runs.find(&:final?)
    else
      runs.find(&:pays_hours?) || runs.find(&:pays_salary?)
    end
    run&.id
  end

  # Hired, brought back or leaving partway through, or paid differently
  # partway through: a full salary would pay the wrong amount, so staff
  # enter the amount for this payday.
  def partial_period_note(employee)
    returned = returned_on(employee)
    last_day = last_day_in_period(employee)
    if employee.hire_date && employee.hire_date > @period.start_date
      "Started #{employee.hire_date.strftime('%b %-d')}. Enter the amount for the days worked."
    elsif returned
      "Returned #{returned.strftime('%b %-d')}. Enter the amount for the days worked."
    elsif last_day
      "Last day #{last_day.strftime('%b %-d')}. Enter the amount for the days worked."
    elsif pay_changed?(employee)
      PAY_CHANGED_NOTE
    end
  end

  # The last day worked when they left before the period's last day. A
  # termination's date is their last day (EmployeeStatusTransitionService;
  # someone terminated on the first day is still paid for it); an inactive
  # date is their first day away. Read from the status history too, since
  # bringing someone back clears termination_date.
  def last_day_in_period(employee)
    days = employee.employee_status_events.filter_map do |event|
      case event.event_type
      when "terminated" then event.effective_date
      when "deactivated" then event.effective_date - 1
      end
    end
    days << employee.termination_date if employee.termination_date
    days.select { |day| day >= @period.start_date && day < @period.end_date }.min
  end

  PAY_CHANGED_NOTE = "Pay changed during this period. Enter the amount for this payday."
  SETUP_NOTE = "Their setup isn't finished, so payroll can't pay them yet. Finish it on their employee page, then add their pay."

  # Reactivated after the first day: hire_date stays the old one.
  def returned_on(employee)
    employee.employee_status_events.select do |event|
      event.event_type == "reactivated" && event.effective_date > @period.start_date && event.effective_date <= @period.end_date
    end.map(&:effective_date).max
  end

  # Rate, pay basis or schedule on the first day differs from the last.
  def pay_changed?(employee)
    first = employee.payroll_compensation_on(@period.start_date)
    last = compensation(employee)
    EmployeeCompensationChangeService::COMPENSATION_ATTRIBUTES.any? { |field| first.public_send(field) != last.public_send(field) }
  end

  def pay_note(employee)
    other = elsewhere_for(employee)
    return "Already in payroll ##{other} for these dates. Check it before paying them here." if other
    return unless compensation(employee).employment_type == "salary"

    partial_period_note(employee) || (TIME_RECORDS_NOTE if fixed_salary?(employee) && time_records_step_open?) ||
      (SETUP_NOTE if fixed_salary?(employee) && !usual_pay_eligible_ids.include?(employee.id))
  end

  TIME_RECORDS_NOTE = "This period's time records aren't linked yet. Bring them in, or answer the \"no time records linked\" " \
    "question when you calculate, and enter their pay there."

  # A scheduled time-tracking run with no records linked asks staff, on every
  # calculation, to confirm hourly people will be missing. "Add their usual
  # pay" doesn't ask, so it isn't offered there.
  def time_records_step_open?
    return @time_records_step_open if defined?(@time_records_step_open)

    @time_records_step_open = PayrollSourceCoverage.acknowledgement_required?(@period)
  end

  # "Add their usual pay" runs the standard calculation with this person's
  # salary. Offered only where that calculation would pay them: a run that
  # pays base salary and can still be calculated, a fixed salary above zero,
  # nobody already paid or answered, and nothing in their setup blocking pay.
  def usual_pay?(employee, resolved)
    return false if resolved || !@period.includes_base_salary? || !@period.status.in?(%w[draft calculated]) || !@period.can_edit?
    return false unless fixed_salary?(employee)
    return false if @period.payroll_items.exists?(employee_id: employee.id)
    return false if elsewhere_for(employee) || partial_period_note(employee) || time_records_step_open?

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
      .preload(:employee_compensation_changes, :employee_status_events).order(:last_name, :first_name).to_a
    salaried = salary_default_ids(candidates)
    candidates.reject { |employee| salaried.include?(employee.id) }.map do |employee|
        resolution = resolutions.find { |row| row.employee_id == employee.id && row.payroll_standing_change_id.nil? }
        exclusion = exclusions.find { |row| row.employee_id == employee.id }
        resolved = resolution.present? || exclusion.present?
        { employee_id: employee.id, label: employee.full_name, resolved: resolved, excluded: exclusion.present?,
          awaiting_hours: awaiting.include?(employee.id), note: exclusion&.reason || resolution&.note,
          salaried: compensation(employee).employment_type == "salary", usual_pay: usual_pay?(employee, resolved),
          pay_note: resolved ? nil : pay_note(employee) }
      end
  end
end
