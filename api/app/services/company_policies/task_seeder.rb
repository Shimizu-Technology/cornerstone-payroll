# frozen_string_literal: true

module CompanyPolicies
  module TaskSeeder
    KEY = "hr.policies"
    module_function

    def seed_for_version!(version, switch:)
      policy = version.company_policy
      return 0 unless policy.active?

      covered = HrAudienceRule.employees_scope(policy.company_id, policy.audience_rule)
      already_done_ids = already_acknowledged_employee_ids(policy, version)
      due_on = PayrollBusinessClock.date_for(version.published_at) + policy.ack_due_days
      due_basis = "#{policy.title} (#{version.version_label}) — paper acknowledgment due #{policy.ack_due_days} days from publication"

      seeded = 0
      covered.where.not(id: already_done_ids).find_each do |employee|
        task = HrTaskWriter.seed!(
          employee: employee,
          task_key: "policy_ack",
          source_type: "policy_version",
          source_id: version.id,
          source_version: version.version_number,
          module_switch_id: switch.id,
          owner_party: policy.owner_party,
          due_on: due_on,
          due_basis: due_basis
        )
        seeded += 1 if task
      end
      seeded
    end

    def seed_for_employee!(employee)
      return 0 unless employee&.status == "active"
      return 0 if Current.view_as_grant || employee.company.practice_copy?

      ModuleSwitch.with_open_or_skip(employee.company, KEY) do |switch|
        seeded = 0
        CompanyPolicy.where(company_id: employee.company_id, status: "active").includes(:versions).find_each do |policy|
          next unless HrAudienceRule.matches?(employee, policy.audience_rule)

          version = policy.latest_version
          next unless version
          next if employee_already_acknowledged?(employee, policy, version)

          due_on = PayrollBusinessClock.today + policy.ack_due_days
          due_basis = "#{policy.title} (#{version.version_label}) — paper acknowledgment due #{policy.ack_due_days} days from hire"
          task = HrTaskWriter.seed!(
            employee: employee,
            task_key: "policy_ack",
            source_type: "policy_version",
            source_id: version.id,
            source_version: version.version_number,
            module_switch_id: switch.id,
            owner_party: policy.owner_party,
            due_on: due_on,
            due_basis: due_basis
          )
          seeded += 1 if task
        end
        seeded
      end || 0
    end

    def already_acknowledged_employee_ids(policy, version)
      if version.requires_reacknowledgment?
        PolicyAcknowledgment.where(company_id: policy.company_id, company_policy_version_id: version.id).select(:employee_id)
      else
        version_ids = CompanyPolicyVersion.where(company_id: policy.company_id, company_policy_id: policy.id).select(:id)
        PolicyAcknowledgment.where(company_id: policy.company_id, company_policy_version_id: version_ids).select(:employee_id)
      end
    end

    def employee_already_acknowledged?(employee, policy, version)
      if version.requires_reacknowledgment?
        PolicyAcknowledgment.exists?(company_id: policy.company_id, company_policy_version_id: version.id, employee_id: employee.id)
      else
        version_ids = CompanyPolicyVersion.where(company_id: policy.company_id, company_policy_id: policy.id).select(:id)
        PolicyAcknowledgment.exists?(company_id: policy.company_id, company_policy_version_id: version_ids, employee_id: employee.id)
      end
    end
  end
end
