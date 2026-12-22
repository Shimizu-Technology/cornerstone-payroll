# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Self-approval grants RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { demo_company_for(create(:organization), "self-appr-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "self-appr-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:approver_a) { create(:user, role: :manager, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def refuses(sql, message)
    expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
      .to raise_error(ActiveRecord::StatementInvalid, message)
  end

  it "registers the table as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_self_approval_grants")
  end

  it "isolates grants by company and keeps them revoke-only for the runtime role" do
    id = TenantScope.with_company(company_a.id) do
      grant = create(:timekeeping_self_approval_grant, company: company_a, user: approver_a, granted_by_user: admin_a)
      expect(Timekeeping::SelfApproval.permitted?(company: company_a, actor: approver_a)).to be(true)

      refuses("DELETE FROM timekeeping_self_approval_grants WHERE id = #{grant.id}", /cannot be deleted; revoke them instead/)
      refuses("UPDATE timekeeping_self_approval_grants SET user_id = #{admin_a.id} WHERE id = #{grant.id}", /facts are immutable/)
      refuses("UPDATE timekeeping_self_approval_grants SET grant_reason = 'changed' WHERE id = #{grant.id}", /facts are immutable/)
      refuses(<<~SQL, /tk_self_approval_grants_not_self_check/)
        INSERT INTO timekeeping_self_approval_grants (company_id, user_id, grant_reason, granted_by_user_id, granted_at, created_at, updated_at)
        VALUES (#{company_a.id}, #{admin_a.id}, 'x', #{admin_a.id}, now(), now(), now())
      SQL
      grant.id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingSelfApprovalGrant.where(id: id)).to be_empty
      expect(Timekeeping::SelfApproval.permitted?(company: company_a, actor: approver_a)).to be(false)
      refuses(<<~SQL, /row-level security/)
        INSERT INTO timekeeping_self_approval_grants (company_id, user_id, grant_reason, granted_by_user_id, granted_at, created_at, updated_at)
        VALUES (#{company_a.id}, #{approver_a.id}, 'x', #{admin_a.id}, now(), now(), now())
      SQL
    end
    expect { TimekeepingSelfApprovalGrant.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_self_approval_grants/)

    TenantScope.with_company(company_a.id) do
      TimekeepingSelfApprovalGrant.find(id).update!(revoked_at: Time.current, revoked_by_user: admin_a, revocation_reason: "Second approver hired")
      expect(Timekeeping::SelfApproval.permitted?(company: company_a, actor: approver_a)).to be(false)
      refuses("UPDATE timekeeping_self_approval_grants SET revoked_at = NULL, revoked_by_user_id = NULL, revocation_reason = NULL WHERE id = #{id}",
        /cannot be modified or reactivated/)
    end
  end
end
