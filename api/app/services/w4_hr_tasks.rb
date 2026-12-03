# frozen_string_literal: true

module W4HrTasks
  KEY = "hr.w4_digital"
  COMPLETE = "complete_your_w4"
  COPY = "give_withholding_letter_copy"

  module_function

  def enqueue(source, type)
    return if Current.view_as_grant || source.company.practice_copy?
    return unless HrComplianceTasks.hire_source?(type, source)

    HrTaskSources.scoped(source.company_id) do
      switch = CompanyModuleSwitch.open.find_by(company_id: source.company_id, key: KEY)
      if switch && HrTaskSources.in_window?(source, switch)
        SeedW4HireTaskJob.perform_later(source.company_id, switch.id, type, source.id)
      end
    end
  end

  def seed_hire!(company_id, switch_id, type, source_id)
    EmployeeHrTask.transaction do
      company = Company.lock.find(company_id)
      ModuleSwitch.with_open_or_skip(company, KEY) do |switch|
        next unless switch.id == switch_id

        source = HrTaskSources.source_scopes(company_id).fetch(type).find_by(id: source_id)
        next unless source && HrComplianceTasks.hire_source?(type, source) && HrTaskSources.in_window?(source, switch)

        employee = type == "employee_created" ? source : source.employee
        next if employee.contractor?

        hire_date = type == "employee_created" ? employee.hire_date : source.effective_date
        timing = W4Timing.new(employee: employee, received_on: hire_date, signed_on: hire_date, first_w4: true) if hire_date
        task = HrTaskWriter.seed!(employee: employee, task_key: COMPLETE, source_type: type, source_id: source.id,
          module_switch_id: switch.id, due_on: timing&.apply_by&.pay_date, due_basis: "Before first payday")
        next task unless hire_date

        accepted = employee.employee_w4_elections.where(effective_on: hire_date.., source: EmployeeW4Election::SIGNED_FORM_SOURCES)
          .where.not(w4_signed_on: nil)
        if type == "status_event"
          separation = HrEmploymentSpan.new(employee, source).previous_separation&.effective_date
          accepted = accepted.where("w4_signed_on >= ?", separation&.next_day || hire_date)
        end
        complete_task!(task, on: hire_date) if accepted.exists?
        task
      end
    end
  end

  def seed_copy!(letter, activation, owner: nil)
    owner ||= CompanyFeatures.for(letter.company).client_managed_employee_lifecycle? ? "client" : "cornerstone"
    unless %w[client cornerstone].include?(owner)
      raise W4WithholdingLetterRecording::Invalid, "Choose who received the letter"
    end

    HrTaskWriter.seed!(employee: letter.employee, task_key: COPY, source_type: "withholding_letter",
      source_id: letter.id, module_switch_id: activation.id, owner_party: owner,
      due_on: copy_due_on(letter.received_on), due_basis: "10 business days from receipt")
  end

  def copy_due_on(date)
    10.times do
      begin
        date = date.next_day
      end until !date.saturday? && !date.sunday? &&
        (!BusinessCalendar.supported_years.include?(date.year) || BusinessCalendar.business_day?(date, jurisdiction: :guam))
    end
    date
  end

  def complete!(employee, on:)
    task = current(employee)
    complete_task!(task, on: on) if task
  end

  def complete_task!(task, on:)
    return unless task&.open?

    span = HrEmploymentSpan.for_task(task)
    separation = span.previous_separation&.effective_date
    return if separation && on <= separation

    HrTaskWriter.complete!(task: task, actor: nil, completed_on: [ on, span.start_on ].compact.max)
  end

  def portal_status(task)
    pending = EmployeeChangeRequest.w4.pending.exists?(company_id: task.company_id, employee_id: task.employee_id)
    { state: pending ? "submitted" : "open", due_on: task.due_on }
  end

  def payroll_notices(pay_period)
    return [] unless pay_period.pay_date && !pay_period.company.practice_copy?
    return [] if pay_period.training_baseline? || pay_period.retired_history? || pay_period.parallel_run?

    switch = CompanyModuleSwitch.open.find_by(company_id: pay_period.company_id, key: KEY)
    return [] unless switch

    items = pay_period.payroll_items.financially_reportable.includes(:correction_for_payroll_item,
      employee: [ :employee_w4_elections, :employee_withholding_letters ]).to_a
    employee_ids = items.map(&:employee_id)
    tasks = current_tasks(switch, employee_ids).index_by(&:employee_id)
    pending_ids = EmployeeChangeRequest.w4.pending.where(company_id: pay_period.company_id, employee_id: employee_ids)
      .pluck(:employee_id).to_set
    items.filter_map do |item|
      next if item.employment_type == "contractor" || pending_ids.include?(item.employee_id) ||
        EmployeeDocumentReadiness.replays_original_w4?(item, pay_period)

      employee = item.employee
      task = tasks[employee.id]
      next unless task&.open?

      start_on = task["w4_rehire_on"] || employee.hire_date
      next if start_on && pay_period.pay_date < start_on

      election = employee.w4_election_on(pay_period.pay_date)
      next if election && election.source != "default_withholding"

      "#{employee.full_name}: Using default withholding. No W-4 on file yet."
    end.uniq
  end

  def current(employee)
    switch = CompanyModuleSwitch.open.find_by(company_id: employee.company_id, key: KEY)
    return unless switch

    task = current_tasks(switch, [ employee.id ]).first
    task if task&.open?
  end

  def current_tasks(switch, employee_ids)
    EmployeeHrTask.where(company_id: switch.company_id, employee_id: employee_ids, task_key: COMPLETE, module_switch: switch)
      .joins(<<~SQL.squish)
        LEFT JOIN employee_status_events AS w4_rehire
          ON employee_hr_tasks.source_type = 'status_event' AND employee_hr_tasks.source_id = w4_rehire.id
          AND employee_hr_tasks.company_id = w4_rehire.company_id AND employee_hr_tasks.employee_id = w4_rehire.employee_id
      SQL
      .select("DISTINCT ON (employee_hr_tasks.employee_id) employee_hr_tasks.*, w4_rehire.effective_date AS w4_rehire_on")
      .order(Arel.sql("employee_hr_tasks.employee_id, w4_rehire.effective_date DESC NULLS LAST, w4_rehire.id DESC NULLS LAST, employee_hr_tasks.id DESC"))
  end
end
