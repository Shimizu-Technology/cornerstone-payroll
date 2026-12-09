# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Organizations::ModuleSwitches", type: :request do
  let(:organization) { create(:organization, name: "Cornerstone Firm") }
  let(:other_org) { create(:organization, name: "Other Firm") }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: other_org) }

  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_org_sw_super") }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_org_sw_admin") }
  let(:admin) { create(:user, organization: organization, company: company, role: :admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant) }
  let(:tax_only) { create(:user, organization: organization, company: company, role: :tax_only) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee) }

  let(:index_path) { "/api/v1/admin/organizations/#{organization.id}/module_switches" }

  def update_path(key, org: organization)
    "/api/v1/admin/organizations/#{org.id}/module_switches/#{key}"
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def sign_in_with_clerk(user, fva: [ 0, 0 ], two_factor_enabled: true, act: nil)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original
    payload = {
      "sub" => user.clerk_id,
      "iat" => Time.current.to_i,
      "fva" => fva,
      "two_factor_enabled" => two_factor_enabled
    }
    payload["act"] = act if act
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  def switch_item(key)
    response.parsed_body.fetch("module_switches").find { |row| row.fetch("key") == key }
  end

  describe "GET /api/v1/admin/organizations/:id/module_switches" do
    it "returns status, readiness, and entitlement state for all organization switch keys with private no-store caching" do
      sign_in(org_admin)

      get index_path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store

      body = response.parsed_body
      expect(body).to include(
        "organization_id" => organization.id,
        "organization_name" => organization.name,
        "enforcement_mode" => "advisory"
      )
      # Tax Practice switches stay hidden until the organization could use them (#970).
      expect(body.fetch("module_switches").pluck("key")).to eq(OrganizationModuleSwitch::KEYS - OrganizationModuleSwitch::TAX_PRACTICE_KEYS)

      expect(switch_item("org.firm_ops.enabled")).to include(
        "on" => false,
        "open_switch_id" => nil,
        "expected_id" => nil,
        "turned_on_at" => nil,
        "owning_module" => "org.firm_ops",
        "entitled" => false,
        "permitted" => true,
        "enforcement_mode" => "advisory",
        "second_factor_required" => false,
        "checks" => {},
        "ready" => true
      )
      expect(switch_item("org.tax_staff_shared_login")).to include(
        "on" => false,
        "open_switch_id" => nil,
        "expected_id" => nil,
        "owning_module" => "org.tax_practice",
        "entitled" => false,
        "permitted" => true,
        "enforcement_mode" => "advisory",
        "second_factor_required" => true,
        "ready" => true
      )
    end
  end

  describe "authorization, tenant scoping, View-As, and contained workspace safety" do
    it "allows super_admin and org_admin, and refuses plain admin, manager, accountant, tax_only, client, and portal_employee" do
      [ admin, manager, accountant, tax_only, client_user, portal_employee ].each do |denied_user|
        sign_in(denied_user)

        get index_path
        expect(response).to have_http_status(:forbidden), "expected 403 on GET for #{denied_user.role}"
        expect_no_store

        patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
        expect(response).to have_http_status(:forbidden), "expected 403 on PATCH for #{denied_user.role}"
        expect_no_store
      end

      sign_in(super_admin)
      get "/api/v1/admin/organizations/#{other_org.id}/module_switches"
      expect(response).to have_http_status(:ok)
      patch update_path("org.firm_ops.enabled", org: other_org), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:ok)
      expect(switch_item("org.firm_ops.enabled")).to include("on" => true)
    end

    it "refuses cross-organization requests, mismatched X-Organization-Id headers, and invalid organization IDs" do
      sign_in(org_admin)

      get "/api/v1/admin/organizations/#{other_org.id}/module_switches"
      expect(response).to have_http_status(:forbidden)
      expect_no_store

      patch update_path("org.firm_ops.enabled", org: other_org), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect_no_store

      patch update_path("org.firm_ops.enabled"),
        params: { on: true, expected_id: nil },
        headers: { "X-Organization-Id" => other_org.id.to_s },
        as: :json
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/organizations/0/module_switches"
      expect(response).to have_http_status(:not_found)

      sign_in(super_admin)
      get "/api/v1/admin/organizations/#{Organization.maximum(:id).to_i + 999}/module_switches"
      expect(response).to have_http_status(:not_found)
    end

    it "refuses View-As sessions with 403 view_as_forbidden" do
      sign_in(org_admin)
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))

      get index_path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")

      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
    end

    it "blocks mutations while a demo company or practice copy is selected while allowing read-only GET" do
      demo = create(:company,
        organization: organization,
        payroll_environment: "live",
        demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "org-sw-demo" })
      practice = create(:company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_source_company: company,
        migration_rehearsal_status: "ready")
      sign_in(org_admin)

      [ demo, practice ].each do |contained|
        headers = { "X-Company-Id" => contained.id.to_s }

        get index_path, headers: headers
        expect(response).to have_http_status(:ok), contained.name

        patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden), contained.name
        expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)
      end

      expect(OrganizationModuleSwitch.for_organization(organization)).to be_empty
    end
  end

  describe "lifecycle, optimistic concurrency, readiness, entitlements, step-up, and single-writer sync" do
    it "toggles org.firm_ops.enabled on and off with expected_id, required off_reason, readiness checks, and insert-only AuditLog" do
      sign_in(org_admin)

      # Missing expected_id -> 422.
      patch update_path("org.firm_ops.enabled"), params: { on: true }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      # Stale expected_id while off -> 409.
      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: 999_999 }, as: :json
      expect(response).to have_http_status(:conflict)

      # Valid turn-on.
      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      switch_data = response.parsed_body.fetch("module_switch")
      expect(switch_data).to include("key" => "org.firm_ops.enabled", "on" => true)
      switch_id = switch_data.fetch("open_switch_id")
      expect(switch_data.fetch("expected_id")).to eq(switch_id)
      expect(switch_data.fetch("checks")).to include(
        "organization_active" => include("status" => "passed"),
        "default_finance_book" => include("status" => "passed")
      )

      on_audit = AuditLog.where(action: "organization_module_switch#turned_on", record_id: switch_id).sole
      expect(on_audit).to have_attributes(
        organization_id: organization.id,
        company_id: nil,
        record_type: "OrganizationModuleSwitch",
        event_category: "configuration",
        user_id: org_admin.id
      )
      expect(on_audit.metadata).to include(
        "switch_key" => "org.firm_ops.enabled",
        "switch_id" => switch_id,
        "before_values" => { "on" => false },
        "after_values" => { "on" => true }
      )

      # Concurrent turn-on with nil expected_id -> 409 Conflict.
      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:conflict)

      # Turn-off without reason -> 422.
      patch update_path("org.firm_ops.enabled"), params: { on: false, expected_id: switch_id, reason: "   " }, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      # Turn-off with wrong expected_id -> 409.
      patch update_path("org.firm_ops.enabled"), params: { on: false, expected_id: switch_id + 1, reason: "Pause" }, as: :json
      expect(response).to have_http_status(:conflict)

      # Turn-off with valid expected_id and reason -> 200.
      patch update_path("org.firm_ops.enabled"), params: { on: false, expected_id: switch_id, reason: "Pause Firm Ops pilot" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("module_switch")).to include(
        "on" => false,
        "open_switch_id" => nil,
        "expected_id" => nil
      )

      off_audit = AuditLog.where(action: "organization_module_switch#turned_off", record_id: switch_id).sole
      expect(off_audit).to have_attributes(organization_id: organization.id, company_id: nil)
      expect(off_audit.metadata).to include(
        "switch_key" => "org.firm_ops.enabled",
        "switch_id" => switch_id,
        "before_values" => { "on" => true },
        "after_values" => { "on" => false },
        "reason" => "Pause Firm Ops pilot",
        "off_reason" => "Pause Firm Ops pilot"
      )
    end

    it "fails readiness checks when the organization is inactive or missing an active default finance book" do
      sign_in(super_admin)
      inactive_org = create(:organization, status: "inactive")

      patch update_path("org.firm_ops.enabled", org: inactive_org), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("organization_module_not_ready")
      expect(response.parsed_body.fetch("failing_checks").pluck("key")).to include("organization_active")

      organization.finance_books.where(kind: "organization", is_default: true).update_all(active: false)
      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("organization_module_not_ready")
      expect(response.parsed_body.fetch("failing_checks").pluck("key")).to include("default_finance_book")
    end

    it "enforces owning-module entitlements when enforced and allows advisory organizations without disruption" do
      sign_in(org_admin)

      # Advisory organization lacking org.firm_ops is still allowed.
      advisory = OrganizationEntitlement.create!(
        organization: organization,
        effective_on: PayrollBusinessClock.today,
        version: 1,
        enforcement_mode: "advisory",
        enabled_module_keys: [],
        reason: "Advisory baseline"
      )

      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:ok), response.body
      open_id = response.parsed_body.dig("module_switch", "open_switch_id")

      patch update_path("org.firm_ops.enabled"), params: { on: false, expected_id: open_id, reason: "Reset for enforced check" }, as: :json
      expect(response).to have_http_status(:ok)

      # Flip to enforced without org.firm_ops -> 403 module_not_entitled.
      advisory.update!(superseded_at: Time.current)
      enforced_none = OrganizationEntitlement.create!(
        organization: organization,
        effective_on: PayrollBusinessClock.today,
        version: 2,
        enforcement_mode: "enforced",
        enabled_module_keys: [],
        reason: "Enforce without org.firm_ops"
      )

      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "code" => "module_not_entitled",
        "module_key" => "org.firm_ops",
        "switch_key" => "org.firm_ops.enabled"
      )

      # Grant org.firm_ops -> turn-on succeeds.
      enforced_none.update!(superseded_at: Time.current)
      OrganizationEntitlement.create!(
        organization: organization,
        effective_on: PayrollBusinessClock.today,
        version: 3,
        enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops],
        reason: "Entitle Firm Operations"
      )

      patch update_path("org.firm_ops.enabled"), params: { on: true, expected_id: nil }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("module_switch")).to include("on" => true, "entitled" => true, "enforcement_mode" => "enforced")
    end

    it "requires fresh second-factor step-up, blocks Clerk act impersonation, and keeps org.tax_staff_shared_login atomically synchronized across both endpoints" do
      # Unenrolled -> 403 mfa_enrollment_required.
      headers = sign_in_with_clerk(org_admin, fva: [ 0, -1 ], two_factor_enabled: false)
      patch update_path("org.tax_staff_shared_login"), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)

      # Enrolled but stale second factor -> 403 reverification-error (second_factor).
      headers = sign_in_with_clerk(org_admin, fva: [ 0, 15 ], two_factor_enabled: true)
      patch update_path("org.tax_staff_shared_login"), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      # Clerk act impersonation -> 403 forbidden even with fresh second factor.
      headers = sign_in_with_clerk(org_admin, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" })
      patch update_path("org.tax_staff_shared_login"), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to include("Exit Sign in as")

      # Fresh second factor -> turns ON org.tax_staff_shared_login and flips organizations.tax_staff_shared_login_enabled to true.
      headers = sign_in_with_clerk(org_admin, fva: [ 15, 0 ], two_factor_enabled: true)
      patch update_path("org.tax_staff_shared_login"), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      switch_id = response.parsed_body.dig("module_switch", "open_switch_id")
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)
      expect(OrganizationModuleSwitch.find(switch_id)).to be_open

      # Turn OFF via the delegated tax_staff_access_grants/settings endpoint (stale factor allowed as kill switch)
      # closes the exact same switch row and flips organizations.tax_staff_shared_login_enabled to false.
      stale_headers = sign_in_with_clerk(org_admin, fva: [ 30, 30 ], two_factor_enabled: true)
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: false, expected_id: switch_id, reason: "Close via delegated settings" },
        headers: stale_headers,
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(OrganizationModuleSwitch.find(switch_id)).not_to be_open
      expect(OrganizationModuleSwitch.find(switch_id).off_reason).to eq("Close via delegated settings")

      # Turn ON via delegated settings endpoint, then turn OFF via module_switches endpoint.
      fresh_headers = sign_in_with_clerk(org_admin, fva: [ 0, 0 ], two_factor_enabled: true)
      patch "/api/v1/admin/tax_staff_access_grants/settings",
        params: { tax_staff_shared_login_enabled: true },
        headers: fresh_headers,
        as: :json
      expect(response).to have_http_status(:ok), response.body
      reopened_id = response.parsed_body.dig("data", "open_switch_id")
      expect(reopened_id).to be_present
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)

      patch update_path("org.tax_staff_shared_login"),
        params: { on: false, expected_id: reopened_id, reason: "Close via org switches endpoint" },
        headers: stale_headers,
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(OrganizationModuleSwitch.find(reopened_id)).not_to be_open
    end
  end
end
