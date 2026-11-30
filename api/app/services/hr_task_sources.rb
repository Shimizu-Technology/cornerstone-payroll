# frozen_string_literal: true

module HrTaskSources
  KEY = "hr.checklists"
  module_function

  def enqueue(source, source_type)
    return if Current.view_as_grant

    scoped(source.company_id) do
      switch = CompanyModuleSwitch.open.find_by(company_id: source.company_id, key: KEY)
      next unless switch && in_window?(source, switch)

      SeedHrTasksJob.perform_later(source.company_id, switch.id, source_type, source.id)
    end
  rescue StandardError => error
    Rails.logger.error("[HR task enqueue] #{source_type}=#{source.id} error=#{error.class}")
  end

  def enqueue_catch_up(switch)
    RepairHrTasksJob.perform_later(switch.company_id, switch.id)
  rescue StandardError => error
    Rails.logger.error("[HR catch-up enqueue] switch=#{switch.id} error=#{error.class}")
  end

  def scoped(company_id, &block)
    return yield if TenantScope.current&.mode == "system"

    TenantScope.with_company(company_id, &block)
  end

  def seed(company_id, switch_id, type, source_id)
    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find_by(id: company_id)
      next unless company

      ModuleSwitch.with_open_or_skip(company, KEY) do |switch|
        next unless switch.id == switch_id

        source = source_scopes(company_id).fetch(type).find_by(id: source_id)
        next unless source && in_window?(source, switch)

        employee = type == "employee_created" ? source : source.employee
        seed_tasks(employee, type, source, switch)
      end
    end
  end

  def seed_tasks(employee, type, source, switch)
    HrTaskWriter.seed!(employee: employee, task_key: "onboarding_paperwork",
      source_type: type, source_id: source.id, module_switch_id: switch.id)
  end

  def source_scopes(company_id)
    {
      "employee_created" => Employee.where(company_id: company_id),
      "status_event" => EmployeeStatusEvent.where(company_id: company_id, event_type: "reactivated", previous_status: "terminated")
    }
  end

  def missing_sources(company_id, range)
    source_scopes(company_id).to_h do |type, scope|
      # Each seed transaction creates an anchor, including when all optional
      # items are omitted. Completed anchors still count as seeded.
      seeded = EmployeeHrTask.where(company_id: company_id, source_type: type,
        task_key: anchor_keys).select(:source_id)
      [ type, scope.where(created_at: range).where.not(id: seeded) ]
    end
  end

  def anchor_keys
    [ "onboarding_paperwork" ]
  end

  def preview(company_id, from, now: Time.current)
    scopes = missing_sources(company_id, guam_midnight(from)...now)
    employees = scopes.fetch("employee_created")
    events = scopes.fetch("status_event")
    employee_ids = employees.select(:id)
    event_employee_ids = events.select(:employee_id)
    company_employees = Employee.where(company_id: company_id)
    {
      employees: company_employees.where(id: employee_ids).or(company_employees.where(id: event_employee_ids)).count,
      sources: employees.count + events.count
    }
  end

  def preview_date(raw)
    date = Date.iso8601(raw.to_s)
    today = PayrollBusinessClock.today
    raise Date::Error unless date.between?(today - 60, today)

    date
  rescue Date::Error
    raise ModuleSwitch::Invalid, "Choose a date within the last 60 Guam days"
  end

  def missed_while_on(company_id)
    CompanyModuleSwitch.where(company_id: company_id, key: KEY).where.not(turned_off_at: nil)
      .sum do |switch|
        missing_sources(company_id, switch.turned_on_at...switch.turned_off_at).values.sum(&:count)
      end
  end

  def cutoff(switch)
    switch.catch_up_from ? guam_midnight(switch.catch_up_from) : switch.turned_on_at
  end

  def in_window?(source, switch)
    source.created_at >= cutoff(switch) && (!switch.turned_off_at || source.created_at < switch.turned_off_at)
  end

  def guam_midnight(date)
    Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(date.year, date.month, date.day) }
  end
end
