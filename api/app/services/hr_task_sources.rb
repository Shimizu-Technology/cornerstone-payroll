# frozen_string_literal: true

module HrTaskSources
  KEY = "hr.checklists"
  module_function

  def enqueue(source, source_type)
    return if Current.view_as_grant || source.company.practice_copy?

    scoped(source.company_id) do
      switches = CompanyModuleSwitch.open
        .where(company_id: source.company_id, key: [ KEY, CompanyPolicies::TaskSeeder::KEY ])
        .index_by(&:key)
      switch = switches[KEY]
      next unless switch && in_window?(source, switch)

      policies_switch = switches[CompanyPolicies::TaskSeeder::KEY]
      policies_switch_id = policies_switch && in_window?(source, policies_switch) ? policies_switch.id : nil

      if policies_switch_id
        SeedHrTasksJob.perform_later(source.company_id, switch.id, source_type, source.id, policies_switch_id)
      else
        SeedHrTasksJob.perform_later(source.company_id, switch.id, source_type, source.id)
      end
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

  def seed(company_id, switch_id, type, source_id, policies_switch_id: nil)
    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find_by(id: company_id)
      next unless company

      optional = policies_switch_id ? [ CompanyPolicies::TaskSeeder::KEY ] : []
      ModuleSwitch.with_open_family(company, parent_key: KEY, required_keys: [ KEY ], optional_keys: optional) do |switches|
        switch = switches.fetch(KEY)
        next unless switch.id == switch_id

        source = source_scopes(company_id).fetch(type).find_by(id: source_id)
        next unless source && in_window?(source, switch)

        employee = type == "employee_created" ? source : source.employee
        policies_switch = switches[CompanyPolicies::TaskSeeder::KEY]
        verified_policies_switch = if policies_switch_id && policies_switch&.id == policies_switch_id &&
            in_window?(source, policies_switch)
          policies_switch
        end
        seed_tasks(employee, type, source, switch, policies_switch: verified_policies_switch)
      end
    end
  end

  def seed_tasks(employee, type, source, switch, policies_switch: nil)
    HrTaskWriter.seed!(employee: employee, task_key: "onboarding_paperwork",
      source_type: type, source_id: source.id, module_switch_id: switch.id)
    if policies_switch
      CompanyPolicies::TaskSeeder.seed_for_employee!(employee, switch: policies_switch, source: source)
    end
  end

  def source_scopes(company_id)
    {
      "employee_created" => Employee.where(company_id: company_id),
      "status_event" => EmployeeStatusEvent.where(company_id: company_id, event_type: "reactivated", previous_status: "terminated")
    }
  end

  def missing_sources(company_id, range = nil)
    source_scopes(company_id).to_h do |type, scope|
      # Each seed transaction creates an anchor, including when all optional
      # items are omitted. Completed anchors still count as seeded.
      seeded = EmployeeHrTask.where(company_id: company_id, source_type: type,
        task_key: anchor_keys).select(:source_id)
      scope = scope.where(created_at: range) if range
      [ type, scope.where.not(id: seeded) ]
    end
  end

  def anchor_keys
    [ "onboarding_paperwork" ]
  end

  def preview(company_id, from, now: Time.current)
    scopes = missing_sources(company_id, guam_midnight(from)..now)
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
    ModuleSwitch.parse_catch_up_date(raw)
  end

  def missed_while_on(company_id)
    windows = CompanyModuleSwitch.where(company_id: company_id, key: KEY).where.not(turned_off_at: nil)
    switches = CompanyModuleSwitch.arel_table
    missing_sources(company_id).values.sum do |scope|
      created_at = scope.klass.arel_table[:created_at]
      window = windows.where(switches[:turned_on_at].lteq(created_at).and(switches[:turned_off_at].gt(created_at)))
      scope.where(window.arel.exists).count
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
