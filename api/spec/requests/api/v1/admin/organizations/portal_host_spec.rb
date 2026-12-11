# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Organizations::PortalHost", type: :request do
  let(:organization) { create(:organization, name: "Harbor Accounting") }
  let(:other_org) { create(:organization, name: "Other Accounting") }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: other_org) }

  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_ph_super") }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_ph_org_admin") }
  let(:other_org_admin) { create(:user, organization: other_org, company: other_company, role: :org_admin, clerk_id: "user_ph_other_admin") }
  let(:admin) { create(:user, organization: organization, company: company, role: :admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant) }
  let(:tax_only) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:tax_client) { create(:user, organization: organization, company: nil, role: :tax_client) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee) }

  let(:base_domain) { "portal-base.example.test" }

  around do |example|
    previous = ENV["TAX_PORTAL_BASE_DOMAIN"]
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    ENV["TAX_PORTAL_BASE_DOMAIN"] = previous
    TaxPortalOriginRegistry.invalidate!
  end

  def portal_host_path(org = organization)
    "/api/v1/admin/organizations/#{org.id}/portal_host"
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  describe "GET /api/v1/admin/organizations/:id/portal_host" do
    it "returns current portal_host_label and derived host/origin with private no-store caching" do
      organization.update!(portal_host_label: "harbor-tax")
      sign_in(org_admin)

      get portal_host_path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(response.parsed_body).to eq(
        "organization_id" => organization.id,
        "organization_name" => organization.name,
        "portal_host_label" => "harbor-tax",
        "portal_base_domain" => base_domain,
        "portal_host" => "harbor-tax.portal.#{base_domain}",
        "portal_origin" => "https://harbor-tax.portal.#{base_domain}",
        "locked" => false,
        "client_portal_active" => false
      )
    end

    it "stays inert for derived host/origin when TAX_PORTAL_BASE_DOMAIN is unset" do
      ENV["TAX_PORTAL_BASE_DOMAIN"] = nil
      organization.update!(portal_host_label: "harbor-tax")
      sign_in(org_admin)

      get portal_host_path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "portal_host_label" => "harbor-tax",
        "portal_base_domain" => nil,
        "portal_host" => nil,
        "portal_origin" => nil
      )
    end
  end

  describe "PATCH /api/v1/admin/organizations/:id/portal_host" do
    it "allows org_admin (own org) and super_admin (any org), normalizes lowercase, and audits in security AuditLog" do
      sign_in(org_admin)

      expect {
        patch portal_host_path, params: { portal_host_label: "  Harbor-Tax-01  " }, as: :json
      }.to change { AuditLog.where(action: "organization_portal_host#update", event_category: "security").count }.by(1)

      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(organization.reload.portal_host_label).to eq("harbor-tax-01")
      expect(response.parsed_body).to include(
        "portal_host_label" => "harbor-tax-01",
        "portal_host" => "harbor-tax-01.portal.#{base_domain}",
        "portal_origin" => "https://harbor-tax-01.portal.#{base_domain}",
        "locked" => false
      )

      audit = AuditLog.where(action: "organization_portal_host#update").order(:id).last
      expect(audit.metadata).to include(
        "before_values" => { "portal_host_label" => nil },
        "after_values" => { "portal_host_label" => "harbor-tax-01" }
      )

      sign_in(super_admin)
      patch portal_host_path(other_org), params: { portal_host_label: "pacific-firm" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(other_org.reload.portal_host_label).to eq("pacific-firm")
    end

    it "rejects unauthorized roles, cross-organization org_admins, and mismatched X-Organization-Id headers" do
      [ admin, manager, accountant, tax_only, tax_client, client_user, portal_employee ].each do |denied|
        sign_in(denied)
        patch portal_host_path, params: { portal_host_label: "valid-firm" }, as: :json
        expect(response).to have_http_status(:forbidden), "expected 403 for #{denied.role}, got #{response.status}"
      end

      sign_in(other_org_admin)
      patch portal_host_path(organization), params: { portal_host_label: "valid-firm" }, as: :json
      expect(response).to have_http_status(:forbidden)

      sign_in(org_admin)
      patch portal_host_path(organization),
        params: { portal_host_label: "valid-firm" },
        headers: { "X-Organization-Id" => other_org.id.to_s },
        as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "rejects invalid DNS labels, punycode, reserved slugs (including portal and sites), and case-insensitive duplicates" do
      other_org.update!(portal_host_label: "taken-label")
      sign_in(org_admin)

      [
        "-leading",
        "trailing-",
        "bad_underscore",
        "has.dot",
        "a" * 64,
        "xn--punycode",
        "XN--UPPERCASE",
        "portal",
        "sites",
        "payroll",
        "api",
        "TAKEN-LABEL"
      ].each do |invalid_label|
        patch portal_host_path, params: { portal_host_label: invalid_label }, as: :json
        expect(response).to have_http_status(:unprocessable_content),
          "expected 422 for #{invalid_label.inspect}, got #{response.status}: #{response.body}"
      end

      expect(organization.reload.portal_host_label).to be_nil
    end

    it "locks portal_host_label permanently once org.tax_practice.client_portal has ever been activated" do
      organization.update!(portal_host_label: "locked-firm")
      switch = OrganizationModuleSwitch.create!(
        organization: organization,
        key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: 2.days.ago,
        turned_on_by: org_admin,
        turned_off_at: 1.day.ago,
        turned_off_by: org_admin,
        off_reason: "Paused after pilot"
      )
      expect(switch).to be_persisted

      sign_in(org_admin)
      get portal_host_path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("locked" => true, "client_portal_active" => false)

      patch portal_host_path, params: { portal_host_label: "renamed-firm" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("portal_host_label_locked")
      expect(organization.reload.portal_host_label).to eq("locked-firm")

      # Model validation also blocks direct mutation.
      organization.portal_host_label = "direct-rename"
      expect(organization).not_to be_valid
      expect(organization.errors[:portal_host_label]).to include(a_string_including("cannot be changed"))
    end
  end

  describe "org.tax_practice.client_portal readiness check" do
    before do
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)
      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_return(true)
      TenantScope.as_system(reason: "Spec Tax Practice entitlement") do
        OrganizationEntitlement.create!(
          organization: organization,
          version: 1,
          effective_on: PayrollBusinessClock.today,
          enforcement_mode: "enforced",
          enabled_module_keys: [ "org.tax_practice" ],
          limits: {},
          reason: "Spec Tax Practice"
        )
      end
      OrganizationComplianceClearanceService.grant!(
        organization,
        kind: OrganizationComplianceClearance::TAX_PRACTICE_COUNSEL,
        actor: super_admin,
        reason: "Cleared for test",
        session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      )
    end

    let(:fresh_claims) { { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

    it "blocks org.tax_practice.client_portal without portal_host_label without blocking workspace or public_intake" do
      expect {
        OrganizationModuleSwitchService.turn_on!(
          organization,
          OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
          actor: org_admin,
          expected_id: nil,
          session_claims: fresh_claims
        )
      }.to raise_error(OrganizationModuleSwitchService::NotReady) do |error|
        expect(error.failures.map(&:key)).to eq([ "portal_host_label_configured" ])
      end

      # Workspace and public_intake readiness checks remain unaffected.
      expect(
        OrganizationModuleSwitchService.evaluate_readiness(organization, OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
          .select(&:blocking?)
      ).to be_empty
      expect(
        OrganizationModuleSwitchService.evaluate_readiness(organization, OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY)
          .select(&:blocking?)
      ).to be_empty

      # Configuring portal_host_label satisfies the readiness check and allows activation.
      OrganizationPortalHostService.update!(organization, portal_host_label: "ready-firm", actor: org_admin)
      switch = OrganizationModuleSwitchService.turn_on!(
        organization.reload,
        OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        actor: org_admin,
        expected_id: nil,
        session_claims: fresh_claims
      )
      expect(switch).to be_open
      expect(switch.checks.dig("portal_host_label_configured", "status")).to eq("passed")
    end
  end
end
