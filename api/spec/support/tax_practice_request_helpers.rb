# frozen_string_literal: true

# Request spec helpers for Tax Practice staff endpoints (#971): a verified,
# MFA-satisfied Clerk session, an active Tax staff grant, the workspace switch,
# and reads of tax_audit_logs and Payroll audit_logs.
module TaxPracticeRequestHelpers
  def tax_sign_in(user, sid: "sess_tax_practice")
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true,
                "sid" => sid }
    allow_any_instance_of(Api::V1::TaxPractice::BaseController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def tax_grant!(user, organization, tax_role: "employee")
    TenantScope.as_system(reason: "Spec Tax grant") do
      TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: tax_role, status: "active",
        granted_at: Time.current)
    end
  end

  def tax_workspace_on!(organization)
    TenantScope.as_system(reason: "Spec workspace switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
        turned_on_at: Time.current)
    end
  end

  def tax_audit_entries
    TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  def payroll_audit_actions
    TenantScope.as_system(reason: "Read spec Payroll audit entries") { AuditLog.pluck(:action) }
  end

  def as_tax_staff(organization, &)
    TenantScope.with_tax_staff(organization.id, &)
  end
end

RSpec.configure do |config|
  config.include TaxPracticeRequestHelpers, type: :request
  config.include TaxPracticeRequestHelpers, type: :job
end
