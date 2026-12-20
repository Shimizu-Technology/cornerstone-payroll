# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Time-lock grants RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { demo_company_for(create(:organization), "grant-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "grant-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:accountant_a) { create(:user, role: :accountant, organization: company_a.organization, company: company_a) }

  before do
    CompanyAssignment.create!(user: accountant_a, company: company_a)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def refuses(sql, message)
    expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
      .to raise_error(ActiveRecord::StatementInvalid, message)
  end

  it "registers the table as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_lock_grants")
  end

  it "isolates grants by company and keeps them revoke-only for the runtime role" do
    id = TenantScope.with_company(company_a.id) do
      grant = Timekeeping::LockGrants.new(company: company_a, actor: admin_a).grant!(user_id: accountant_a.id, reason: "Locks this client")
      expect(Timekeeping::LockAuthority.allowed?(user: accountant_a, company: company_a)).to be(true)

      refuses("DELETE FROM timekeeping_lock_grants WHERE id = #{grant[:id]}", /cannot be deleted; revoke them instead/)
      refuses("UPDATE timekeeping_lock_grants SET expires_at = now() + interval '9 years' WHERE id = #{grant[:id]}", /facts are immutable/)
      refuses("UPDATE timekeeping_lock_grants SET user_id = #{admin_a.id} WHERE id = #{grant[:id]}", /facts are immutable/)
      grant[:id].to_i
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingLockGrant.where(id: id)).to be_empty
      expect(Timekeeping::LockAuthority.active_grant(accountant_a, company_a, kind: "staff")).to be_nil
      refuses(<<~SQL, /row-level security/)
        INSERT INTO timekeeping_lock_grants (company_id, user_id, grantee_kind, grant_reason, granted_by_user_id, granted_at, created_at, updated_at)
        VALUES (#{company_a.id}, #{accountant_a.id}, 'staff', 'x', #{admin_a.id}, now(), now(), now())
      SQL
    end
    expect { TimekeepingLockGrant.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_lock_grants/)

    TenantScope.with_company(company_a.id) do
      Timekeeping::LockGrants.new(company: company_a, actor: admin_a).revoke!(grant_id: id, reason: "Moved teams")
      refuses("UPDATE timekeeping_lock_grants SET revoked_at = NULL, revoked_by_user_id = NULL, revocation_reason = NULL WHERE id = #{id}",
        /cannot be modified or reactivated/)
    end
  end
end
