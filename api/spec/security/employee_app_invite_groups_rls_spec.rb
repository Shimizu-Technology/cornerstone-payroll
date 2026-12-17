# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee app invite groups RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include EmployeeLinkHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Invite RLS A") }
  let!(:company_b) { create(:company, name: "Invite RLS B") }
  let!(:staff) { create(:user, company: company_a, role: :admin) }
  let!(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, email: "invite.rls@example.test") } }

  before do
    TenantScope.as_system(reason: "Fixture") { enable_employee_app!(company_a) }
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers both tables as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("employee_app_invite_groups", "employee_app_invite_group_results")
  end

  it "imports an older release's group and results as the runtime role" do
    TenantScope.with_company(company_a.id) do
      record = lambda do |action, type, id, metadata|
        AuditLog.record!(user: staff, organization_id: company_a.organization_id, company_id: company_a.id,
          action: action, record_type: type, record_id: id, metadata: metadata)
      end
      queued = record.call(EmployeeAppInviteBatch::QUEUED, "Company", company_a.id,
        { operation: "invite", employee_ids: [ employee.id ], request_key: SecureRandom.uuid, actor_id: staff.id })
      record.call(EmployeeAppInviteBatch::RESULT, "Employee", employee.id, { batch_id: queued.id.to_s, outcome: "sent" })
      record.call(EmployeeAppInviteBatch::FINISHED, "Company", company_a.id, { batch_id: queued.id.to_s })

      expect(EmployeeAppInviteBatch.find(company_a, queued.id).payload).to include(state: "finished", done: 1, sent: 1)
    end
  end

  it "runs a group as the runtime role and hides it from another company" do
    batch = TenantScope.with_company(company_a.id) do
      EmployeeAppInviteBatch.start!(company: company_a, actor: staff, operation: "invite", employee_ids: [ employee.id ],
        request_key: SecureRandom.uuid).first.tap(&:process_slice!)
    end
    TenantScope.with_company(company_a.id) do
      expect(EmployeeAppInviteBatch.find(company_a, batch.id).payload).to include(state: "finished", sent: 1)
    end

    TenantScope.with_company(company_b.id) do
      expect(EmployeeAppInviteGroup.where(id: batch.group.id)).to be_empty
      expect(EmployeeAppInviteGroupResult.where(employee_app_invite_group_id: batch.group.id)).to be_empty
      expect(EmployeeAppInviteGroup.where(id: batch.group.id).update_all(operation: "resend")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          EmployeeAppInviteGroup.create!(company_id: company_a.id, queued_audit_log_id: 1, operation: "invite",
            request_key: SecureRandom.uuid, employee_ids: [ employee.id ], started_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { EmployeeAppInviteGroup.limit(1).load }.to raise_error(TenantScope::MissingContextError, /employee_app_invite_groups/)
    expect { EmployeeAppInviteGroupResult.limit(1).load }.to raise_error(TenantScope::MissingContextError, /employee_app_invite_group_results/)
  end
end
