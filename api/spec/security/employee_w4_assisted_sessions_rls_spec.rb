# frozen_string_literal: true

require "rails_helper"

RSpec.describe "employee_w4_assisted_sessions RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, ssn_encrypted: "900-43-3001") }
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "classifies employee_w4_assisted_sessions as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("employee_w4_assisted_sessions")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("employee_w4_assisted_sessions")
  end

  it "isolates employee_w4_assisted_sessions rows by company_id under enforced RLS" do
    now = Time.current
    session = TenantScope.with_company(company_a.id) do
      EmployeeW4AssistedSession.create!(
        company: company_a,
        employee: employee_a,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: admin_a,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest(SecureRandom.urlsafe_base64(24)),
        launch_grant_expires_at: now + 2.minutes,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_clerk_session_id: "sess_rls_a",
        manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_rls_a"),
        device_ip_address: "127.0.0.1",
        device_user_agent: "RSpec",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )
    end

    TenantScope.with_company(company_a.id) do
      expect(EmployeeW4AssistedSession.where(id: session.id).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(EmployeeW4AssistedSession.where(id: session.id).count).to eq(0)
    end
  end
end
