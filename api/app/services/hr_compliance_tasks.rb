# frozen_string_literal: true

module HrComplianceTasks
  I9_KEY = "hr.i9_dates"
  CSED_KEY = "hr.new_hire_report"
  KEYS = [ I9_KEY, CSED_KEY ].freeze
  ANCHORS = { I9_KEY => "i9_section_2", CSED_KEY => "csed_new_hire_report" }.freeze
  SSN_PATTERN = /(?<!\d)\d{3}[\s-]*\d{2}[\s-]*\d{4}(?!\d)/
  DOCUMENT_NUMBER_PATTERN = /
    \b(?:passport|document|alien\s+registration|uscis|i-94|driver'?s?\s+licen[cs]e)\s*
    (?:number|no\.?|\#|:)\s*[:\#]?\s*[a-z0-9-]*\d[a-z0-9-]*
    |\bA[\s-]?\d{7,9}\b
  /ix

  module_function

  def family_for(task)
    key = HrTaskCatalog.fetch(task.task_key).switch_key
    key if KEYS.include?(key)
  end

  def seed(employee, source_type, source, activation_ids)
    return if employee.contractor?

    span = HrEmploymentSpan.new(employee, source_type == "status_event" ? source : nil)
    activation_ids.each do |key, id|
      ModuleSwitch.with_open_or_skip(employee.company, key) do |activation|
        next unless activation.id == id && HrTaskSources.in_window?(source, activation)

        if key == I9_KEY
          PaperI9Tracking.seed(span, activation)
        elsif !span.event || span.previous_separation
          NewHireReportTracking.seed(span, activation)
        end
      end
    end
  end

  def repair(company_id, parent, activation)
    missing_sources(company_id, activation.key, HrTaskSources.cutoff(activation)..Time.current).each do |type, scope|
      scope.find_each do |source|
        HrTaskSources.seed(company_id, parent.id, type, source.id, { activation.key => activation.id }, base_tasks: false)
      rescue StandardError => error
        Rails.logger.error("[HR compliance repair] #{type}=#{source.id} error=#{error.class}")
      end
    end
  end

  def missing_sources(company_id, key, range = nil)
    employees = Employee.where(company_id: company_id).where.not(employment_type: "contractor")
    HrTaskSources.source_scopes(company_id).to_h do |type, scope|
      scope = type == "employee_created" ? employees : scope.where(employee_id: employees.select(:id))
      if key == CSED_KEY && type == "status_event"
        scope = scope.where(<<~SQL.squish)
          'terminated' = (
            SELECT prior.event_type FROM employee_status_events prior
            WHERE prior.company_id = employee_status_events.company_id
            AND prior.employee_id = employee_status_events.employee_id
            AND (prior.event_type = 'terminated' OR (prior.event_type = 'reactivated' AND prior.previous_status = 'terminated'))
            AND (prior.effective_date, prior.id) < (employee_status_events.effective_date, employee_status_events.id)
            ORDER BY prior.effective_date DESC, prior.id DESC LIMIT 1
          )
        SQL
      end
      seeded = EmployeeHrTask.where(company_id: company_id, source_type: type, task_key: ANCHORS.fetch(key))
      scope = scope.where(created_at: range) if range
      [ type, scope.where.not(id: seeded.select(:source_id)) ]
    end
  end

  def handling(task)
    family_for(task) == I9_KEY ? PaperI9Tracking : NewHireReportTracking
  end

  def date!(input, field, required: false)
    value = input[field]
    return if value.blank? && !required

    return Date.iso8601(value) if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/) && value[0, 4] >= "1900"

    raise Date::Error
  rescue Date::Error
    raise HrTaskWriter::Invalid, "Enter a valid #{field.to_s.humanize.downcase} date"
  end

  def text!(input, field, max: 160, required: false)
    value = input[field]
    return if value.nil? && !required
    if !value.is_a?(String) || value.length > max || (required && value.strip.blank?)
      raise HrTaskWriter::Invalid, "Enter #{field.to_s.humanize.downcase} (up to #{max} characters)"
    end

    value.strip.presence
  end

  def evidence_text!(input, field, **options)
    value = text!(input, field, **options)
    if value&.match?(SSN_PATTERN) || value&.match?(DOCUMENT_NUMBER_PATTERN)
      raise HrTaskWriter::Invalid, "Remove document numbers and Social Security numbers from the record"
    end

    value
  end
end
