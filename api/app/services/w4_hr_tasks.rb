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
        complete!(employee, on: hire_date) if accepted.exists?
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
    return unless task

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
    return [] unless pay_period.pay_date && ModuleSwitch.on?(pay_period.company, KEY)
    return [] if pay_period.training_baseline? || pay_period.retired_history? || pay_period.parallel_run?

    pay_period.payroll_items.financially_reportable.includes(:employee, :correction_for_payroll_item).filter_map do |item|
      next if item.employment_type == "contractor" || EmployeeDocumentReadiness.replays_original_w4?(item, pay_period)
      employee = item.employee
      task = current(employee)
      next unless task

      start_on = HrEmploymentSpan.for_task(task).start_on
      next if start_on && pay_period.pay_date < start_on
      next if EmployeeChangeRequest.w4.pending.exists?(company_id: task.company_id, employee_id: task.employee_id)

      election = employee.w4_election_on(pay_period.pay_date)
      next if election && election.source != "default_withholding"

      "#{employee.full_name}: Using default withholding. No W-4 on file yet."
    end.uniq
  end

  def current(employee)
    switch = CompanyModuleSwitch.open.find_by(company_id: employee.company_id, key: KEY)
    return unless switch

    EmployeeHrTask.where(company_id: employee.company_id, employee_id: employee.id, task_key: COMPLETE, module_switch: switch)
      .order(created_at: :desc, id: :desc).first&.then { |task| task if task.open? }
  end
end
