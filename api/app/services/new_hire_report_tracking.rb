# frozen_string_literal: true

module NewHireReportTracking
  TASK_KEY = "csed_new_hire_report"
  DUE_BASIS = "20 calendar days after the earlier of first compensated day and first day reporting to work"
  MAX_ADDITIONAL_TASKS = 49
  STAFF_REVIEW = "Cornerstone must review reportability for this rehire"
  EARLIER_HIRE_REVIEW = "Cornerstone must review reporting for this earlier hire"
  module_function

  def seed(span, activation)
    employee = span.employee
    owner = CompanyHrTaskOption.find_by(company_id: employee.company_id, task_key: TASK_KEY)&.owner_party
    submitter = activation.checks.find { |check| check["key"] == "submitter" }&.fetch("result", nil)
    owner = submitter.to_s.downcase unless %w[client cornerstone].include?(owner)
    owner = "cornerstone" unless %w[client cornerstone].include?(owner)
    review = if short_separation?(estimated_gap(span))
      STAFF_REVIEW
    elsif span.overdue_at_creation?(20)
      EARLIER_HIRE_REVIEW
    end
    HrTaskWriter.seed!(employee: employee, task_key: TASK_KEY, source_type: span.source_type, source_id: span.source_id,
      module_switch_id: activation.id, owner_party: review ? "cornerstone" : owner, due_basis: review)
  end

  def items_for(task)
    NewHireReportSubmissionItem.where(company_id: task.company_id, employee_hr_task_id: task.id)
  end

  def continuing?(task)
    attempts = items_for(task).where.not(result: nil)
    return attempts.exists? if task.open?

    task.status == "done" && attempts.where(result: "submitted").exists?
  end

  def payload(task, staff:)
    items = items_for(task).includes(:new_hire_report_submission).order(id: :desc).to_a
    draft, latest = items.partition { |item| item.result.nil? }.map(&:first)
    span = HrEmploymentSpan.for_task(task)
    dates = draft || latest
    {
      rehire: span.event.present?,
      previous_separation_on: span.previous_separation&.effective_date,
      first_work_day: dates&.first_work_day, first_compensated_on: dates&.first_compensated_on,
      hire_on: dates&.hire_on,
      days_separated: dates ? days_separated(span, dates.hire_on) : estimated_gap(span),
      separation_estimated: dates.nil? && span.previous_separation.present?,
      can_record_outcome: staff && latest&.result == "submitted",
      attempts: items.filter_map do |item|
        submission = item.new_hire_report_submission
        next unless submission

        { id: item.id, result: item.result, submitted_on: submission.submitted_on,
          channel: submission.channel, submitted_by_name: submission.submitted_by_name,
          reference: submission.reference, hire_on: item.hire_on }
      end
    }
  end

  def save!(task, input, actor, activation, staff:)
    case input[:action]
    when "dates"
      save_dates!(task, input)
    when "submit"
      submit!(task, input, actor, staff: staff, activation: activation)
    when "outcome"
      raise ModuleSwitch::Forbidden, "Only Cornerstone can record agency outcomes" unless staff

      record_outcome!(task, input[:result], actor)
    when "not_reportable"
      raise ModuleSwitch::Forbidden, "Only Cornerstone can determine reportability" unless staff

      note = HrComplianceTasks.evidence_text!(input, :reason, required: true, max: 500)
      HrTaskWriter.complete!(task: task, actor: actor, status: "not_applicable", note: note)
    else
      raise HrTaskWriter::Invalid, "Choose a new-hire reporting action"
    end
  end

  def save_dates!(task, input)
    raise HrTaskWriter::Invalid, "Only open reporting tasks can change hire dates" unless task.open?

    span = HrEmploymentSpan.for_task(task)
    draft = items_for(task).find_or_initialize_by(new_hire_report_submission_id: nil)
    draft.assign_attributes(employment_event: span.event,
      first_work_day: HrComplianceTasks.date!(input, :first_work_day, required: true),
      first_compensated_on: HrComplianceTasks.date!(input, :first_compensated_on, required: true))
    if span.event && (!span.previous_separation || draft.hire_on <= span.previous_separation.effective_date)
      raise HrTaskWriter::Invalid, "The new hire date must follow the prior separation"
    end
    draft.save!
    task.update!(due_on: draft.hire_on + 20, due_basis: DUE_BASIS)
    draft
  end

  def roster(task, activation, staff:)
    eligible_drafts(task, activation, staff: staff).includes(employee_hr_task: :employee).order(:id).limit(MAX_ADDITIONAL_TASKS).map do |item|
      other = item.employee_hr_task
      { id: other.id, lock_version: other.lock_version, employee_name: other.employee.full_name, hire_on: item.hire_on }
    end
  end

  def eligible_drafts(task, activation, staff:)
    attempts = NewHireReportSubmissionItem.where(company_id: task.company_id).where.not(result: nil)
    tasks = EmployeeHrTask.where(company_id: task.company_id,
      task_key: TASK_KEY, status: "open").where.not(id: task.id)
    tasks = HrComplianceTasks.exclude_non_hire_tasks(tasks, task.company_id)
    tasks = tasks.where(module_switch_id: activation.id).or(tasks.where(id: attempts.select(:employee_hr_task_id)))
    tasks = tasks.where(owner_party: "client") unless staff
    NewHireReportSubmissionItem.where(company_id: task.company_id, new_hire_report_submission_id: nil,
      employee_hr_task_id: tasks.select(:id))
  end

  def additional_drafts!(task, activation, selection, staff:)
    return [] if selection.nil?
    unless selection.is_a?(Array) && selection.size <= MAX_ADDITIONAL_TASKS &&
        selection.all? { |entry| (entry.is_a?(Hash) || entry.is_a?(ActionController::Parameters)) && entry[:id].is_a?(Integer) && entry[:lock_version].is_a?(Integer) }
      raise HrTaskWriter::Invalid, "Choose valid employees for this submission"
    end

    versions = selection.to_h { |entry| [ entry[:id], entry[:lock_version] ] }
    drafts = eligible_drafts(task, activation, staff: staff).where(employee_hr_task_id: versions.keys).includes(:employee_hr_task).to_a
    unless drafts.size == versions.size && drafts.all? { |item| versions[item.employee_hr_task_id] == item.employee_hr_task.lock_version }
      raise HrTaskWriter::Conflict, "The reporting roster changed. Reload and select the employees again."
    end
    drafts
  end

  def submit!(task, input, actor, staff:, activation: task.module_switch)
    drafts = [ save_dates!(task, input), *additional_drafts!(task, activation, input[:additional_tasks], staff: staff) ]
    date = HrComplianceTasks.date!(input, :submitted_on, required: true)
    drafts.each do |draft|
      validate_submission!(draft, date, confirmed_short_rehire: staff && input[:confirm_short_rehire] == true)
    end

    submission = NewHireReportSubmission.create!(company_id: task.company_id, submitted_on: date,
      channel: input[:channel], submitted_by_name: HrComplianceTasks.evidence_text!(input, :submitted_by_name, required: true),
      reference: HrComplianceTasks.evidence_text!(input, :reference, required: true), recorded_by: actor)
    drafts.each do |draft|
      draft.update!(new_hire_report_submission: submission, result: "submitted")
      HrTaskWriter.complete!(task: draft.employee_hr_task, actor: actor, note: "Recorded manual Guam new-hire report")
    end
    task.reload
  end

  def validate_submission!(draft, date, confirmed_short_rehire:)
    span = HrEmploymentSpan.for_task(draft.employee_hr_task)
    gap = days_separated(span, draft.hire_on)
    raise HrTaskWriter::Invalid, STAFF_REVIEW if short_separation?(gap) && !confirmed_short_rehire

    unless date.between?(draft.hire_on, PayrollBusinessClock.today)
      raise HrTaskWriter::Invalid, "The submission evidence date must be between every listed hire date and today"
    end
  end

  def record_outcome!(task, result, actor)
    unless %w[accepted rejected resubmit].include?(result)
      raise HrTaskWriter::Invalid, "Choose accepted, rejected or resubmit"
    end

    item = items_for(task).where.not(result: nil).order(id: :desc).first!
    unless task.open? || task.status == "done"
      raise HrTaskWriter::Invalid, "The report's task is already closed"
    end
    if item.result != "submitted" && item.result != result
      raise HrTaskWriter::Invalid, "This submission already has an outcome"
    end
    return if item.result == result

    if %w[rejected resubmit].include?(result)
      HrTaskWriter.reopen!(task: task, actor: actor, note: "Manual Guam new-hire report requires resubmission")
    end
    item.update!(result: result)
  end

  def days_separated(span, hire_on)
    separation = span.previous_separation
    (hire_on - separation.effective_date).to_i - 1 if separation
  end

  def estimated_gap(span)
    days_separated(span, span.start_on) if span.event
  end

  def short_separation?(gap)
    gap && gap < 60
  end
end
