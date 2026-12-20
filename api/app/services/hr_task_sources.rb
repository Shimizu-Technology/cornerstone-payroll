# frozen_string_literal: true

module HrTaskSources
  KEY = "hr.checklists"
  module_function

  def enqueue(source, source_type)
    return if Current.view_as_grant || source.company.practice_copy?
    # A pre-engagement contractor gets no checklist until Engage (onboarding
    # spec v5 §10.2), which enqueues employee_created again.
    return if source.is_a?(Employee) && source.w9_intake_pending?

    scoped(source.company_id) do
      switches = CompanyModuleSwitch.open
        .where(company_id: source.company_id, key: [ KEY, CompanyPolicies::TaskSeeder::KEY ])
        .index_by(&:key)
      switch = switches[KEY]
      next unless switch && in_window?(source, switch)

      family_ids = {}
      if HrComplianceTasks.hire_source?(source_type, source)
        family_ids = CompanyModuleSwitch.open.where(company_id: source.company_id, key: HrComplianceTasks::KEYS)
          .order(:id).pluck(:key, :id).to_h
      end
      policies_switch = switches[CompanyPolicies::TaskSeeder::KEY]
      policies_switch_id = policies_switch.id if policies_switch && in_window?(source, policies_switch)
      args = [ source.company_id, switch.id, source_type, source.id ]
      args << family_ids if family_ids.any?
      args << policies_switch_id if policies_switch_id
      SeedHrTasksJob.perform_later(*args)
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

  def seed(company_id, switch_id, type, source_id, family_ids = {}, base_tasks: true, policies_switch_id: nil)
    EmployeeHrTask.transaction do
      company = Company.lock("FOR KEY SHARE").find_by(id: company_id)
      next unless company

      optional = family_ids.keys
      optional += [ CompanyPolicies::TaskSeeder::KEY ] if policies_switch_id
      ModuleSwitch.with_open_family(company, parent_key: KEY, required_keys: [ KEY ], optional_keys: optional) do |switches|
        switch = switches.fetch(KEY)
        next unless switch.id == switch_id

        source = source_scopes(company_id).fetch(type).lock("FOR NO KEY UPDATE").find_by(id: source_id)
        next unless source

        employee = type == "employee_created" ? source : source.employee
        policies_switch = switches[CompanyPolicies::TaskSeeder::KEY]
        verified_policies_switch = if policies_switch_id && policies_switch&.id == policies_switch_id &&
            in_window?(source, policies_switch)
          policies_switch
        end
        if base_tasks && in_window?(source, switch) && !seeded_sources(company_id, type).exists?(source_id: source.id)
          seed_tasks(employee, type, source, switch, policies_switch: verified_policies_switch)
        end
        HrComplianceTasks.seed(employee, type, source, family_ids) if family_ids.any?
      end
    end
  end

  def seed_tasks(employee, type, source, switch, policies_switch: nil)
    if type == "status_event" && source.event_type == "terminated"
      return HrOffboarding.seed!(employee, source, switch)
    end

    HrTaskWriter.seed!(employee: employee, task_key: "onboarding_paperwork",
      source_type: type, source_id: source.id, module_switch_id: switch.id)
    if policies_switch
      CompanyPolicies::TaskSeeder.seed_for_employee!(employee, switch: policies_switch, source: source)
    end
  end

  def source_scopes(company_id)
    status_events = EmployeeStatusEvent.where(company_id: company_id)
    {
      "employee_created" => Employee.where(company_id: company_id).not_w9_intake,
      "status_event" => status_events.where(event_type: "terminated")
        .or(status_events.where(event_type: "reactivated", previous_status: "terminated"))
    }
  end

  def missing_sources(company_id, range = nil)
    source_scopes(company_id).to_h do |type, scope|
      # Each seed transaction creates an anchor, including when all optional
      # items are omitted. Completed anchors still count as seeded.
      scope = scope.where(happened_at(scope).between(range)) if range
      [ type, scope.where.not(id: seeded_sources(company_id, type).select(:source_id)) ]
    end
  end

  def seeded_sources(company_id, type)
    EmployeeHrTask.where(company_id: company_id, source_type: type, task_key: %w[onboarding_paperwork employee_app_access])
  end

  def preview(company_id, from, now: Time.current, key: KEY)
    range = guam_midnight(from)..now
    scopes = key == KEY ? missing_sources(company_id, range) : HrComplianceTasks.missing_sources(company_id, key, range)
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

  def missed_while_on(company_id, key: KEY)
    windows = CompanyModuleSwitch.where(company_id: company_id, key: key).where.not(turned_off_at: nil)
    switches = CompanyModuleSwitch.arel_table
    scopes = key == KEY ? missing_sources(company_id) : HrComplianceTasks.missing_sources(company_id, key)
    scopes.values.sum do |scope|
      at = happened_at(scope)
      window = windows.where(switches[:turned_on_at].lteq(at).and(switches[:turned_off_at].gt(at)))
      scope.where(window.arel.exists).count
    end
  end

  def cutoff(switch)
    switch.catch_up_from ? guam_midnight(switch.catch_up_from) : switch.turned_on_at
  end

  def in_window?(source, switch)
    at = source.is_a?(Employee) ? source.w9_engaged_at || source.created_at : source.created_at
    at >= cutoff(switch) && (!switch.turned_off_at || at < switch.turned_off_at)
  end

  # When a source happened, in SQL; in_window? is the same rule in Ruby. A
  # contractor added for a W-9 request is a hire from Engage, not from the day
  # the row was made.
  def happened_at(scope)
    table = scope.klass.arel_table
    return table[:created_at] unless scope.klass == Employee

    Arel::Nodes::NamedFunction.new("COALESCE", [ table[:w9_engaged_at], table[:created_at] ])
  end

  def guam_midnight(date)
    Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(date.year, date.month, date.day) }
  end
end
