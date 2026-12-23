# frozen_string_literal: true

require "rails_helper"

# p2.03 (#970): every Tax Practice staff endpoint fails closed on isolation,
# refuses View-As, needs MFA and session fencing whatever REQUIRE_MFA says,
# and needs an active per-organization Tax staff grant, read uncached on
# every request, with no role bypass.
RSpec.describe "Api::V1::TaxPractice::Context", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: other_org) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_tp_org_admin") }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_tp_super") }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_tp_admin") }
  let(:tax_only) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tp_tax_only")
  end
  let(:context_path) { "/api/v1/tax_practice/context" }
  let(:admin_path) { "/api/v1/tax_practice/admin_context" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before { RlsDatabase.reset_isolated_runtime_cache! }
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user, fva: [ 0, 0 ], two_factor_enabled: true, act: nil, sid: "sess_tp")
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => fva,
                "two_factor_enabled" => two_factor_enabled, "sid" => sid }
    payload["act"] = act if act
    allow_any_instance_of(Api::V1::TaxPractice::BaseController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def grant!(user, tax_role: "employee", org: organization)
    TenantScope.as_system(reason: "Spec Tax grant") do
      TaxStaffAccessGrant.create!(organization: org, user: user, tax_role: tax_role, status: "active", granted_at: Time.current)
    end
  end

  def workspace_on!(org = organization)
    TenantScope.as_system(reason: "Spec workspace switch") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
        turned_on_at: Time.current)
    end
  end

  def tax_entries
    TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  def payroll_entry_actions
    TenantScope.as_system(reason: "Read spec Payroll audit entries") { AuditLog.pluck(:action) }
  end

  it "refuses a Website editor even with an existing active Tax staff grant" do
    editor = create(:user, company: company, organization: organization, role: :website_editor, clerk_id: "user_editor_stale")
    grant!(editor, tax_role: "admin")
    workspace_on!
    get context_path, headers: sign_in(editor)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("role_not_eligible")
  end

  it "serves a granted, MFA-verified employee inside the Tax staff scope and audits the read in tax_audit_logs only" do
    grant!(tax_only)
    workspace_on!
    scope_seen = nil
    allow_any_instance_of(Api::V1::TaxPractice::ContextController).to receive(:show).and_wrap_original do |original, *args|
      scope_seen = TenantScope.current
      original.call(*args)
    end

    get context_path, headers: sign_in(tax_only)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("organization_id" => organization.id, "user_id" => tax_only.id, "tax_role" => "employee")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(scope_seen.mode).to eq("tax_staff")
    expect(scope_seen.company_id).to be_nil
    entry = tax_entries.last
    expect(entry).to have_attributes(organization_id: organization.id, actor_user_id: tax_only.id, outcome: "success",
      event_category: "read", action: "api/v1/tax_practice/context#show", http_status: 200)
    expect(payroll_entry_actions.grep(/tax_practice/)).to be_empty
  end

  it "says whether the Tax Client Portal is on, so Staff Portal Access stays dark until it is (#990)" do
    grant!(tax_only, tax_role: "admin")
    workspace_on!

    get context_path, headers: sign_in(tax_only)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["client_portal_active"]).to be(false)

    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
    # The switch alone isn't enough: org.tax_practice must be entitled too.
    get context_path, headers: sign_in(tax_only)
    expect(response.parsed_body["client_portal_active"]).to be(false)

    intake_entitle!(organization)
    get context_path, headers: sign_in(tax_only)
    expect(response.parsed_body["client_portal_active"]).to be(true)
  end

  it "says whether Public Personal Tax Intake is on and entitled, so the Intake Match Review queue stays dark until it is (#991)" do
    grant!(tax_only)
    workspace_on!

    get context_path, headers: sign_in(tax_only)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("public_intake_active" => false, "client_portal_active" => false)

    TenantScope.as_system(reason: "Spec public intake switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY,
        turned_on_at: Time.current)
    end
    get context_path, headers: sign_in(tax_only)
    expect(response.parsed_body).to include("public_intake_active" => false, "client_portal_active" => false)

    intake_entitle!(organization)
    get context_path, headers: sign_in(tax_only)
    expect(response.parsed_body).to include("public_intake_active" => true, "client_portal_active" => false)
  end

  it "fails closed with 503 when Tax isolation readiness fails, before authentication" do
    allow(RlsDatabase).to receive(:verify_isolated_runtime!)
      .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")
    grant!(tax_only)
    workspace_on!

    get context_path, headers: sign_in(tax_only)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "tax_isolation_unavailable")

    get context_path
    expect(response).to have_http_status(:service_unavailable)
  end

  it "refuses super_admin, org_admin and Payroll admin without an active grant in the organization, and logs each denial" do
    workspace_on!
    [ super_admin, org_admin, payroll_admin ].each do |user|
      get context_path, headers: sign_in(user)
      expect(response).to have_http_status(:forbidden), "expected 403 for #{user.role}"
      expect(response.parsed_body).to include("code" => "tax_grant_required")
    end

    denials = tax_entries.select { |entry| entry.outcome == "denied" }
    expect(denials.map(&:actor_user_id)).to eq([ super_admin.id, org_admin.id, payroll_admin.id ])
    expect(denials.map(&:organization_id).uniq).to eq([ organization.id ])
    expect(denials.map(&:http_status).uniq).to eq([ 403 ])
  end

  it "admits an org_admin and a super_admin once they hold their own grant" do
    workspace_on!
    grant!(org_admin, tax_role: "admin")
    grant!(super_admin)

    get admin_path, headers: sign_in(org_admin)
    expect(response).to have_http_status(:ok), response.body

    get context_path, headers: sign_in(super_admin)
    expect(response).to have_http_status(:ok), response.body
  end

  it "re-reads the grant on every request, so a revocation takes effect on the next request" do
    grant = grant!(tax_only)
    workspace_on!
    headers = sign_in(tax_only)

    get context_path, headers: headers
    expect(response).to have_http_status(:ok)

    TenantScope.as_system(reason: "Spec revoke") do
      grant.update!(status: "revoked", revoked_at: Time.current, revoked_by: org_admin)
    end
    get context_path, headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")
  end

  it "requires a verified second factor even with REQUIRE_MFA off" do
    grant!(org_admin)
    workspace_on!

    get context_path, headers: sign_in(org_admin, fva: [ 0, -1 ], two_factor_enabled: false)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => MfaPolicy::ENROLLMENT_REQUIRED_CODE)

    get context_path, headers: sign_in(org_admin, fva: [ 0, -1 ], two_factor_enabled: true)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => MfaPolicy::ERROR_CODE)
    expect(tax_entries.map(&:outcome)).to eq(%w[denied denied])
  end

  it "refuses a fenced session and a fenced assisted W-4 facilitator session" do
    grant!(org_admin)
    workspace_on!
    headers = sign_in(org_admin)

    allow(SharedIdentity::SessionFence).to receive(:fenced?).and_return(true)
    get context_path, headers: headers
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to include("code" => "session_predates_reactivation")

    # The shared Clerk authentication already ends a fenced facilitator
    # session (401) before the Tax check runs; either way it never gets in.
    allow(SharedIdentity::SessionFence).to receive(:fenced?).and_return(false)
    allow(W4AssistedSigning).to receive(:facilitator_session_fenced?).and_return(true)
    get context_path, headers: headers
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body).to include("code" => "session_revoked")
  end

  it "refuses View-As and impersonation tokens unconditionally, even for a granted user" do
    grant!(super_admin, tax_role: "admin")
    workspace_on!

    get context_path, headers: sign_in(super_admin).merge(ViewAsGrant::HEADER => "any-token")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_view_as_prohibited")

    get context_path, headers: sign_in(super_admin, act: { "sub" => "user_support" })
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_view_as_prohibited")
    expect(tax_entries.map { |entry| [ entry.outcome, entry.actor_user_id ] }.uniq).to eq([ [ "denied", super_admin.id ] ])
  end

  it "refuses when org.tax_practice.workspace is off" do
    grant!(tax_only)

    get context_path, headers: sign_in(tax_only)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_workspace_off")
  end

  it "refuses non-admin Tax staff on admin-only routes and admits Tax admins" do
    grant!(tax_only, tax_role: "employee")
    grant!(org_admin, tax_role: "admin")
    workspace_on!

    get admin_path, headers: sign_in(tax_only)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_admin_required")
    expect(tax_entries.last).to have_attributes(organization_id: organization.id, outcome: "denied", http_status: 403)

    get admin_path, headers: sign_in(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("tax_role" => "admin")
  end

  it "never lets X-Organization-Id reach another organization without a grant there" do
    grant!(org_admin)
    workspace_on!
    workspace_on!(other_org)

    get context_path, headers: sign_in(org_admin).merge("X-Organization-Id" => other_org.id.to_s)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "organization_forbidden")

    grant!(super_admin)
    get context_path, headers: sign_in(super_admin).merge("X-Organization-Id" => other_org.id.to_s)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")
  end

  describe "denials from the shared Clerk callbacks (#970 review)" do
    def payroll_audit_count
      TenantScope.as_system(reason: "Count spec Payroll audit entries") { AuditLog.count }
    end

    def with_require_mfa(value)
      ENV["REQUIRE_MFA"] = value
      yield
    ensure
      ENV["REQUIRE_MFA"] = "false"
    end

    before do
      workspace_on!
      grant!(tax_only)
      grant!(org_admin)
    end

    it "logs a tax_only MFA denial in tax_audit_logs only, with REQUIRE_MFA off" do
      expect(MfaPolicy).not_to receive(:record_denial!)
      expect {
        get context_path, headers: sign_in(tax_only, fva: [ 0, -1 ], two_factor_enabled: false)
      }.not_to change { payroll_audit_count }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => MfaPolicy::ENROLLMENT_REQUIRED_CODE)
      expect(tax_entries.last).to have_attributes(outcome: "denied", http_status: 403, actor_user_id: tax_only.id,
        organization_id: organization.id, event_category: "security")
    end

    it "logs an org_admin MFA denial in tax_audit_logs only, with REQUIRE_MFA on" do
      with_require_mfa("true") do
        expect(MfaPolicy).not_to receive(:record_denial!)
        expect {
          get context_path, headers: sign_in(org_admin, fva: [ 0, -1 ], two_factor_enabled: true)
        }.not_to change { payroll_audit_count }
      end

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => MfaPolicy::ERROR_CODE)
      expect(tax_entries.last).to have_attributes(outcome: "denied", actor_user_id: org_admin.id, organization_id: organization.id)
    end

    it "refuses an un-MFA'd View-As or act session as View-As, in tax_audit_logs only, with REQUIRE_MFA on" do
      with_require_mfa("true") do
        expect(MfaPolicy).not_to receive(:record_denial!)
        expect {
          get context_path, headers: sign_in(org_admin, fva: [ 0, -1 ], two_factor_enabled: false).merge(ViewAsGrant::HEADER => "token")
          expect(response.parsed_body).to include("code" => "tax_view_as_prohibited")
          get context_path, headers: sign_in(org_admin, fva: [ 0, -1 ], two_factor_enabled: false, act: { "sub" => "user_support" })
          expect(response.parsed_body).to include("code" => "tax_view_as_prohibited")
        }.not_to change { payroll_audit_count }
      end

      expect(tax_entries.last(2).map { |entry| [ entry.outcome, entry.http_status, entry.actor_user_id ] })
        .to eq([ [ "denied", 403, org_admin.id ], [ "denied", 403, org_admin.id ] ])
    end

    it "logs a fenced tax_only session in tax_audit_logs instead of exiting silently" do
      allow(SharedIdentity::SessionFence).to receive(:fenced?).and_return(true)
      expect {
        get context_path, headers: sign_in(tax_only)
      }.not_to change { payroll_audit_count }

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to include("code" => "session_predates_reactivation")
      expect(tax_entries.last).to have_attributes(outcome: "denied", http_status: 401, actor_user_id: tax_only.id,
        organization_id: organization.id)
    end

    it "logs a fenced assisted W-4 facilitator session in tax_audit_logs" do
      allow(W4AssistedSigning).to receive(:facilitator_session_fenced?).and_return(true)

      get context_path, headers: sign_in(org_admin)

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to include("code" => "session_revoked")
      expect(tax_entries.last).to have_attributes(outcome: "denied", http_status: 401, actor_user_id: org_admin.id)
    end

    it "still refuses a fenced non-tax_only session in the Tax session check" do
      allow(SharedIdentity::SessionFence).to receive(:fenced?).and_return(true)

      get context_path, headers: sign_in(org_admin)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "session_predates_reactivation")
      expect(tax_entries.last).to have_attributes(outcome: "denied", http_status: 403, actor_user_id: org_admin.id)
    end
  end
end
