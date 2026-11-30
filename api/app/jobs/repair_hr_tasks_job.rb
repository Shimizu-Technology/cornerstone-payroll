# frozen_string_literal: true

class RepairHrTasksJob < ApplicationJob
  def perform(company_id = nil, switch_id = nil)
    if company_id && switch_id
      return HrTaskSources.scoped(company_id) { repair_catch_up(company_id, switch_id) }
    end

    active = TenantScope.as_system(reason: "Discover active HR checklist switches") do
      companies = Company.where.not(id: Company.test_workspace.not_demo.select(:id))
      CompanyModuleSwitch.open.where(key: HrTaskSources::KEY, company_id: companies.select(:id)).pluck(:company_id, :id)
    end
    active.each do |company_id, switch_id|
      HrTaskSources.scoped(company_id) { repair(company_id, switch_id) }
    end
  end

  private

  def repair_catch_up(company_id, switch_id)
    switch = CompanyModuleSwitch.open.find_by(id: switch_id, company_id: company_id)
    return unless switch

    if switch.key == HrTaskSources::KEY
      repair(company_id, switch_id, include_families: false)
    else
      parent = CompanyModuleSwitch.open.find_by(company_id: company_id, key: HrTaskSources::KEY)
      HrComplianceTasks.repair(company_id, parent, switch) if parent && !switch.company.practice_copy?
    end
  end

  def repair(company_id, switch_id, include_families: true)
    switch = CompanyModuleSwitch.open.find_by(id: switch_id, company_id: company_id)
    return unless switch && !switch.company.practice_copy?

    if include_families
      CompanyModuleSwitch.open.where(company_id: company_id, key: HrComplianceTasks::KEYS).find_each do |activation|
        HrComplianceTasks.repair(company_id, switch, activation)
      end
    end

    policies_switch = CompanyModuleSwitch.open.find_by(company_id: company_id, key: CompanyPolicies::TaskSeeder::KEY)

    HrTaskSources.missing_sources(company_id, HrTaskSources.cutoff(switch)..Time.current).each do |type, sources|
      sources.find_each do |source|
        policies_switch_id = if policies_switch && HrTaskSources.in_window?(source, policies_switch)
          policies_switch.id
        end
        HrTaskSources.seed(company_id, switch_id, type, source.id, policies_switch_id: policies_switch_id)
      rescue StandardError => error
        Rails.logger.error("[HR task repair] #{type}=#{source.id} error=#{error.class}")
      end
    end
  end
end
