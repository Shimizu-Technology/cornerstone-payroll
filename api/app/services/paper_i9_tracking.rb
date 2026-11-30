# frozen_string_literal: true

module PaperI9Tracking
  TAG = "Paper I-9 Section 2 internal target"
  module_function

  def seed(span, activation)
    employee = span.employee
    record = EmployeeI9Record.create_or_find_by!(company_id: employee.company_id, employee_id: employee.id,
      employment_event_id: span.event&.id) do |row|
      row.employment_span_start = span.start_on
      row.first_work_day = span.start_on
      row.form_choice = "new_form" unless span.event
    end

    seed_task(span, activation, "i9_section_1", record.first_work_day, "First work day")
    seed_task(span, activation, "i9_section_2", record.section2_target_on, TAG)
  end

  def seed_task(span, activation, key, due_on, basis)
    HrTaskWriter.seed!(employee: span.employee, task_key: key, source_type: span.source_type, source_id: span.source_id,
      module_switch_id: activation.id, due_on: due_on, due_basis: due_on && basis)
  end

  def record_for(task)
    EmployeeI9Record.find_by(company_id: task.company_id, employee_id: task.employee_id,
      employment_event_id: task.source_type == "status_event" ? task.source_id : nil)
  end

  def payload(task, staff:)
    record = record_for(task)
    return unless record

    common = { first_work_day: record.first_work_day, rehire: record.employment_event_id.present?, form_choice: record.form_choice }
    case task.task_key
    when "i9_section_1"
      common.merge(completed_on: record.section1_completed_on, completed_by_name: record.section1_completed_by_name)
    when "i9_section_2"
      prior = record.prior_i9_record || (record.employment_event_id? && previous_form(record))
      common.merge(expected_short_employment: record.expected_short_employment, target_on: record.section2_target_on,
        completed_on: record.section2_completed_on, completed_by_name: record.section2_completed_by_name,
        supplement_b_completed_on: record.supplement_b_completed_on, reverification_due_on: record.reverification_due_on,
        retain_until: record.retain_until, paper_location: record.paper_location, note: staff ? record.note : nil,
        prior: prior && prior.as_json(only: %i[first_work_day section1_completed_on section2_completed_on]))
    when "i9_reverification"
      common.merge(reverification_due_on: record.reverification_due_on, reverified_on: record.reverified_on)
    end
  end

  def save!(task, input, actor, activation, staff:)
    unless task.open? || task.status == "done"
      raise HrTaskWriter::Invalid, "This paper I-9 task is already closed"
    end

    record = record_for(task) || raise(ActiveRecord::RecordNotFound)
    record.lock!
    case task.task_key
    when "i9_section_1"
      save_section_one!(record, task, input, actor)
    when "i9_section_2"
      save_section_two!(record, task, input, actor, activation, staff: staff)
    when "i9_reverification"
      date = HrComplianceTasks.date!(input, :reverified_on, required: true)
      validate_work_date!(record, date)
      record.update!(reverified_on: date)
      finish(task, actor, "Recorded paper I-9 reverification")
    end
  end

  def save_section_one!(record, task, input, actor)
    raise HrTaskWriter::Invalid, "Choose a new form on the Section 2 task first" unless record.form_choice == "new_form"

    date = HrComplianceTasks.date!(input, :completed_on, required: true)
    validate_completed_date!(date)
    record.update!(section1_completed_on: date,
      section1_completed_by_name: HrComplianceTasks.text!(input, :completed_by_name, required: true))
    finish(task, actor, "Recorded paper I-9 Section 1")
  end

  def save_section_two!(record, task, input, actor, activation, staff:)
    set_form_choice!(record, input[:form_choice], staff)
    record.first_work_day = HrComplianceTasks.date!(input, :first_work_day, required: true)
    record.employment_span_start ||= record.first_work_day
    record.expected_short_employment = input[:expected_short_employment] == true
    record.paper_location = HrComplianceTasks.text!(input, :paper_location)
    record.note = HrComplianceTasks.text!(input, :note, max: 500) if staff
    record.reverification_due_on = HrComplianceTasks.date!(input, :reverification_due_on)
    if record.reverified_on? && record.will_save_change_to_reverification_due_on?
      raise HrTaskWriter::Invalid, "The recorded reverification must stay linked to its original date"
    end

    date = HrComplianceTasks.date!(input, :completed_on,
      required: record.section2_completed_on? || record.supplement_b_completed_on?)
    validate_completed_date!(date) if date
    if record.form_choice == "supplement_b"
      record.supplement_b_completed_on = date if date
    elsif date
      record.section2_completed_on = date
      record.section2_completed_by_name = HrComplianceTasks.text!(input, :completed_by_name, required: true)
    end
    record.save!

    tasks = EmployeeHrTask.where(company_id: task.company_id, employee_id: task.employee_id, source_type: task.source_type,
      source_id: task.source_id, module_switch_id: task.module_switch_id)
    section_one = tasks.find_by(task_key: "i9_section_1")
    if record.form_choice == "supplement_b"
      finish(section_one, actor, "Using Supplement B on the prior paper form", status: "not_applicable") if section_one&.open?
    else
      if section_one&.status == "not_applicable" && section_one.note == "Using Supplement B on the prior paper form"
        HrTaskWriter.reopen!(task: section_one, actor: actor, note: "Using a new paper I-9")
      end
      section_one&.update!(due_on: record.first_work_day, due_basis: "First work day")
    end
    target = record.form_choice == "supplement_b" ? nil : record.section2_target_on
    task.update!(due_on: target, due_basis: target && TAG)
    update_reverification!(record, task, activation, tasks, actor)
    finish(task, actor, "Recorded paper I-9 #{record.form_choice == 'supplement_b' ? 'Supplement B' : 'Section 2'}") if date
  end

  def set_form_choice!(record, choice, staff)
    return unless record.employment_event_id?

    if choice.present? && choice != record.form_choice
      raise ModuleSwitch::Forbidden, "Only Cornerstone can choose the paper form" unless staff
      raise HrTaskWriter::Invalid, "Choose a new paper I-9 or Supplement B" unless %w[new_form supplement_b].include?(choice)

      if record.section1_completed_on? || record.section2_completed_on? || record.supplement_b_completed_on?
        raise HrTaskWriter::Invalid, "The form choice is fixed once completion is recorded"
      end
      record.form_choice = choice
      record.prior_i9_record = previous_form(record)
    end
    raise HrTaskWriter::Invalid, "Cornerstone must choose the paper form for this rehire" unless record.form_choice
    if record.form_choice == "supplement_b" && !record.prior_i9_record
      raise HrTaskWriter::Invalid, "Supplement B requires a tracked prior paper I-9"
    end
  end

  def previous_form(record)
    older = EmployeeI9Record.where(company_id: record.company_id, employee_id: record.employee_id)
      .where.not(form_choice: nil)
    record_event = record.employment_event
    prior_event_ids = EmployeeStatusEvent.where(company_id: record.company_id, employee_id: record.employee_id)
      .where("(effective_date, id) < (?, ?)", record_event.effective_date, record_event.id).select(:id)
    recent = older.where(employment_event_id: prior_event_ids).order(employment_span_start: :desc, employment_event_id: :desc).first ||
      older.find_by(employment_event_id: nil)
    recent&.form_choice == "supplement_b" ? recent.prior_i9_record : recent
  end

  def update_reverification!(record, task, activation, tasks, actor)
    existing = tasks.find_by(task_key: "i9_reverification")
    if record.reverification_due_on
      if existing
        if existing.status == "cancelled" && existing.note == "Paper I-9 reverification date removed"
          HrTaskWriter.reopen!(task: existing, actor: actor, note: "Paper I-9 reverification date restored")
        end
        existing.update!(due_on: record.reverification_due_on, due_basis: "Recorded reverification date")
      else
        seed_task(HrEmploymentSpan.for_task(task), activation, "i9_reverification", record.reverification_due_on,
          "Recorded reverification date")
      end
    elsif existing&.open?
      finish(existing, actor, "Paper I-9 reverification date removed", status: "cancelled")
    end
  end

  def finish(task, actor, note, status: "done")
    HrTaskWriter.complete!(task: task, actor: actor, note: note, status: status) if task.open?
  end

  def validate_completed_date!(date)
    raise HrTaskWriter::Invalid, "Completion cannot be in the future" if date > PayrollBusinessClock.today
  end

  def validate_work_date!(record, date)
    validate_completed_date!(date)
    if record.first_work_day && date < record.first_work_day
      raise HrTaskWriter::Invalid, "Completion cannot be before the first work day"
    end
  end
end
