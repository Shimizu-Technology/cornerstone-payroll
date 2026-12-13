# frozen_string_literal: true

require "rails_helper"

# p2.03 (#970): platform-admin counsel clearance records and the
# org.tax_practice.* switches they gate.
RSpec.describe "Api::V1::Admin::Organizations::ComplianceClearances", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_cc_super") }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_cc_org_admin") }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_cc_admin") }
  let(:clearances_path) { "/api/v1/admin/organizations/#{organization.id}/compliance_clearances" }
  let(:counsel) { OrganizationComplianceClearance::TAX_PRACTICE_COUNSEL }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user, fva: [ 0, 0 ], two_factor_enabled: true, act: nil)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => fva, "two_factor_enabled" => two_factor_enabled }
    payload["act"] = act if act
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def entitle_tax_practice!(org = organization)
    TenantScope.as_system(reason: "Spec Tax Practice entitlement") do
      OrganizationEntitlement.create!(organization: org, effective_on: PayrollBusinessClock.today, version: 1,
        enforcement_mode: "enforced", enabled_module_keys: %w[org.tax_practice], reason: "Spec Tax Practice")
    end
  end

  def audit_actions
    TenantScope.as_system(reason: "Read spec audit") { AuditLog.where(organization_id: organization.id).pluck(:action) }
  end

  describe "clearance records" do
    it "lets only a platform admin with a fresh second factor grant and revoke, auditing both" do
      [ org_admin, payroll_admin ].each do |user|
        headers = sign_in(user)
        get clearances_path, headers: headers
        expect(response).to have_http_status(:forbidden)
        post clearances_path, params: { kind: counsel, reason: "Counsel memo" }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden)
      end

      post clearances_path, params: { kind: counsel, reason: "Counsel memo" }, headers: sign_in(super_admin, fva: [ 0, 30 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      post clearances_path, params: { kind: counsel, reason: "Counsel memo" },
        headers: sign_in(super_admin, act: { "sub" => "user_support" }), as: :json
      expect(response).to have_http_status(:forbidden)

      headers = sign_in(super_admin)
      post clearances_path, params: { kind: counsel, reason: "Counsel memo 2026-12-01", reference_note: "gate-p4-a1" },
        headers: headers, as: :json
      expect(response).to have_http_status(:created), response.body
      clearance_id = response.parsed_body.dig("data", "id")
      expect(response.parsed_body["data"]).to include("kind" => counsel, "active" => true, "granted_by_id" => super_admin.id)

      post clearances_path, params: { kind: counsel, reason: "Again" }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict)

      post "#{clearances_path}/#{clearance_id}/revoke", params: {}, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      post "#{clearances_path}/#{clearance_id}/revoke", params: { revoke_reason: "Engagement ended" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["data"]).to include("active" => false, "revoked_by_id" => super_admin.id)

      get clearances_path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["data"].size).to eq(1)
      expect(audit_actions).to include("organization_compliance_clearance#granted", "organization_compliance_clearance#revoked")
    end

    it "refuses an unknown kind and a blank reason" do
      headers = sign_in(super_admin)
      post clearances_path, params: { kind: "something_else", reason: "x" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post clearances_path, params: { kind: counsel, reason: "  " }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "org.tax_practice.* switches" do
    let(:switch_path) { ->(key) { "/api/v1/admin/organizations/#{organization.id}/module_switches/#{key}" } }

    before do
      entitle_tax_practice!
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)
    end

    def failing_checks
      response.parsed_body.fetch("failing_checks").pluck("key")
    end

    # The Tax Practice timekeeping master (p4.05) is listed only once it is on.
    let(:listed_tax_keys) { OrganizationModuleSwitch::TAX_PRACTICE_KEYS - [ OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY ] }

    it "registers the three keys under org.tax_practice and shows them off with their readiness checks" do
      expect(PlatformModuleCatalog.switch_keys_for(:organization_module_switch)).to include(*OrganizationModuleSwitch::TAX_PRACTICE_KEYS)
      OrganizationModuleSwitch::TAX_PRACTICE_KEYS.each do |key|
        expect(PlatformModuleCatalog.owning_module(key)).to eq("org.tax_practice")
        expect(PlatformModuleCatalog.enforcement_scope_for_switch(key)).to eq(:organization)
      end

      get "/api/v1/admin/organizations/#{organization.id}/module_switches", headers: sign_in(org_admin)
      expect(response).to have_http_status(:ok), response.body
      items = response.parsed_body.fetch("module_switches").index_by { |item| item["key"] }
      expect(items).not_to have_key(OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY)
      listed_tax_keys.each do |key|
        expect(items.fetch(key)).to include("on" => false, "ready" => false, "second_factor_required" => true)
        expect(items.fetch(key).fetch("readiness_checks").pluck("key"))
          .to include("tax_isolation_ready", "org_admin_mfa_enrolled", "tax_practice_counsel_clearance")
      end
    end

    it "refuses every Tax switch on a non-demo organization until counsel clearance exists, then turns each on" do
      organization.update!(portal_host_label: "cc-spec-firm")
      headers = sign_in(org_admin)
      OrganizationModuleSwitch::TAX_PRACTICE_KEYS.each do |key|
        patch switch_path.call(key), params: { on: true, expected_id: nil }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content), response.body
        # The timekeeping master (p4.05) also needs the workspace on first.
        expected = [ "tax_practice_counsel_clearance" ]
        expected << "tax_practice_workspace_on" if key == OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY
        expect(failing_checks).to eq(expected)
      end

      OrganizationComplianceClearanceService.grant!(organization, kind: counsel, actor: super_admin, reason: "Counsel memo",
        session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })

      OrganizationModuleSwitch::TAX_PRACTICE_KEYS.each do |key|
        patch switch_path.call(key), params: { on: true, expected_id: nil }, headers: headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("module_switch", "checks", "tax_practice_counsel_clearance", "status")).to eq("passed")
      end
    end

    it "requires isolation readiness and an organization admin with two-step sign-in" do
      OrganizationComplianceClearanceService.grant!(organization, kind: counsel, actor: super_admin, reason: "Counsel memo",
        session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
      headers = sign_in(org_admin)
      key = OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY

      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "no")
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:not_enrolled)
      patch switch_path.call(key), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(failing_checks).to contain_exactly("tax_isolation_ready", "org_admin_mfa_enrolled")

      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:unknown)
      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_call_original
      patch switch_path.call(key), params: { on: true, expected_id: nil }, headers: headers, as: :json
      expect(failing_checks).to eq([ "org_admin_mfa_enrolled" ])
    end

    it "exempts a demo organization from counsel clearance" do
      demo_org = create(:organization, demo: true)
      demo_company = create(:company, organization: demo_org)
      demo_admin = create(:user, organization: demo_org, company: demo_company, role: :org_admin, clerk_id: "user_cc_demo_admin")
      entitle_tax_practice!(demo_org)

      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY}",
        params: { on: true, expected_id: nil }, headers: sign_in(demo_admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("module_switch", "checks", "tax_practice_counsel_clearance", "detail"))
        .to include("Demo organizations")
    end

    it "keeps live organizations blocked without a real scanner or Tax storage while allowing immutable demo organizations to turn on the workspace" do
      OrganizationComplianceClearanceService.grant!(organization, kind: counsel, actor: super_admin, reason: "Counsel memo",
        session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
      demo_org = create(:organization, demo: true)
      demo_company = create(:company, organization: demo_org)
      demo_admin = create(:user, organization: demo_org, company: demo_company, role: :org_admin, clerk_id: "user_cc_demo_readiness")
      entitle_tax_practice!(demo_org)
      key = OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY

      original_allow_noop = TaxDocumentScanner.allow_noop
      TaxDocumentScanner.allow_noop = false
      allow(TaxDocumentStorage).to receive(:configuration_failure).and_return("Tax document storage isn't configured")

      # Live organization stays blocked on both scanner and storage checks even with counsel clearance, isolation and MFA.
      patch switch_path.call(key), params: { on: true, expected_id: nil }, headers: sign_in(org_admin), as: :json
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(failing_checks).to contain_exactly("tax_malware_scanner_ready", "tax_document_storage_ready")

      # Immutable demo organization can turn on the workspace and records the paused-upload readiness details.
      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{key}",
        params: { on: true, expected_id: nil }, headers: sign_in(demo_admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      checks = response.parsed_body.dig("module_switch", "checks")
      expect(checks.dig("tax_malware_scanner_ready", "status")).to eq("passed")
      expect(checks.dig("tax_malware_scanner_ready", "detail")).to include("uploads stay paused")
      expect(checks.dig("tax_document_storage_ready", "status")).to eq("passed")
      expect(checks.dig("tax_document_storage_ready", "detail")).to include("uploads stay paused")
    ensure
      TaxDocumentScanner.allow_noop = original_allow_noop
    end

    it "needs a written reason to turn off and keeps recorded Tax data readable" do
      demo_org = create(:organization, demo: true)
      demo_company = create(:company, organization: demo_org)
      demo_admin = create(:user, organization: demo_org, company: demo_company, role: :org_admin, clerk_id: "user_cc_demo_admin2")
      entitle_tax_practice!(demo_org)
      key = OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY
      headers = sign_in(demo_admin)
      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{key}", params: { on: true, expected_id: nil },
        headers: headers, as: :json
      switch_id = response.parsed_body.dig("module_switch", "open_switch_id")
      TenantScope.with_tax_staff(demo_org.id) do
        TaxAuditLog.append!(organization_id: demo_org.id, actor_type: "staff", event_category: "read", action: "spec#read",
          outcome: "success")
      end

      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{key}", params: { on: false, expected_id: switch_id },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)

      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{key}",
        params: { on: false, expected_id: switch_id, reason: "Season closed" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("module_switch", "on")).to be(false)
      expect(TenantScope.with_tax_staff(demo_org.id) { TaxAuditLog.pluck(:action) }).to include("spec#read")
    end
  end

  describe "Tax switch visibility and Clerk lookups (#970 review)" do
    let(:status_path) { "/api/v1/admin/organizations/#{organization.id}/module_switches" }

    def listed_keys
      response.parsed_body.fetch("module_switches").pluck("key")
    end

    it "keeps Tax switches out of a live, unentitled organization's status and never asks Clerk" do
      expect(OrganizationAdminMfaEnrollment).not_to receive(:status)
      expect_any_instance_of(ClerkInvitationService).not_to receive(:lookup_user)

      get status_path, headers: sign_in(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(listed_keys).to eq(OrganizationModuleSwitch::KEYS - OrganizationModuleSwitch::TAX_PRACTICE_KEYS)
      expect(TenantScope.as_system(reason: "Spec") { OrganizationModuleSwitchService.status_for(organization) }
        .fetch(:module_switches).pluck(:key)).not_to include(*OrganizationModuleSwitch::TAX_PRACTICE_KEYS)
    end

    it "shows Tax switches to an entitled organization and to a demo organization, looking Clerk up once per read" do
      entitle_tax_practice!
      expect(OrganizationAdminMfaEnrollment).to receive(:status).once.and_return(:enrolled)
      get status_path, headers: sign_in(org_admin)
      # The Tax Practice timekeeping master (p4.05) is listed only once it is on.
      shown = OrganizationModuleSwitch::TAX_PRACTICE_KEYS - [ OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY ]
      expect(listed_keys).to include(*shown)
      expect(listed_keys).not_to include(OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY)

      demo_org = create(:organization, demo: true)
      expect(OrganizationAdminMfaEnrollment).to receive(:status).once.and_return(:not_enrolled)
      status = TenantScope.as_system(reason: "Spec") { OrganizationModuleSwitchService.status_for(demo_org) }
      expect(status.fetch(:module_switches).pluck(:key)).to include(*shown)
    end

    it "keeps showing a Tax switch that is already on after the entitlement goes away" do
      TenantScope.as_system(reason: "Spec open switch") do
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
          turned_on_at: Time.current)
      end
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)

      get status_path, headers: sign_in(org_admin)
      expect(listed_keys).to include(OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
    end

    it "looks Clerk up before taking the organization lock, and audits the change as a security event" do
      entitle_tax_practice!
      demo_org = create(:organization, demo: true)
      demo_company = create(:company, organization: demo_org)
      demo_admin = create(:user, organization: demo_org, company: demo_company, role: :org_admin, clerk_id: "user_cc_lock_admin")
      entitle_tax_practice!(demo_org)
      held = []
      allow(OrganizationAdminMfaEnrollment).to receive(:status) do |org|
        held << OrganizationLock.held_mode(org.id)
        :enrolled
      end

      key = OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY
      patch "/api/v1/admin/organizations/#{demo_org.id}/module_switches/#{key}", params: { on: true, expected_id: nil },
        headers: sign_in(demo_admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      # The turn_on! lookup and the status read after it both run with no lock held.
      expect(held).not_to be_empty
      expect(held).to all(be_nil)

      audit = TenantScope.as_system(reason: "Spec") do
        AuditLog.where(action: "organization_module_switch#turned_on", organization_id: demo_org.id).last
      end
      expect(audit.event_category).to eq("security")
    end
  end
end
