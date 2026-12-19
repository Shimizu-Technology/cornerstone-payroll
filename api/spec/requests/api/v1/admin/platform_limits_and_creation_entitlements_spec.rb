# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Platform active live client limits, creation entitlements & billable staff seat limits", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let!(:platform_org) { create(:organization, name: "Platform Org", client_limit: nil) }
  let!(:platform_company) { create(:company, organization: platform_org, name: "Platform HQ") }
  let!(:super_admin) do
    create(
      :user,
      organization: platform_org,
      company: platform_company,
      role: "super_admin",
      email: "p108-super@example.com",
      name: "Platform Super Admin",
      clerk_id: "user_p108_super_admin"
    )
  end

  def fresh_2fa_headers(user)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
  end

  def stale_2fa_headers(user)
    bearer(user.clerk_id, fva: [ 1, 25 ], two_factor_enabled: true)
  end

  def unenrolled_2fa_headers(user)
    bearer(user.clerk_id, fva: [ 0, -1 ], two_factor_enabled: false)
  end

  def impersonated_2fa_headers(user)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true, act: { sub: "user_impersonator" })
  end

  def assign_org_entitlement!(organization:, enforcement_mode:, enabled_module_keys: [], limits: {}, seasonal_seats_active_until: nil)
    TenantScope.as_system(reason: "Spec assign organization entitlement") do
      PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Spec setup").assign_organization!(
        organization: organization,
        enforcement_mode: enforcement_mode,
        enabled_module_keys: enabled_module_keys,
        limits: limits,
        seasonal_seats_active_until: seasonal_seats_active_until
      )
    end
  end

  before do
    allow_any_instance_of(Api::V1::Admin::OrganizationsController)
      .to receive(:invite_user)
      .and_return({ success: false, error: "Clerk API not configured" })
    allow_any_instance_of(Api::V1::Admin::UsersController)
      .to receive(:create_clerk_invitation)
      .and_return({ success: false, error: "Clerk API not configured" })
    allow_any_instance_of(PayrollInvitation)
      .to receive(:send_invite)
      .and_return({ success: false, error: "Clerk API not configured" })
  end

  describe "Organization creation initial entitlements (POST /api/v1/admin/organizations)" do
    it "atomically creates enforced organization and base primary-company entitlements on standard creation" do
      travel_to Time.utc(2026, 12, 6, 15, 0) do # Dec 7 in Guam
        expect {
          post "/api/v1/admin/organizations",
            params: {
              organization: {
                name: "Standard Firm",
                primary_company_name: "Standard HQ",
                client_limit: 7
              }
            },
            headers: fresh_2fa_headers(super_admin)
        }.to change(Organization, :count).by(1)
          .and change(Company, :count).by(1)
          .and change(OrganizationEntitlement, :count).by(1)
          .and change(CompanyEntitlement, :count).by(1)

        expect(response).to have_http_status(:created), response.body
        org = Organization.find_by!(name: "Standard Firm")
        org_view = TenantScope.as_system(reason: "Read org entitlement") { PlatformEntitlements.for_organization(org) }
        company_view = TenantScope.as_system(reason: "Read company entitlement") { PlatformEntitlements.for_company(org.primary_company) }

        expect(org_view).to have_attributes(
          legacy?: false,
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          effective_on: Date.new(2026, 12, 7)
        )
        expect(org_view.limits).to include("client_limit" => 7, "seasonal_seat_limit" => 0)
        expect(company_view).to have_attributes(
          legacy?: false,
          plan_key: "base",
          enforcement_mode: "enforced",
          addon_module_keys: [],
          payer_type: "firm",
          effective_on: Date.new(2026, 12, 7)
        )
      end
    end

    it "requires unconditional fresh second-factor verification and an audit reason when assigning initial org entitlements" do
      allow(MfaPolicy).to receive(:enabled?).and_return(false)

      payload = {
        organization: {
          name: "Entitlements Firm",
          primary_company_name: "Entitlements HQ",
          client_limit: 12,
          entitlements: {
            enabled_module_keys: %w[org.firm_ops],
            limits: { staff_seat_limit: 4, seasonal_seat_limit: 2 },
            seasonal_seats_active_until: "2027-04-30",
            reason: "Initial firm onboarding contract"
          }
        }
      }

      # Stale 2FA refused even with REQUIRE_MFA=false.
      expect {
        post "/api/v1/admin/organizations", params: payload, headers: stale_2fa_headers(super_admin), as: :json
      }.not_to change(Organization, :count)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      # Unenrolled 2FA refused even with REQUIRE_MFA=false.
      expect {
        post "/api/v1/admin/organizations", params: payload, headers: unenrolled_2fa_headers(super_admin), as: :json
      }.not_to change(Organization, :count)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq(MfaPolicy::ENROLLMENT_REQUIRED_CODE)

      # Clerk `act` impersonation refused.
      expect {
        post "/api/v1/admin/organizations", params: payload, headers: impersonated_2fa_headers(super_admin), as: :json
      }.not_to change(Organization, :count)
      expect(response).to have_http_status(:forbidden)

      # View-As refused.
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: platform_company.id))
      expect {
        post "/api/v1/admin/organizations", params: payload, headers: fresh_2fa_headers(super_admin), as: :json
      }.not_to change(Organization, :count)
      expect(response).to have_http_status(:forbidden)
      allow(Current).to receive(:view_as_grant).and_return(nil)

      # Missing/blank reason refused with 422 and zero partial records.
      no_reason_payload = payload.deep_dup
      no_reason_payload[:organization][:entitlements][:reason] = "   "
      expect {
        post "/api/v1/admin/organizations", params: no_reason_payload, headers: fresh_2fa_headers(super_admin), as: :json
      }.not_to change(Organization, :count)
      expect(response).to have_http_status(:unprocessable_entity)

      # Invalid module key rolls back the entire transaction atomically.
      invalid_module_payload = payload.deep_dup
      invalid_module_payload[:organization][:entitlements][:enabled_module_keys] = %w[org.unknown_module]
      expect {
        post "/api/v1/admin/organizations", params: invalid_module_payload, headers: fresh_2fa_headers(super_admin), as: :json
      }.to change(Organization, :count).by(0)
        .and change(Company, :count).by(0)
        .and change(OrganizationEntitlement, :count).by(0)
        .and change(CompanyEntitlement, :count).by(0)
      expect(response).to have_http_status(:unprocessable_entity)

      # Fresh 2FA + valid reason atomically creates org, primary company, and both entitlements.
      expect {
        post "/api/v1/admin/organizations", params: payload, headers: fresh_2fa_headers(super_admin), as: :json
      }.to change(Organization, :count).by(1)
        .and change(Company, :count).by(1)
        .and change(OrganizationEntitlement, :count).by(1)
        .and change(CompanyEntitlement, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      org = Organization.find_by!(name: "Entitlements Firm")
      org_view = TenantScope.as_system(reason: "Read org entitlement") { PlatformEntitlements.for_organization(org) }
      company_view = TenantScope.as_system(reason: "Read company entitlement") { PlatformEntitlements.for_company(org.primary_company) }

      expect(org_view).to have_attributes(
        enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops],
        seasonal_seats_active_until: Date.new(2027, 4, 30)
      )
      expect(org_view.limits).to include("client_limit" => 12, "staff_seat_limit" => 4, "seasonal_seat_limit" => 2)
      expect(org_view.record.reason).to eq("Initial firm onboarding contract")
      expect(company_view).to have_attributes(plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])
    end
  end

  describe "Company creation entitlements & tier-escalation guard (POST /api/v1/admin/companies)" do
    let!(:firm_org) { create(:organization, name: "Guarded Firm", client_limit: 10) }
    let!(:firm_primary) { create(:company, organization: firm_org, name: "Firm HQ") }
    let!(:firm_admin) do
      create(
        :user,
        organization: firm_org,
        company: firm_primary,
        role: "org_admin",
        email: "firm-org-admin@example.com",
        clerk_id: "user_p108_firm_org_admin"
      )
    end
    let!(:firm_super_admin) do
      create(
        :user,
        organization: firm_org,
        company: firm_primary,
        role: "super_admin",
        email: "firm-super-admin@example.com",
        clerk_id: "user_p108_firm_super_admin"
      )
    end

    it "assigns base (enforced) to companies created by org_admin inside an enforced org and refuses tier escalation with 403" do
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "enforced", limits: { client_limit: 10 })

      # Plain company creation succeeds with base (enforced).
      expect {
        post "/api/v1/admin/companies",
          params: { company: { name: "Client Base", pay_frequency: "biweekly" } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.to change(Company, :count).by(1).and change(CompanyEntitlement, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      created = Company.find_by!(name: "Client Base")
      view = TenantScope.as_system(reason: "Read company view") { PlatformEntitlements.for_company(created) }
      expect(view).to have_attributes(
        legacy?: false,
        plan_key: "base",
        addon_module_keys: [],
        enforcement_mode: "enforced",
        payer_type: "firm"
      )

      # Attempting non-base tier, add-ons, or enforcement downgrade is refused with 403.
      [
        { name: "Escalated Tier", pay_frequency: "biweekly", plan_key: "portals_hr" },
        { name: "Escalated Nested", pay_frequency: "biweekly", entitlements: { plan_key: "workforce_suite" } },
        { name: "Escalated Addon", pay_frequency: "biweekly", addon_module_keys: %w[company.website] },
        { name: "Downgraded Mode", pay_frequency: "biweekly", enforcement_mode: "advisory" },
        { name: "Custom Payer", pay_frequency: "biweekly", payer_type: "client" }
      ].each do |company_attrs|
        expect {
          post "/api/v1/admin/companies",
            params: { company: company_attrs },
            headers: fresh_2fa_headers(firm_admin),
            as: :json
        }.not_to change(Company, :count)
        expect(response).to have_http_status(:forbidden), "Expected 403 for #{company_attrs.inspect}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("platform_admin_required")
      end
    end

    it "requires fresh second-factor verification for super_admin non-base company creation even when REQUIRE_MFA=false" do
      allow(MfaPolicy).to receive(:enabled?).and_return(false)
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "enforced", limits: { client_limit: 10 })

      elevated_params = {
        company: {
          name: "Platform Provisioned Client",
          pay_frequency: "biweekly",
          entitlements: {
            plan_key: "portals_hr",
            addon_module_keys: %w[company.register_import],
            payer_type: "client",
            reason: "Enterprise client onboarding"
          }
        }
      }

      expect {
        post "/api/v1/admin/companies", params: elevated_params, headers: stale_2fa_headers(firm_super_admin), as: :json
      }.not_to change(Company, :count)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      expect {
        post "/api/v1/admin/companies", params: elevated_params, headers: impersonated_2fa_headers(firm_super_admin), as: :json
      }.not_to change(Company, :count)
      expect(response).to have_http_status(:forbidden)

      expect {
        post "/api/v1/admin/companies", params: elevated_params, headers: fresh_2fa_headers(firm_super_admin), as: :json
      }.to change(Company, :count).by(1).and change(CompanyEntitlement, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      created = Company.find_by!(name: "Platform Provisioned Client")
      view = TenantScope.as_system(reason: "Read company view") { PlatformEntitlements.for_company(created) }
      expect(view).to have_attributes(
        plan_key: "portals_hr",
        addon_module_keys: %w[company.register_import],
        payer_type: "client",
        enforcement_mode: "enforced"
      )
    end

    it "defaults new companies inside an advisory organization to advisory" do
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "advisory", limits: { client_limit: 10 })

      expect {
        post "/api/v1/admin/companies",
          params: { company: { name: "Advisory Org Client", pay_frequency: "biweekly" } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.to change(Company, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      created = Company.find_by!(name: "Advisory Org Client")
      view = TenantScope.as_system(reason: "Read company view") { PlatformEntitlements.for_company(created) }
      expect(view.enforcement_mode).to eq("advisory")
      expect(view.enforced?).to be(false)
    end

    it "returns 422 when super_admin sends non-object limits or entitlements during company creation" do
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "enforced", limits: { client_limit: 10 })

      expect {
        post "/api/v1/admin/companies",
          params: {
            company: {
              name: "Bad Limits Client",
              pay_frequency: "biweekly",
              entitlements: { limits: "bad" }
            }
          },
          headers: fresh_2fa_headers(firm_super_admin),
          as: :json
      }.not_to change(Company, :count)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq("Limits must be an object")

      expect {
        post "/api/v1/admin/companies",
          params: {
            company: {
              name: "Bad Entitlements Client",
              pay_frequency: "biweekly",
              entitlements: "bad"
            }
          },
          headers: fresh_2fa_headers(firm_super_admin),
          as: :json
      }.not_to change(Company, :count)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq("Entitlements must be an object")
    end
  end

  describe "Active live_payroll client limits across summary, creation, and reactivation" do
    let!(:firm_org) { create(:organization, name: "Limit Firm", client_limit: 2) }
    let!(:live_one) { create(:company, organization: firm_org, name: "Live One", active: true) }
    let!(:live_two) { create(:company, organization: firm_org, name: "Live Two", active: true) }
    let!(:live_inactive) { create(:company, organization: firm_org, name: "Live Inactive", active: false) }
    let!(:demo_company) do
      create(
        :company,
        organization: firm_org,
        name: "Demo Client",
        payroll_environment: "live",
        demo: true,
        active: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "limit-firm-demo" }
      )
    end
    let!(:practice_copy) do
      create(
        :company,
        organization: firm_org,
        name: "Practice Copy",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_source_company: live_one,
        migration_rehearsal_status: "ready",
        active: true
      )
    end
    let!(:firm_admin) do
      create(
        :user,
        organization: firm_org,
        company: live_one,
        role: "org_admin",
        email: "limit-admin@example.com",
        clerk_id: "user_p108_limit_admin"
      )
    end

    it "counts strictly active live payroll clients in organization summaries and blocks creation & reactivation at client_limit" do
      # Organization summary counts exclude demo and practice copy; active count also excludes inactive.
      get "/api/v1/admin/organizations/#{firm_org.id}", headers: fresh_2fa_headers(super_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include(
        "companies_count" => 3,
        "active_companies_count" => 2,
        "client_limit" => 2
      )

      get "/api/v1/admin/organizations", headers: fresh_2fa_headers(super_admin)
      expect(response).to have_http_status(:ok)
      org_row = response.parsed_body.fetch("data").find { |row| row["id"] == firm_org.id }
      expect(org_row).to include("companies_count" => 3, "active_companies_count" => 2)

      # Creating a new active live client is refused at limit.
      expect {
        post "/api/v1/admin/companies",
          params: { company: { name: "Blocked Live Three", pay_frequency: "biweekly" } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.not_to change(Company, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("client_limit_reached")

      # Reactivating an inactive live client (active: false -> true) is refused at limit.
      patch "/api/v1/admin/companies/#{live_inactive.id}",
        params: { company: { active: true } },
        headers: fresh_2fa_headers(firm_admin).merge("X-Company-Id" => live_inactive.id.to_s),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("client_limit_reached")
      expect(live_inactive.reload.active).to be(false)

      # Updating an already-active live client with active: true still succeeds at limit.
      patch "/api/v1/admin/companies/#{live_one.id}",
        params: { company: { active: true, name: "Live One Renamed" } },
        headers: fresh_2fa_headers(firm_admin).merge("X-Company-Id" => live_one.id.to_s),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(live_one.reload.name).to eq("Live One Renamed")

      # Deactivating an inactive demo and reactivating it does not consume client_limit.
      demo_company.update!(active: false)
      patch "/api/v1/admin/companies/#{demo_company.id}",
        params: { company: { active: true } },
        headers: fresh_2fa_headers(firm_admin).merge("X-Company-Id" => demo_company.id.to_s),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(demo_company.reload.active).to be(true)

      # Deactivating one active live client frees a slot so reactivation succeeds.
      patch "/api/v1/admin/companies/#{live_two.id}",
        params: { company: { active: false } },
        headers: fresh_2fa_headers(firm_admin).merge("X-Company-Id" => live_two.id.to_s),
        as: :json
      expect(response).to have_http_status(:ok), response.body

      patch "/api/v1/admin/companies/#{live_inactive.id}",
        params: { company: { active: true } },
        headers: fresh_2fa_headers(firm_admin).merge("X-Company-Id" => live_inactive.id.to_s),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(live_inactive.reload.active).to be(true)
    end
  end

  describe "Billable staff seat limits & seasonal boosts across all 4 user paths" do
    let!(:firm_org) { create(:organization, name: "Seat Firm", client_limit: 5) }
    let!(:firm_company) { create(:company, organization: firm_org, name: "Seat HQ") }
    let!(:firm_admin) do
      create(
        :user,
        organization: firm_org,
        company: firm_company,
        role: "org_admin",
        email: "seat-admin@example.com",
        clerk_id: "user_p108_seat_admin"
      )
    end
    let!(:existing_manager) do
      create(
        :user,
        organization: firm_org,
        company: firm_company,
        role: "manager",
        email: "seat-manager@example.com",
        clerk_id: "user_p108_seat_manager"
      )
    end
    let!(:inactive_accountant) do
      create(
        :user,
        organization: firm_org,
        company: firm_company,
        role: "accountant",
        active: false,
        email: "inactive-acct@example.com",
        clerk_id: "user_p108_inactive_acct"
      )
    end
    let!(:active_client) do
      user = create(
        :user,
        organization: firm_org,
        company: firm_company,
        role: "client",
        active: true,
        email: "active-client@example.com",
        clerk_id: "user_p108_active_client"
      )
      CompanyAssignment.create!(user: user, company: firm_company)
      user
    end

    before do
      firm_org.update!(primary_company: firm_company)
    end

    it "enforces billable seat limits across all 4 user endpoints and tax_only invites while allowing excluded roles and non-seat edits" do
      # Excluded roles already present do not count toward the 2-seat cap.
      create(:user, organization: firm_org, company: firm_company, role: "employee", email: "emp@example.com")
      create(:user, organization: firm_org, company: firm_company, role: "portal_employee", email: "portal-emp@example.com")
      create(:user, organization: firm_org, company: firm_company, role: "super_admin", email: "firm-sa@example.com")

      assign_org_entitlement!(organization: firm_org, enforcement_mode: "enforced", limits: { staff_seat_limit: 2 })

      # Path 1a: POST /api/v1/admin/users (billable role -> 422 staff_seat_limit_reached)
      expect {
        post "/api/v1/admin/users",
          params: { user: { email: "over-limit-acct@example.com", name: "Over Limit", role: "accountant", company_ids: [ firm_company.id ] } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "staff_seat_limit_reached", "current_count" => 2, "effective_seat_limit" => 2)

      # Path 1b: POST /api/v1/admin/users (tax_only billable role -> 422 staff_seat_limit_reached)
      expect {
        post "/api/v1/admin/users",
          params: { user: { email: "over-limit-tax@example.com", name: "Tax Staff", role: "tax_only", tax_role: "employee", tax_user_id: 77_001 } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")

      # Excluded role (client) is NOT blocked by billable staff seat limit.
      expect {
        post "/api/v1/admin/users",
          params: { user: { email: "new-client@example.com", name: "New Client", role: "client", company_ids: [ firm_company.id ] } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
      }.to change(User, :count).by(1)
      expect(response).to have_http_status(:created), response.body

      # Path 2: POST /api/v1/admin/organizations/:id/admin_users -> 422 staff_seat_limit_reached
      expect {
        post "/api/v1/admin/organizations/#{firm_org.id}/admin_users",
          params: { user: { email: "second-org-admin@example.com", name: "Second Admin" } },
          headers: fresh_2fa_headers(super_admin),
          as: :json
      }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")

      # Path 3a: PATCH /api/v1/admin/users/:id (promote active client -> accountant -> 422 staff_seat_limit_reached)
      patch "/api/v1/admin/users/#{active_client.id}",
        params: { user: { role: "accountant", company_ids: [ firm_company.id ] } },
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")
      expect(active_client.reload.role).to eq("client")

      # Path 3b: PATCH /api/v1/admin/users/:id (reactivate inactive billable staff -> 422 staff_seat_limit_reached)
      patch "/api/v1/admin/users/#{inactive_accountant.id}",
        params: { user: { active: true } },
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")
      expect(inactive_accountant.reload.active).to be(false)

      # Path 4: POST /api/v1/admin/users/:id/activate (inactive billable staff -> 422 staff_seat_limit_reached)
      post "/api/v1/admin/users/#{inactive_accountant.id}/activate",
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")
      expect(inactive_accountant.reload.active).to be(false)

      # Non-seat-consuming update (active manager -> accountant, or name edit) succeeds at limit.
      patch "/api/v1/admin/users/#{existing_manager.id}",
        params: { user: { role: "accountant", name: "Renamed Accountant", company_ids: [ firm_company.id ] } },
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(existing_manager.reload).to have_attributes(role: "accountant", name: "Renamed Accountant")
    end

    it "allows super_admin override with an audit reason and records an insert-only audit entry, while refusing non-super-admins" do
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "enforced", limits: { staff_seat_limit: 2 })

      # org_admin cannot override.
      post "/api/v1/admin/users/#{inactive_accountant.id}/activate",
        params: { override_seat_limit: true, override_reason: "Org admin attempt" },
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")

      # super_admin without reason is refused.
      post "/api/v1/admin/organizations/#{firm_org.id}/admin_users",
        params: { user: { email: "override-no-reason@example.com", name: "No Reason" }, override_seat_limit: true, override_reason: "" },
        headers: fresh_2fa_headers(super_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")

      # super_admin with non-affirmative override_seat_limit ("no") does NOT override even with a reason.
      expect {
        post "/api/v1/admin/organizations/#{firm_org.id}/admin_users",
          params: {
            user: { email: "override-no-string@example.com", name: "No Override" },
            override_seat_limit: "no",
            override_reason: "Approved emergency payroll coverage"
          },
          headers: fresh_2fa_headers(super_admin),
          as: :json
      }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("staff_seat_limit_reached")

      # super_admin with valid override reason succeeds and audits.
      expect {
        post "/api/v1/admin/organizations/#{firm_org.id}/admin_users",
          params: {
            user: { email: "override-admin@example.com", name: "Override Admin" },
            override_seat_limit: true,
            override_reason: "Approved emergency payroll coverage"
          },
          headers: fresh_2fa_headers(super_admin),
          as: :json
      }.to change(User, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      created = User.find_by!(email: "override-admin@example.com")
      audit = TenantScope.as_system(reason: "Read override audit") do
        AuditLog.find_by!(action: PlatformEntitlements::StaffSeatEnforcer::OVERRIDE_AUDIT_ACTION, record_id: created.id)
      end
      expect(audit.user_id).to eq(super_admin.id)
      expect(audit.metadata).to include(
        "reason" => "Approved emergency payroll coverage",
        "action_source" => "organizations#create_admin_user"
      )
    end

    it "returns advisory warnings without blocking staff additions when organization is in advisory mode" do
      assign_org_entitlement!(organization: firm_org, enforcement_mode: "advisory", limits: { staff_seat_limit: 2 })

      post "/api/v1/admin/users",
        params: { user: { email: "advisory-acct@example.com", name: "Advisory Acct", role: "accountant", company_ids: [ firm_company.id ] } },
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["warnings"]).to contain_exactly(
        include("code" => "staff_seat_limit_exceeded", "current_count" => 2, "effective_seat_limit" => 2)
      )

      post "/api/v1/admin/users/#{inactive_accountant.id}/activate",
        headers: fresh_2fa_headers(firm_admin),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["warnings"]).to contain_exactly(
        include("code" => "staff_seat_limit_exceeded", "current_count" => 3, "effective_seat_limit" => 2)
      )
    end

    it "honors Guam seasonal boosts and keeps existing active staff working after seasonal boost expiry while blocking new additions" do
      assign_org_entitlement!(
        organization: firm_org,
        enforcement_mode: "enforced",
        limits: { staff_seat_limit: 2, seasonal_seat_limit: 1 },
        seasonal_seats_active_until: Date.new(2026, 12, 6)
      )

      # During seasonal boost (Dec 6 23:59 Guam), 3rd billable staff member succeeds.
      travel_to Time.utc(2026, 12, 6, 13, 59) do
        post "/api/v1/admin/users/#{inactive_accountant.id}/activate",
          headers: fresh_2fa_headers(firm_admin),
          as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(inactive_accountant.reload.active).to be(true)
      end

      # After Guam midnight (Dec 7 00:00 Guam), effective limit drops back to 2 while 3 active staff exist.
      travel_to Time.utc(2026, 12, 6, 14, 0) do
        # Existing active staff remain able to authenticate and work without interruption.
        expect(inactive_accountant.reload.payroll_access_allowed?).to be(true)
        get "/api/v1/auth/me", headers: fresh_2fa_headers(inactive_accountant)
        expect(response).to have_http_status(:ok), response.body

        # Non-seat edits on existing staff still work while over limit.
        patch "/api/v1/admin/users/#{inactive_accountant.id}",
          params: { user: { name: "Seasonal Staff Still Working" } },
          headers: fresh_2fa_headers(firm_admin),
          as: :json
        expect(response).to have_http_status(:ok), response.body

        # New seat-consuming additions are blocked until back within staff_seat_limit.
        expect {
          post "/api/v1/admin/users",
            params: { user: { email: "post-season@example.com", name: "Post Season", role: "accountant", company_ids: [ firm_company.id ] } },
            headers: fresh_2fa_headers(firm_admin),
            as: :json
        }.not_to change(User, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include(
          "code" => "staff_seat_limit_reached",
          "current_count" => 3,
          "staff_seat_limit" => 2,
          "seasonal_boost_active" => false,
          "effective_seat_limit" => 2
        )

        # Deactivating two staff brings active billable count to 1 (< 2), allowing a new hire again.
        post "/api/v1/admin/users/#{inactive_accountant.id}/deactivate", headers: fresh_2fa_headers(firm_admin), as: :json
        expect(response).to have_http_status(:ok)
        post "/api/v1/admin/users/#{existing_manager.id}/deactivate", headers: fresh_2fa_headers(firm_admin), as: :json
        expect(response).to have_http_status(:ok)

        expect {
          post "/api/v1/admin/users",
            params: { user: { email: "within-limit@example.com", name: "Within Limit", role: "accountant", company_ids: [ firm_company.id ] } },
            headers: fresh_2fa_headers(firm_admin),
            as: :json
        }.to change(User, :count).by(1)
        expect(response).to have_http_status(:created), response.body
      end
    end
  end
end
