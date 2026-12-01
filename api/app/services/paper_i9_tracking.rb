# frozen_string_literal: true

module PaperI9Tracking
  TAG = "Paper I-9 Section 2 internal target"
  STAFF_REVIEW = "Cornerstone must review paper I-9 dates for this earlier hire"
  REVERIFICATION_REMOVED = "Paper I-9 reverification date removed"
  module_function

  def seed(span, activation)
    employee = span.employee
    record = EmployeeI9Record.create_or_find_by!(company_id: employee.company_id, employee_id: employee.id,
      employment_event_id: span.event&.id) do |row|
      row.employment_span_start = span.start_on
      row.first_work_day = span.start_on
      row.form_choice = "new_form" unless span.event
    end

    if span.overdue_at_creation?(3)
      %w[i9_section_1 i9_section_2].each do |key|
        seed_task(span, activation, key, nil, STAFF_REVIEW, owner_party: "cornerstone")
      end
    else
      seed_task(span, activation, "i9_section_1", record.first_work_day, record.first_work_day && "First work day")
      seed_task(span, activation, "i9_section_2", record.section2_target_on, record.section2_target_on && TAG)
    end
  end

  def seed_task(span, activation, key, due_on, basis, **options)
    HrTaskWriter.seed!(employee: span.employee, task_key: key, source_type: span.source_type, source_id: span.source_id,
      module_switch_id: activation.id, due_on: due_on, due_basis: basis, **options)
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
      common.merge(expected_short_employment: record.expected_short_employment, target_on: task.due_on,
        completed_on: record.section2_completed_on, completed_by_name: record.section2_completed_by_name,
        supplement_b_completed_on: record.supplement_b_completed_on, reverification_due_on: record.reverification_due_on,
        paper_location: record.paper_location, note: staff ? record.note : nil,
        prior: prior && prior.as_json(only: %i[first_work_day section1_completed_on section2_completed_on]),
        **record.retention_details)
    when "i9_reverification"
      reverified_on = task.status == "done" ? task.completed_on : nil
      common.merge(reverification_due_on: task.due_on, reverified_on: reverified_on)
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
      raise HrTaskWriter::Invalid, "This reverification is already recorded" unless task.open?

      date = HrComplianceTasks.date!(input, :reverified_on, required: true)
      validate_work_date!(record, date)
      if record.reverified_on && date <= record.reverified_on
        raise HrTaskWriter::Invalid, "Enter a completion date after the previous reverification"
      end

      record.update!(reverified_on: date)
      HrTaskWriter.complete!(task: task, actor: actor, note: "Recorded paper I-9 reverification", completed_on: date)
    end
  end

  def save_section_one!(record, task, input, actor)
    raise HrTaskWriter::Invalid, "Choose a new form on the Section 2 task first" unless record.form_choice == "new_form"

    date = HrComplianceTasks.date!(input, :completed_on, required: true)
    validate_completed_date!(date)
    record.update!(section1_completed_on: date,
      section1_completed_by_name: HrComplianceTasks.evidence_text!(input, :completed_by_name, required: true))
    finish(task, actor, "Recorded paper I-9 Section 1")
  end

  def save_section_two!(record, task, input, actor, activation, staff:)
    record.first_work_day = HrComplianceTasks.date!(input, :first_work_day, required: true)
    set_form_choice!(record, input[:form_choice], staff)
    record.employment_span_start ||= record.first_work_day
    record.expected_short_employment = input[:expected_short_employment] == true
    record.paper_location = HrComplianceTasks.evidence_text!(input, :paper_location)
    record.note = HrComplianceTasks.evidence_text!(input, :note, max: 500) if staff
    record.reverification_due_on = HrComplianceTasks.date!(input, :reverification_due_on)

    date = HrComplianceTasks.date!(input, :completed_on,
      required: record.section2_completed_on? || record.supplement_b_completed_on?)
    validate_completed_date!(date) if date
    if record.form_choice == "supplement_b"
      record.supplement_b_completed_on = date if date
    elsif date
      record.section2_completed_on = date
      record.section2_completed_by_name = HrComplianceTasks.evidence_text!(input, :completed_by_name, required: true)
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
      record.prior_i9_record = previous_form(record) if choice == "supplement_b"
      record.prior_i9_record = nil if choice == "new_form"
    end
    raise HrTaskWriter::Invalid, "Cornerstone must choose the paper form for this rehire" unless record.form_choice
    return unless record.form_choice == "supplement_b"

    completed_on = record.prior_i9_record&.section2_completed_on
    unless completed_on
      raise HrTaskWriter::Invalid, "Supplement B requires a prior paper I-9 with Section 2 completed. Use a new form."
    end
    if [ record.employment_event.effective_date, record.first_work_day ].max > completed_on.advance(years: 3)
      raise HrTaskWriter::Invalid, "This rehire is more than three years after the prior Section 2 completion. Use a new form."
    end
  end

  def previous_form(record)
    older = EmployeeI9Record.where(company_id: record.company_id, employee_id: record.employee_id)
      .where.not(form_choice: nil)
    record_event = record.employment_event
    prior_event_ids = HrEmploymentSpan.rehire_events.where(company_id: record.company_id, employee_id: record.employee_id)
      .where("(effective_date, id) < (?, ?)", record_event.effective_date, record_event.id).select(:id)
    recent = older.where(employment_event_id: prior_event_ids).order(employment_span_start: :desc, employment_event_id: :desc).first ||
      older.find_by(employment_event_id: nil)
    recent&.form_choice == "supplement_b" ? recent.prior_i9_record : recent
  end

  def update_reverification!(record, task, activation, tasks, actor)
    existing = tasks.where(task_key: "i9_reverification").order(id: :desc).first
    due_on = record.reverification_due_on
    if due_on
      if existing&.open? || (existing&.status == "cancelled" && existing.note == REVERIFICATION_REMOVED)
        if existing.status == "cancelled"
          HrTaskWriter.reopen!(task: existing, actor: actor, note: "Paper I-9 reverification date restored")
        end
        existing.update!(due_on: due_on)
      elsif existing&.due_on != due_on
        seed_task(HrEmploymentSpan.for_task(task), activation, "i9_reverification", due_on, "Recorded reverification date",
          source_version: existing&.source_version.to_i + 1, owner_party: task.owner_party)
      end
    elsif existing&.open?
      finish(existing, actor, REVERIFICATION_REMOVED, status: "cancelled")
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
