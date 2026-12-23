# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::TaxStaffAccessGrants", type: :request do
  let(:organization) { create(:organization, name: "Cornerstone Firm") }
  let(:other_org) { create(:organization, name: "Other Firm") }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: other_org) }

  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee) }
  let(:tax_only_user) { create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_only_1") }
  let(:other_org_user) { create(:user, organization: other_org, company: other_company, role: :tax_only) }

  let(:actor) { org_admin }

  include TaxStaffStepUpHelpers

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    supply_fresh_second_factor!
  end

  describe "authorization" do
    it "denies managers, accountants, clients, portal_employees, and tax_only users" do
      [ manager, accountant, client_user, portal_employee, tax_only_user ].each do |denied_user|
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(denied_user)

        get "/api/v1/admin/tax_staff_access_grants"
        expect(response).to have_http_status(:forbidden), "expected 403 for #{denied_user.role}"

        post "/api/v1/admin/tax_staff_access_grants", params: { user_id: tax_only_user.id, tax_role: "employee" }
        expect(response).to have_http_status(:forbidden), "expected 403 on create for #{denied_user.role}"
      end
    end

    it "refuses requests while viewing as another user" do
      grant = instance_double(ViewAsGrant, company_id: company.id)
      allow(Current).to receive(:view_as_grant).and_return(grant)

      get "/api/v1/admin/tax_staff_access_grants"
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
    end

    it "refuses writes during WriteMaintenance" do
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: tax_only_user.id, tax_role: "admin" }
      expect(response).to have_http_status(:service_unavailable)
    end
  end

  describe "grant lifecycle and auditing" do
    it "grants, lists, updates, and revokes a grant with AuditLog entries" do
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: tax_only_user.id,
        tax_role: "employee",
        tax_user_id: 901,
        metadata: { ticket: "p-tax-staff-1.01" }
      }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")
      expect(response.parsed_body.dig("data", "tax_role")).to eq("employee")
      expect(response.parsed_body.dig("data", "status")).to eq("active")
      expect(AuditLog.where(action: "tax_staff_access_grants#granted", record_id: grant_id)).to exist

      # Duplicate active grant returns 409 conflict.
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: tax_only_user.id,
        tax_role: "admin"
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("active_grant_exists")

      # List returns the grant and org switch state (OFF by default).
      get "/api/v1/admin/tax_staff_access_grants"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["tax_staff_shared_login_enabled"]).to be(false)
      expect(response.parsed_body.fetch("data").pluck("id")).to include(grant_id)

      # Update tax_role.
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "admin", tax_user_id: 902 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "tax_role")).to eq("admin")
      expect(response.parsed_body.dig("data", "tax_user_id")).to eq(902)
      expect(AuditLog.where(action: "tax_staff_access_grants#updated", record_id: grant_id).count).to eq(1)

      # No-op updates (empty payload or identical values) do not write duplicate audit rows.
      expect do
        patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: {}
      end.not_to change { AuditLog.where(action: "tax_staff_access_grants#updated", record_id: grant_id).count }
      expect(response).to have_http_status(:ok)

      expect do
        patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "admin", tax_user_id: 902 }
      end.not_to change { AuditLog.where(action: "tax_staff_access_grants#updated", record_id: grant_id).count }
      expect(response).to have_http_status(:ok)

      # Revoke.
      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "Completed seasonal engagement" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "status")).to eq("revoked")
      expect(response.parsed_body.dig("data", "revocation_reason")).to eq("Completed seasonal engagement")
      expect(AuditLog.where(action: "tax_staff_access_grants#revoked", record_id: grant_id)).to exist

      # Revoking again or updating a revoked grant fails with 422.
      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke"
      expect(response).to have_http_status(:unprocessable_content)
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "employee" }
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "prevents cross-organization grant creation and cross-organization access" do
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: other_org_user.id,
        tax_role: "employee"
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("cross_organization_user")

      get "/api/v1/admin/tax_staff_access_grants", params: { organization_id: other_org.id }
      expect(response).to have_http_status(:forbidden)
    end

    it "rejects active tax_user_id collisions on create and update (including RecordNotUnique race) with 409 tax_user_already_bound" do
      second_tax_user = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_only_2")

      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: tax_only_user.id,
        tax_role: "admin",
        tax_user_id: 5050
      }
      expect(response).to have_http_status(:created)
      first_grant_id = response.parsed_body.dig("data", "id")

      # Collision on create returns 409 tax_user_already_bound.
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: second_tax_user.id,
        tax_role: "employee",
        tax_user_id: 5050
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_user_already_bound")

      # Create second grant without tax_user_id, then try to update into collision.
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: second_tax_user.id,
        tax_role: "employee"
      }
      expect(response).to have_http_status(:created)
      second_grant_id = response.parsed_body.dig("data", "id")

      patch "/api/v1/admin/tax_staff_access_grants/#{second_grant_id}", params: { tax_user_id: 5050 }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_user_already_bound")

      # Simulated concurrent DB unique index race also returns 409 tax_user_already_bound.
      allow_any_instance_of(TaxStaffAccessGrant).to receive(:update!).and_raise(
        ActiveRecord::RecordNotUnique.new('PG::UniqueViolation: ERROR: duplicate key value violates unique constraint "idx_tax_staff_access_grants_one_active_per_tax_user"')
      )
      patch "/api/v1/admin/tax_staff_access_grants/#{second_grant_id}", params: { tax_user_id: 6060 }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_user_already_bound")

      # Revoking the first grant frees tax_user_id for rebinding.
      allow_any_instance_of(TaxStaffAccessGrant).to receive(:update!).and_call_original
      post "/api/v1/admin/tax_staff_access_grants/#{first_grant_id}/revoke"
      expect(response).to have_http_status(:ok)

      patch "/api/v1/admin/tax_staff_access_grants/#{second_grant_id}", params: { tax_user_id: 5050 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "tax_user_id")).to eq(5050)
    end

    it "refuses granting Tax staff access to client and reserved employee roles with 422 role_not_eligible" do
      reserved_employee = create(:user, organization: organization, company: company, role: :employee)
      time_supervisor = create(:user, organization: organization, company: company, role: :time_supervisor)
      portal_employee = create(:user, organization: organization, company: company, role: :portal_employee)

      editor = create(:user, organization: organization, company: company, role: :website_editor)
      [ client_user, reserved_employee, time_supervisor, portal_employee, editor ].each do |ineligible_user|
        post "/api/v1/admin/tax_staff_access_grants", params: {
          user_id: ineligible_user.id,
          tax_role: "employee"
        }
        expect(response).to have_http_status(:unprocessable_content), "expected 422 for #{ineligible_user.role}"
        expect(response.parsed_body["code"]).to eq("role_not_eligible")
      end
    end
  end

  describe "organization tax_staff_shared_login_enabled settings endpoint" do
    let(:fresh_second_factor_claims) do
      {
        "sub" => org_admin.clerk_id,
        "iat" => Time.current.to_i,
        "fva" => [ 0, 0 ],
        "two_factor_enabled" => true
      }
    end

    before do
      allow_any_instance_of(Api::V1::Admin::TaxStaffAccessGrantsController)
        .to receive(:update_settings).and_wrap_original do |original, *args|
          controller = original.receiver
          if controller.instance_variable_get(:@clerk_token_payload).nil? && controller.send(:auth_disabled?)
            controller.instance_variable_set(:@clerk_token_payload, fresh_second_factor_claims)
          end
          original.call(*args)
        end
    end

    it "denies non-org-admin roles and cross-organization org_admins" do
      legacy_admin = create(:user, organization: organization, company: company, role: :admin)
      [ legacy_admin, manager, accountant, client_user, portal_employee, tax_only_user ].each do |denied_user|
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(denied_user)

        patch "/api/v1/admin/tax_staff_access_grants/settings", params: { tax_staff_shared_login_enabled: true }
        expect(response).to have_http_status(:forbidden), "expected 403 for #{denied_user.role}"
        expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
      end

      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(org_admin)
      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        organization_id: other_org.id,
        tax_staff_shared_login_enabled: true
      }
      expect(response).to have_http_status(:forbidden)
      expect(other_org.reload.tax_staff_shared_login_enabled?).to be(false)
    end

    it "delegates to org.tax_staff_shared_login, keeps switch and column synchronized, requires off-reason, and writes security AuditLogs" do
      expect(organization.tax_staff_shared_login_enabled?).to be(false)

      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        tax_staff_shared_login_enabled: true,
        reason: "Enable shared Tax staff entrance for pilot"
      }
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
      expect(response.parsed_body.dig("data", "tax_staff_shared_login_enabled")).to be(true)
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)

      open_switch = OrganizationModuleSwitch.for_organization(organization)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).open.sole
      expect(response.parsed_body.dig("data", "open_switch_id")).to eq(open_switch.id)

      enable_log = AuditLog.where(action: "organization_module_switch#turned_on", record_id: open_switch.id).order(:id).last
      expect(enable_log).to have_attributes(
        organization_id: organization.id,
        company_id: nil,
        record_type: "OrganizationModuleSwitch",
        event_category: "security",
        user_id: org_admin.id
      )
      expect(enable_log.metadata).to include(
        "switch_key" => OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
        "switch_id" => open_switch.id,
        "before_values" => { "on" => false, "tax_staff_shared_login_enabled" => false },
        "after_values" => { "on" => true, "tax_staff_shared_login_enabled" => true },
        "reason" => "Enable shared Tax staff entrance for pilot"
      )

      # Disabling without a reason is refused with 422.
      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        tax_staff_shared_login_enabled: false
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)
      expect(open_switch.reload).to be_open

      # Stale expected_id is refused with 409.
      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        tax_staff_shared_login_enabled: false,
        expected_id: open_switch.id + 999,
        reason: "Stale disable attempt"
      }
      expect(response).to have_http_status(:conflict)
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)

      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        tax_staff_shared_login_enabled: false,
        reason: "Disable shared login"
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "tax_staff_shared_login_enabled")).to be(false)
      expect(response.parsed_body.dig("data", "open_switch_id")).to be_nil
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(open_switch.reload).not_to be_open
      expect(open_switch.off_reason).to eq("Disable shared login")

      disable_log = AuditLog.where(action: "organization_module_switch#turned_off", record_id: open_switch.id).order(:id).last
      expect(disable_log.metadata).to include(
        "switch_key" => OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
        "switch_id" => open_switch.id,
        "before_values" => { "on" => true, "tax_staff_shared_login_enabled" => true },
        "after_values" => { "on" => false, "tax_staff_shared_login_enabled" => false },
        "reason" => "Disable shared login",
        "off_reason" => "Disable shared login"
      )
    end

    it "enforces org.tax_practice entitlement when enforced while allowing advisory organizations" do
      OrganizationEntitlement.create!(
        organization: organization,
        effective_on: PayrollBusinessClock.today,
        version: 1,
        enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops],
        reason: "Enforce without tax practice"
      )

      patch "/api/v1/admin/tax_staff_access_grants/settings", params: {
        tax_staff_shared_login_enabled: true
      }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("module_not_entitled")
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(OrganizationModuleSwitch.for_organization(organization)).to be_empty
    end

    it "blocks settings mutations while a contained workspace (demo or practice copy) is selected" do
      demo = create(:company,
        organization: organization,
        payroll_environment: "live",
        demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tax-settings-demo" })
      practice = create(:company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_source_company: company,
        migration_rehearsal_status: "ready")

      [ demo, practice ].each do |contained|
        patch "/api/v1/admin/tax_staff_access_grants/settings",
          params: { tax_staff_shared_login_enabled: true },
          headers: { "X-Company-Id" => contained.id.to_s }
        expect(response).to have_http_status(:forbidden), contained.name
        expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)
      end
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
    end

    it "requires fresh second-factor step-up verification when turning on, blocks Clerk act impersonation, and allows turning off without step-up" do
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original
      org_admin.update!(clerk_id: "user_org_admin_stepup_1")

      # Stale second factor -> 403 reverification-error when turning ON.
      allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(
        "sub" => org_admin.clerk_id,
        "iat" => Time.current.to_i,
        "fva" => [ 25, 25 ],
        "two_factor_enabled" => true
      )
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: true },
        headers: { "Authorization" => "Bearer fake.stale.token" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)

      # Clerk impersonation ("act" claim) is refused even with fresh factors.
      allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(
        "sub" => org_admin.clerk_id,
        "iat" => Time.current.to_i,
        "fva" => [ 0, 0 ],
        "two_factor_enabled" => true,
        "act" => { "sub" => "user_support_impersonator" }
      )
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: true },
        headers: { "Authorization" => "Bearer fake.act.token" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to include("Exit Sign in as")
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)

      # Fresh second factor -> succeeds turning ON.
      allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(
        "sub" => org_admin.clerk_id,
        "iat" => Time.current.to_i,
        "fva" => [ 0, 0 ],
        "two_factor_enabled" => true
      )
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: true },
        headers: { "Authorization" => "Bearer fake.fresh.token" }
      expect(response).to have_http_status(:ok)
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)

      # Turning OFF (kill switch) succeeds even with stale factor, provided a reason is supplied.
      allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(
        "sub" => org_admin.clerk_id,
        "iat" => Time.current.to_i,
        "fva" => [ 25, 25 ],
        "two_factor_enabled" => true
      )
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: false, reason: "Emergency kill switch" },
        headers: { "Authorization" => "Bearer fake.stale.token" }
      expect(response).to have_http_status(:ok)
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
    end
  end

  describe "isolation between Tax grants and Payroll roles / employee links" do
    it "refuses changing a user's role to client while they have an active TaxStaffAccessGrant" do
      staff = create(:user, organization: organization, company: company, role: :accountant)
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "employee",
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "client", company_ids: [ company.id ] } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("active_tax_staff_grant_exists")
      expect(staff.reload.role).to eq("accountant")

      # Succeeds once the Tax grant is revoked.
      grant.update!(status: "revoked", revoked_by: org_admin, revoked_at: Time.current)
      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "client", company_ids: [ company.id ] } }
      expect(response).to have_http_status(:ok)
      expect(staff.reload.role).to eq("client")
    end

    it "allows changing a user's role to tax_only while keeping their self-only employee link, clearing company_id and company_assignments" do
      staff = create(:user, organization: organization, company: company, role: :accountant)
      create(:company_assignment, user: staff, company: company)
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "employee",
        tax_user_id: 9123,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )
      emp = create(:employee, company: company)
      link = EmployeeAccountLink.create!(user: staff, company: company, employee: emp, status: "active", activated_at: 1.day.ago)

      # Still refuses Payroll client assignments when moving to tax_only.
      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "tax_only", company_ids: [ company.id ] } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_only_cannot_have_company_assignments")
      expect(staff.reload.role).to eq("accountant")

      # Transitioning to tax_only keeps the self-only employee link and drops Payroll company access.
      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:ok)
      expect(staff.reload).to have_attributes(role: "tax_only", company_id: nil)
      expect(staff.company_assignments).to be_empty
      expect(staff.accessible_company_ids).to eq([])
      expect(link.reload).to be_active
    end

    it "leaves Payroll roles, company assignments, and employee links intact when revoking a Tax grant" do
      dual_user = create(:user, organization: organization, company: company, role: :accountant)
      assignment = create(:company_assignment, user: dual_user, company: company)
      emp = create(:employee, company: company)
      link = EmployeeAccountLink.create!(user: dual_user, company: company, employee: emp, status: "active", activated_at: 1.day.ago)

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: dual_user.id, tax_role: "employee" }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")

      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "Tax-only revoke" }
      expect(response).to have_http_status(:ok)

      expect(dual_user.reload.role).to eq("accountant")
      expect(dual_user.active?).to be(true)
      expect(assignment.reload).to be_persisted
      expect(link.reload).to be_active
    end

    it "rejects stale expected_updated_at on standalone grant update with 409 stale_tax_staff_access_grant" do
      staff = create(:user, organization: organization, company: company, role: :accountant)
      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: staff.id, tax_role: "employee", tax_user_id: 7101 }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")
      initial_updated_at = response.parsed_body.dig("data", "updated_at")

      # Another admin updates the grant first.
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: {
        tax_staff_access_grant: { tax_role: "admin", expected_updated_at: initial_updated_at }
      }
      expect(response).to have_http_status(:ok)
      fresh_updated_at = response.parsed_body.dig("data", "updated_at")

      # Stale update using initial_updated_at is rejected with 409.
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: {
        tax_staff_access_grant: { tax_role: "employee", expected_updated_at: initial_updated_at }
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_tax_staff_access_grant")
      expect(TaxStaffAccessGrant.find(grant_id).tax_role).to eq("admin")

      # Update with fresh_updated_at succeeds.
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: {
        tax_staff_access_grant: { tax_role: "employee", expected_updated_at: fresh_updated_at }
      }
      expect(response).to have_http_status(:ok)
      expect(TaxStaffAccessGrant.find(grant_id).tax_role).to eq("employee")
    end

    it "rejects out-of-range bigint tax_user_id on create and update with 422 invalid_tax_user_id" do
      staff = create(:user, organization: organization, company: company, role: :accountant)
      overflow_id = "9223372036854775808"

      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: staff.id,
        tax_role: "employee",
        tax_user_id: overflow_id
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_tax_user_id")

      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: staff.id,
        tax_role: "employee",
        tax_user_id: 7201
      }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")

      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: {
        tax_staff_access_grant: { tax_user_id: overflow_id }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_tax_user_id")
      expect(TaxStaffAccessGrant.find(grant_id).tax_user_id).to eq(7201)
    end

    it "leaves an active Tax grant intact when changing a Payroll staff user to tax_only while granting zero Payroll access" do
      staff = create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_dual_to_tax")
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "admin",
        tax_user_id: 9124,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:ok)

      staff.reload
      expect(staff.role).to eq("tax_only")
      expect(staff.accessible_company_ids).to eq([])
      expect(staff.staff_member?).to be(false)
      expect(StaffRolePolicy.capabilities_for(staff)).to eq([])
      expect(grant.reload).to be_active

      # tax_only user can read /api/v1/auth/me with zero company/employee/pay details,
      # and is denied 403 on Payroll admin, client, finance, and ActionCable ticket endpoints.
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(staff)

      get "/api/v1/auth/me"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["roles"]).to eq("staff" => false, "client" => false, "employee_links_count" => 0, "tax_staff" => true,
        "tax_workspace_active" => false, "tax_client_links_count" => 0)
      expect(body["user"]).to include(
        "role" => "tax_only",
        "company_id" => nil,
        "company_name" => nil,
        "home_company_id" => nil,
        "assigned_company_ids" => [],
        "capabilities" => [],
        "company_capabilities" => {}
      )
      expect(body["features"]).to be_nil

      get "/api/v1/admin/employees"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/finance_books"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/finance_overview"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/client/employees"
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/cable_ticket", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:forbidden)

      # A Tax-only login is refused Payroll's company list outright (#970).
      get "/api/v1/companies"
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_only_payroll_forbidden")
    end
  end

  describe "real Clerk JWT enforcement for tax_only users" do
    let(:rsa_key) { OpenSSL::PKey::RSA.generate(2048) }
    let(:kid) { "tax-only-jwt-kid" }
    let(:jwk_hash) { JWT::JWK.new(rsa_key, kid).export.stringify_keys }
    let(:issuer) { "https://clerk.payroll.example.test" }
    let(:origin) { "https://payroll.example.test" }

    def mint_console_jwt(sub:, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_console_1")
      payload = {
        "sub" => sub,
        "iss" => issuer,
        "azp" => origin,
        "sid" => sid,
        "iat" => Time.current.to_i,
        "nbf" => 1.minute.ago.to_i,
        "exp" => 5.minutes.from_now.to_i,
        "fva" => fva,
        "two_factor_enabled" => two_factor_enabled
      }
      JWT.encode(payload, rsa_key, "RS256", { kid: kid })
    end

    around do |example|
      saved = ENV.to_h.slice("CLERK_ISSUER", "CLERK_AUTHORIZED_PARTIES", "REQUIRE_MFA")
      ENV["CLERK_ISSUER"] = issuer
      ENV["CLERK_AUTHORIZED_PARTIES"] = origin
      ENV["REQUIRE_MFA"] = "false"
      example.run
    ensure
      %w[CLERK_ISSUER CLERK_AUTHORIZED_PARTIES REQUIRE_MFA].each { |k| ENV[k] = saved[k] }
    end

    before do
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original
      allow_any_instance_of(ClerkTokenVerifier).to receive(:fetch_jwks).and_return([ jwk_hash ])
    end

    it "requires MFA for tax_only even when REQUIRE_MFA is false (denying /auth/me without user payload and 403 on other routes)" do
      no_mfa_token = mint_console_jwt(sub: tax_only_user.clerk_id, fva: [ 0, -1 ], two_factor_enabled: false)
      headers = { "Authorization" => "Bearer #{no_mfa_token}" }

      # AuthController#render_mfa_required answers 200 recovery-only (no user payload) on /auth/me
      # and audits authentication#mfa_required_denied.
      expect do
        get "/api/v1/auth/me", headers: headers
      end.to change(AuditLog.where(action: "authentication#mfa_required_denied"), :count).by(1)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(
        "mfa_required" => true,
        "mfa_verified" => false,
        "code" => "mfa_enrollment_required",
        "error" => MfaPolicy::ENROLLMENT_REQUIRED_MESSAGE
      )

      # Non-bootstrap Payroll endpoints enforce MfaEnforceable -> 403 Forbidden.
      get "/api/v1/companies", headers: headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

      post "/api/v1/cable_ticket", headers: headers.merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

      # With verified second factor, /auth/me returns mfa_verified: true.
      mfa_token = mint_console_jwt(sub: tax_only_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      get "/api/v1/auth/me", headers: { "Authorization" => "Bearer #{mfa_token}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("mfa_required" => true, "mfa_verified" => true)
      expect(response.parsed_body.dig("user", "role")).to eq("tax_only")
    end

    it "allows tax_only users on /api/v1/employee/* only for their own active link under MFA while denying other links and off modules" do
      emp = create(:employee, company: company)
      other_emp = create(:employee, company: company)
      other_user = create(:user, organization: organization, company: company, role: :portal_employee)
      link = EmployeeAccountLink.create!(user: tax_only_user, company: company, employee: emp, status: "active", activated_at: 1.day.ago)
      other_link = EmployeeAccountLink.create!(user: other_user, company: company, employee: other_emp, status: "active", activated_at: 1.day.ago)
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(true)

      # Without verified MFA, employee portal endpoints return 403.
      no_mfa_token = mint_console_jwt(sub: tax_only_user.clerk_id, fva: [ 0, -1 ], two_factor_enabled: false)
      get "/api/v1/employee/links", headers: { "Authorization" => "Bearer #{no_mfa_token}" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

      mfa_token = mint_console_jwt(sub: tax_only_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      headers = { "Authorization" => "Bearer #{mfa_token}", "X-Employee-Link-Id" => link.id.to_s }

      get "/api/v1/employee/links", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links").map { |row| row["id"] }).to eq([ link.id ])

      get "/api/v1/employee/context", headers: headers
      expect(response).to have_http_status(:ok)

      # Phone clock stays off for non-demo companies.
      get "/api/v1/employee/clock", headers: headers
      expect(response).to have_http_status(:not_found)

      # Another employee's link is strictly refused.
      get "/api/v1/employee/context", headers: { "Authorization" => "Bearer #{mfa_token}", "X-Employee-Link-Id" => other_link.id.to_s }
      expect(response).to have_http_status(:not_found)
    end

    it "fences reactivated tax_only console sessions while not querying Clerk sessions for reactivated Payroll staff" do
      clerk_service = instance_double(ClerkInvitationService)
      allow(ClerkInvitationService).to receive(:new).and_return(clerk_service)

      tax_only_user.update!(active: false)
      tax_only_user.update!(active: true)
      old_ms = ((tax_only_user.reload.deactivated_at - 1.minute).to_r * 1000).floor
      allow(clerk_service).to receive(:fetch_session).with("sess_tax_old").and_return(
        "id" => "sess_tax_old",
        "user_id" => tax_only_user.clerk_id,
        "created_at" => old_ms
      )

      get "/api/v1/auth/me", headers: {
        "Authorization" => "Bearer #{mint_console_jwt(sub: tax_only_user.clerk_id, sid: 'sess_tax_old')}"
      }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("session_predates_reactivation")

      # Reactivated Payroll staff (accountant) does NOT trigger Clerk GET /sessions on Payroll console.
      accountant.update!(clerk_id: "user_acct_console_1")
      accountant.update!(active: false)
      accountant.update!(active: true)
      expect(clerk_service).not_to receive(:fetch_session).with("sess_acct_console")

      get "/api/v1/auth/me", headers: {
        "Authorization" => "Bearer #{mint_console_jwt(sub: accountant.clerk_id, sid: 'sess_acct_console', fva: [ 0, -1 ], two_factor_enabled: false)}"
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("user", "id")).to eq(accountant.id)
    end
  end
end
