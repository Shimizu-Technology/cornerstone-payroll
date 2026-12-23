# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Platform entitlement write APIs, dry-run conflict preview & step-up guards", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, client_limit: 4) }
  let(:company) { create(:company, organization: organization, name: "Alpha Co") }
  let(:second_company) { create(:company, organization: organization, name: "Beta Co") }
  let(:super_admin) { create(:user, company: company, role: :super_admin, clerk_id: "user_platform_super_admin") }
  let(:org_path) { "/api/v1/admin/organizations/#{organization.id}/entitlements" }
  let(:company_path) { "/api/v1/admin/companies/#{company.id}/entitlements" }

  def step_up_headers(user = super_admin, extra_headers: {}, **claims)
    defaults = { two_factor_enabled: true, fva: [ 20, 0 ] }
    bearer(user.clerk_id, **defaults.merge(claims)).merge(extra_headers)
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  def assign_initial_plans!(org_modules: %w[org.firm_ops org.tax_practice], org_mode: "enforced",
                            company_plan: "workforce_suite", company_addons: [], company_mode: "enforced",
                            org_limits: { client_limit: 4, staff_seat_limit: 3, seasonal_seat_limit: 1 })
    assigner = PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Initial setup")
    TenantScope.as_system(reason: "Spec initial entitlements") do
      assigner.assign_organization!(organization: organization, enforcement_mode: org_mode,
        enabled_module_keys: org_modules, limits: org_limits)
      assigner.assign_company!(company: company, plan_key: company_plan, addon_module_keys: company_addons,
        enforcement_mode: company_mode, payer_type: "firm")
    end
  end

  describe "authorization, View-As, Clerk impersonation, and unconditional second-factor step-up" do
    it "refuses non-super-admin staff, delegated accountants, clients, and employees with 403 on both PATCH endpoints" do
      delegated_accountant = create(:user, company: company, role: :accountant, clerk_id: "user_delegated_acct")
      org_admin = create(:user, company: company, role: :org_admin, clerk_id: "user_org_admin_ent")
      create(:company_assignment, company: company, user: delegated_accountant, client_management: true, granted_by: org_admin)

      disallowed = [
        org_admin,
        create(:user, company: company, role: :admin, clerk_id: "user_admin_ent"),
        create(:user, company: company, role: :manager, clerk_id: "user_manager_ent"),
        delegated_accountant,
        create(:user, company: company, role: :tax_only, clerk_id: "user_tax_only_ent"),
        create(:user, company: company, role: :client, clerk_id: "user_client_ent"),
        create(:user, company: company, role: :employee, clerk_id: "user_employee_ent"),
        create(:user, company: company, role: :portal_employee, clerk_id: "user_portal_emp_ent")
      ]

      disallowed.each do |user|
        [ false, true ].each do |dry_run|
          patch org_path,
            params: { enforcement_mode: "advisory", reason: "Unauthorized attempt", dry_run: dry_run },
            headers: step_up_headers(user), as: :json
          expect(response).to have_http_status(:forbidden), "org PATCH role=#{user.role} dry_run=#{dry_run}: #{response.body}"
          expect_no_store

          patch company_path,
            params: { plan_key: "base", enforcement_mode: "advisory", reason: "Unauthorized attempt", dry_run: dry_run },
            headers: step_up_headers(user), as: :json
          expect(response).to have_http_status(:forbidden), "company PATCH role=#{user.role} dry_run=#{dry_run}: #{response.body}"
          expect_no_store
        end
      end

      TenantScope.as_system(reason: "Verify no rows created") do
        expect(OrganizationEntitlement.where(organization: organization)).to be_empty
        expect(CompanyEntitlement.where(company: company)).to be_empty
      end
    end

    it "returns 403 Super admin access required before step-up MFA for non-super-admins on company PATCH" do
      org_admin = create(:user, company: company, role: :org_admin, clerk_id: "user_org_admin_stale_2fa")
      unenrolled_staff = create(:user, company: company, role: :admin, clerk_id: "user_admin_no_2fa")

      patch company_path,
        params: { plan_key: "base", enforcement_mode: "advisory", reason: "Stale 2FA org_admin" },
        headers: bearer(org_admin.clerk_id, two_factor_enabled: true, fva: [ 0, 10 ]), as: :json
      expect(response).to have_http_status(:forbidden), response.body
      expect_no_store
      expect(response.parsed_body).to eq("error" => "Super admin access required")
      expect(response.parsed_body).not_to have_key("clerk_error")
      expect(response.parsed_body["code"]).not_to eq("mfa_enrollment_required")

      patch company_path,
        params: { plan_key: "base", enforcement_mode: "advisory", reason: "Unenrolled staff" },
        headers: bearer(unenrolled_staff.clerk_id, two_factor_enabled: false, fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:forbidden), response.body
      expect_no_store
      expect(response.parsed_body).to eq("error" => "Super admin access required")
      expect(response.parsed_body).not_to have_key("clerk_error")
      expect(response.parsed_body["code"]).not_to eq("mfa_enrollment_required")
    end

    it "requires fresh second-factor verification on both endpoints even while REQUIRE_MFA is off" do
      expect(MfaPolicy.enabled?).to be(false)
      expected_reverification = {
        "clerk_error" => {
          "type" => "forbidden", "reason" => "reverification-error",
          "metadata" => { "reverification" => { "level" => "second_factor", "afterMinutes" => 10 } }
        }
      }

      # Unenrolled super admin -> mfa_enrollment_required
      patch org_path,
        params: { enforcement_mode: "advisory", reason: "No 2FA enrolled" },
        headers: bearer(super_admin.clerk_id, two_factor_enabled: false, fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect_no_store
      expect(response.parsed_body).to include("code" => "mfa_enrollment_required")

      patch company_path,
        params: { plan_key: "base", enforcement_mode: "advisory", reason: "No 2FA enrolled" },
        headers: bearer(super_admin.clerk_id, two_factor_enabled: false, fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect_no_store
      expect(response.parsed_body).to include("code" => "mfa_enrollment_required")

      # Enrolled super admin with fresh first factor only or stale second factor -> second_factor reverification
      [ [ 0, -1 ], [ 0, 10 ] ].each do |fva|
        patch org_path,
          params: { enforcement_mode: "advisory", reason: "Stale 2FA" },
          headers: bearer(super_admin.clerk_id, two_factor_enabled: true, fva: fva), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq(expected_reverification)

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "advisory", reason: "Stale 2FA" },
          headers: bearer(super_admin.clerk_id, two_factor_enabled: true, fva: fva), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq(expected_reverification)
      end

      # Dry-run preview works without fresh second factor for super admin, writing nothing
      patch org_path,
        params: { enforcement_mode: "advisory", dry_run: true },
        headers: bearer(super_admin.clerk_id, two_factor_enabled: false, fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => true)

      patch company_path,
        params: { plan_key: "base", enforcement_mode: "advisory", dry_run: true },
        headers: bearer(super_admin.clerk_id, two_factor_enabled: false, fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => true)
    end

    it "refuses View-As and Clerk act impersonation sessions on both endpoints (including dry_run)" do
      [ false, true ].each do |dry_run|
        # Clerk act impersonation even with fresh 2FA
        impersonated_headers = step_up_headers(super_admin, act: { sub: "user_support_impersonator" })

        patch org_path,
          params: { enforcement_mode: "advisory", reason: "Impersonated", dry_run: dry_run },
          headers: impersonated_headers, as: :json
        expect(response).to have_http_status(:forbidden)
        expect_no_store

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "advisory", reason: "Impersonated", dry_run: dry_run },
          headers: impersonated_headers, as: :json
        expect(response).to have_http_status(:forbidden)
        expect_no_store
      end

      # View-As grant active
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      [ false, true ].each do |dry_run|
        patch org_path,
          params: { enforcement_mode: "advisory", reason: "View-As", dry_run: dry_run },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:forbidden)

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "advisory", reason: "View-As", dry_run: dry_run },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "PATCH /api/v1/admin/organizations/:id/entitlements" do
    # Setup runs at the first instant below (2026-12-07 in Guam), before every edit.
    it "supports immediate-effective Guam today updates, multiple same-day versions, prior-day closing, atomic client_limit sync, and insert-only audit entries",
      frozen_at: Time.utc(2026, 12, 6, 15, 0) do
      travel_to Time.utc(2026, 12, 6, 15, 0) do # 2026-12-07 in Guam
        patch org_path,
          params: {
            effective_on: "2026-12-07",
            enforcement_mode: "enforced",
            enabled_module_keys: %w[org.firm_ops],
            limits: { client_limit: 6, staff_seat_limit: 5, seasonal_seat_limit: 2 },
            seasonal_seats_active_until: "2027-04-30",
            reason: "  Initial firm plan  "
          },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect_no_store
        expect(response.parsed_body).to include(
          "legacy" => false,
          "version" => 1,
          "effective_on" => "2026-12-07",
          "enforcement_mode" => "enforced",
          "enabled_module_keys" => %w[org.firm_ops],
          "module_keys" => %w[org.firm_ops org.website],
          "implied_module_keys" => %w[org.website],
          "seasonal_seats_active_until" => "2027-04-30"
        )
        expect(response.parsed_body.fetch("limits")).to include(
          "client_limit" => 6, "staff_seat_limit" => 5, "seasonal_seat_limit" => 2, "custom_domain_limit" => 1
        )
        expect(organization.reload.client_limit).to eq(6)

        # Same-day second edit: sets client_limit to unlimited (nil), preserves staff limits
        patch org_path,
          params: {
            limits: { client_limit: nil },
            reason: "Same-day client limit expansion"
          },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("version" => 2, "effective_on" => "2026-12-07")
        expect(response.parsed_body.fetch("limits")).to include(
          "client_limit" => nil, "staff_seat_limit" => 5, "seasonal_seat_limit" => 2, "custom_domain_limit" => 1
        )
        expect(organization.reload.client_limit).to be_nil
      end

      # Next Guam day edit closes prior-day row with ends_on = yesterday
      travel_to Time.utc(2026, 12, 7, 15, 0) do # 2026-12-08 in Guam
        patch org_path,
          params: {
            enabled_module_keys: %w[org.firm_ops org.tax_practice],
            reason: "Add tax practice module"
          },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("version" => 3, "effective_on" => "2026-12-08")
      end

      TenantScope.as_system(reason: "Inspect org entitlement history and audit logs") do
        rows = OrganizationEntitlement.where(organization: organization).order(:version).to_a
        expect(rows.map(&:version)).to eq([ 1, 2, 3 ])
        expect(rows[0]).to have_attributes(effective_on: Date.new(2026, 12, 7), ends_on: nil, reason: "Initial firm plan")
        expect(rows[0].superseded_at).to be_present
        expect(rows[1]).to have_attributes(effective_on: Date.new(2026, 12, 7), ends_on: Date.new(2026, 12, 7))
        expect(rows[1].superseded_at).to be_present
        expect(rows[2]).to have_attributes(effective_on: Date.new(2026, 12, 8), ends_on: nil, superseded_at: nil)

        audits = AuditLog.where(record_type: "OrganizationEntitlement", organization_id: organization.id).order(:id).to_a
        expect(audits.map(&:action)).to eq(%w[
          organization_entitlements#assigned
          organization_entitlements#updated
          organization_entitlements#updated
        ])
        expect(audits.map { |log| log.metadata["reason"] }).to eq([
          "Initial firm plan", "Same-day client limit expansion", "Add tax practice module"
        ])
      end
    end

    # The whole example, setup included, runs on 2026-12-07 Guam.
    it "rejects backdated, future-dated, or invalid effective_on and missing/blank/over-500 reasons",
      frozen_at: Time.utc(2026, 12, 6, 15, 0) do
      [ "2026-12-06", "2026-12-08", "not-a-date" ].each do |bad_date|
        patch org_path,
          params: { effective_on: bad_date, enforcement_mode: "advisory", reason: "Bad date" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity), bad_date
      end

      [ nil, "", "   ", "x" * 501 ].each do |bad_reason|
        patch org_path,
          params: { enforcement_mode: "advisory", reason: bad_reason },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_reason")
      end

      [ true, false ].each do |dry_run|
        patch org_path,
          params: { limits: { client_limit: 2_147_483_648 }, reason: "Over int4 max", dry_run: dry_run },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity), "dry_run=#{dry_run}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("invalid_entitlement")
      end
    end

    it "blocks organization entitlement mutations whenever a demo company or practice copy is selected" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "org-guard-demo" })
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")

      [ demo, practice ].each do |contained_company|
        patch org_path,
          params: { enforcement_mode: "enforced", reason: "Blocked in contained workspace" },
          headers: step_up_headers(super_admin, extra_headers: { "X-Company-Id" => contained_company.id.to_s }), as: :json
        expect(response).to have_http_status(:forbidden), contained_company.name
        expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)

        # Read-only inspection remains available
        get org_path, headers: step_up_headers(super_admin, extra_headers: { "X-Company-Id" => contained_company.id.to_s })
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "previews switchless Firm Operations usage, org switch conflicts, and capacity overages without writing on dry_run, and enforces 409/confirmation on write" do
      assign_initial_plans!(org_modules: %w[org.firm_ops org.tax_practice], org_mode: "enforced",
        org_limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 1 })
      second_company
      create(:company, organization: organization, active: false) # inactive excluded from client_limit
      create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "org-cap-demo" })
      create(:user, company: company, role: :org_admin)
      create(:user, company: company, role: :admin)
      create(:user, company: company, role: :tax_only)
      create(:user, company: company, role: :client) # excluded from staff seats

      # Enable org-level tax_staff_shared_login and switchless Firm Ops usage
      organization.update!(tax_staff_shared_login_enabled: true)
      TenantScope.as_system(reason: "Create firm ops usage fixtures") do
        profile = create(:invoice_billing_profile, organization: organization, is_default: true)
        recipient = create(:invoice_recipient, organization: organization, company: company)
        invoice = create(:invoice, :with_line_item, organization: organization, company: company,
          invoice_billing_profile: profile, invoice_recipient: recipient, status: "open")
        InvoiceRecurrence.create!(organization: organization, finance_book: invoice.finance_book,
          source_invoice: invoice, interval_unit: "month", interval_count: 1, due_after_days: 15,
          start_on: PayrollBusinessClock.today, next_on: PayrollBusinessClock.today + 30.days,
          time_zone: "Pacific/Guam", active: true)
        InvoiceSendSchedule.create!(organization: organization, finance_book: invoice.finance_book,
          invoice: invoice, status: "pending", send_at: 2.days.from_now, recipients: [ "billing@example.com" ])
        FinanceApiToken.issue!(finance_book: invoice.finance_book, actor: super_admin, name: "Active sync")
        ClientProfitabilitySetting.create!(organization: organization, practice_company: company)
      end

      # Dry run: drop org.firm_ops & org.tax_practice, lower client_limit to 1 (< 2 active live) & staff_seat_limit to 1 (< 3 billable)
      before_versions = TenantScope.as_system(reason: "Count") { OrganizationEntitlement.where(organization: organization).count }
      before_entitlement_audits = TenantScope.as_system(reason: "Count") do
        AuditLog.where(organization_id: organization.id).where.not(action: "authentication#signed_in").count
      end

      patch org_path,
        params: {
          dry_run: true,
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          limits: { client_limit: 1, staff_seat_limit: 1, seasonal_seat_limit: 0 }
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      body = response.parsed_body
      expect(body).to include("dry_run" => true, "can_apply" => false, "requires_confirmation" => true,
        "confirmation_flags_required" => [ "confirm_downgrade", "confirm_limit_below_current" ])
      conflicts = body.fetch("conflicts")
      expect(conflicts).to include("has_conflicts" => true, "has_blocking_conflicts" => true)
      expect(conflicts.fetch("organization_switches").pluck("key")).to eq([ "org.tax_staff_shared_login" ])
      expect(conflicts.fetch("firm_ops_usage").pluck("surface")).to include(
        "active_invoice_recurrences", "scheduled_invoice_sends", "active_finance_api_tokens",
        "open_invoices", "client_profitability_settings"
      )
      expect(conflicts.fetch("limit_conflicts")).to include(
        include("limit_key" => "client_limit", "current_count" => 2, "proposed_limit" => 1, "requires_confirmation" => true),
        include("limit_key" => "staff_seat_limit", "current_count" => 3, "proposed_limit" => 1, "requires_confirmation" => false)
      )

      # Zero entitlement rows or entitlement audit logs written during dry_run
      expect(TenantScope.as_system(reason: "Count") { OrganizationEntitlement.where(organization: organization).count }).to eq(before_versions)
      expect(TenantScope.as_system(reason: "Count") do
        AuditLog.where(organization_id: organization.id).where.not(action: "authentication#signed_in").count
      end).to eq(before_entitlement_audits)

      # Non-dry-run PATCH with blocking org switch -> 409 Conflict
      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: %w[org.firm_ops],
          reason: "Drop tax practice while shared login active"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("entitlement_conflicts")

      # Turn off shared login so no blocking switch remains, then test client_limit confirmation flow
      organization.update!(tax_staff_shared_login_enabled: false)

      patch org_path,
        params: {
          limits: { client_limit: 1 },
          reason: "Lower client limit without confirmation"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "client_limit_below_current", "requires_confirmation" => true)
      expect(organization.reload.client_limit).to eq(5)

      # With explicit confirmation flag -> succeeds without deleting any companies!
      patch org_path,
        params: {
          limits: { client_limit: 1 },
          confirm_limit_below_current: true,
          reason: "Confirmed client limit reduction"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(organization.reload.client_limit).to eq(1)
      expect(organization.companies.live_payroll.active.count).to eq(2)
    end

    it "blocks dropping org.firm_ops under enforced mode when a company has payroll.filing_corrections_and_notices open" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "firm-ops-switch-demo" })
      assign_initial_plans!(org_modules: %w[org.firm_ops], org_mode: "enforced")
      TenantScope.with_company(demo.id) do
        CompanyModuleSwitch.create!(company: demo, key: "payroll.filing_corrections_and_notices",
          turned_on_by: super_admin, turned_on_at: Time.current)
      end

      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          reason: "Remove Firm Operations"
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("entitlement_conflicts")
      expect(response.parsed_body.dig("conflicts", "company_switches")).to contain_exactly(
        include("key" => "payroll.filing_corrections_and_notices", "company_id" => demo.id, "blocking" => true)
      )
    end

    it "blocks revoking org.firm_ops when a company has payroll.register_import open without company.register_import, and allows it once company.register_import is granted" do
      assign_initial_plans!(org_modules: %w[org.firm_ops], org_mode: "advisory",
        company_plan: "base", company_addons: [], company_mode: "advisory")
      open_switch = CompanyModuleSwitch.new(id: 99, company: company, key: "payroll.register_import", turned_on_at: Time.current)
      switch_relation = double("open_switches")
      allow(switch_relation).to receive(:joins).and_return(switch_relation)
      allow(switch_relation).to receive(:where).and_return(switch_relation)
      allow(switch_relation).to receive(:includes).and_return(switch_relation)
      allow(switch_relation).to receive(:order).and_return([ open_switch ])
      allow(CompanyModuleSwitch).to receive(:open).and_return(switch_relation)

      # Dry-run flags payroll.register_import as blocking even in advisory mode
      patch org_path,
        params: { dry_run: true, enforcement_mode: "advisory", enabled_module_keys: [] },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => false)
      expect(response.parsed_body.dig("conflicts", "has_blocking_conflicts")).to be(true)
      expect(response.parsed_body.dig("conflicts", "company_switches")).to contain_exactly(
        include(
          "key" => "payroll.register_import",
          "company_id" => company.id,
          "owning_module" => "company.register_import",
          "also_entitled_by" => %w[org.firm_ops],
          "blocking" => true
        )
      )

      # Write returns 409 Conflict
      patch org_path,
        params: { enforcement_mode: "advisory", enabled_module_keys: [], reason: "Drop Firm Ops without company add-on" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("entitlement_conflicts")
      expect(response.parsed_body.dig("conflicts", "company_switches")).to contain_exactly(
        include("key" => "payroll.register_import", "company_id" => company.id, "blocking" => true)
      )

      # Once the company holds company.register_import, revoking org.firm_ops is no longer blocked
      patch company_path,
        params: { addon_module_keys: %w[company.register_import], reason: "Grant company Register Import add-on" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body

      patch org_path,
        params: { dry_run: true, enforcement_mode: "advisory", enabled_module_keys: [] },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => true)
      expect(response.parsed_body.dig("conflicts", "company_switches")).to eq([])

      patch org_path,
        params: { enforcement_mode: "advisory", enabled_module_keys: [], reason: "Drop Firm Ops after company add-on granted" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["enabled_module_keys"]).to eq([])
    end

    it "does not falsely flag the auto-created default finance book as Firm Operations usage" do
      patch org_path,
        params: {
          dry_run: true,
          enforcement_mode: "enforced",
          enabled_module_keys: []
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("conflicts", "firm_ops_usage")).to eq([])
      expect(response.parsed_body).to include("can_apply" => true)
    end

    # Setup runs at the first instant below, before both previews.
    it "counts active seasonal seats on Guam calendar when previewing staff_seat_limit conflicts",
      frozen_at: Time.utc(2026, 12, 6, 13, 59) do
      3.times { create(:user, company: company, role: :manager) }

      travel_to Time.utc(2026, 12, 6, 13, 59) do # Dec 6 Guam -> seasonal boost active (2 + 2 = 4 >= 3)
        patch org_path,
          params: {
            dry_run: true,
            enforcement_mode: "enforced",
            limits: { staff_seat_limit: 2, seasonal_seat_limit: 2 },
            seasonal_seats_active_until: "2026-12-06"
          },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("conflicts", "limit_conflicts")).to be_empty
      end

      travel_to Time.utc(2026, 12, 6, 14, 0) do # Dec 7 Guam -> seasonal boost expired (capacity = 2 < 3)
        patch org_path,
          params: {
            dry_run: true,
            enforcement_mode: "enforced",
            limits: { staff_seat_limit: 2, seasonal_seat_limit: 2 },
            seasonal_seats_active_until: "2026-12-06"
          },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("conflicts", "limit_conflicts")).to contain_exactly(
          include("limit_key" => "staff_seat_limit", "current_count" => 3, "proposed_limit" => 2, "seasonal_boost_active" => false)
        )
      end
    end

    context "client_limit reduction detection" do
      before do
        company
        second_company
        create(:company, organization: organization, name: "Gamma Co")
      end

      it "uses the legacy organization client_limit as the prior limit when no entitlement row exists" do
        organization.update!(client_limit: 1)
        expect(OrganizationEntitlement.where(organization: organization)).not_to exist

        patch org_path,
          params: { limits: { client_limit: 2 }, reason: "Raise legacy client limit" },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(organization.reload.client_limit).to eq(2)
      end

      it "still requires confirmation when lowering an explicitly unlimited entitlement row" do
        assign_initial_plans!(org_limits: { client_limit: nil, staff_seat_limit: 5, seasonal_seat_limit: 1 })

        patch org_path,
          params: { limits: { client_limit: 2 }, reason: "Lower unlimited client limit" },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "client_limit_below_current", "requires_confirmation" => true)
        expect(organization.reload.client_limit).to be_nil
      end

      it "does not treat a non-affirmative confirm_limit_below_current string as confirmation" do
        assign_initial_plans!(org_limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 1 })

        patch org_path,
          params: { limits: { client_limit: 2 }, confirm_limit_below_current: "no", reason: "Lower without real confirmation" },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "client_limit_below_current", "requires_confirmation" => true)
        expect(organization.reload.client_limit).to eq(5)
      end
    end
  end

  describe "PATCH /api/v1/admin/companies/:id/entitlements" do
    # The whole example, setup included, runs on 2026-12-07 in Guam.
    it "supports immediate-effective updates, same-day version history, custom_domain_limit default, and never mutates operating profiles or switches",
      frozen_at: Time.utc(2026, 12, 6, 15, 0) do
      profile = ClientOperatingProfile.create!(
        company: company,
        effective_on: PayrollBusinessClock.today - 5.days,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        client_portal_enabled: false,
        employee_portal_enabled: false,
        reason: "Baseline profile"
      )
      original_profile_attrs = profile.attributes

      patch company_path,
        params: {
          effective_on: "2026-12-07",
          plan_key: "workforce_suite",
          addon_module_keys: %w[company.website company.register_import],
          payer_type: "client",
          enforcement_mode: "enforced",
          reason: "Assign Workforce Suite"
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(response.parsed_body).to include(
        "company_id" => company.id,
        "legacy" => false,
        "version" => 1,
        "effective_on" => "2026-12-07",
        "plan_key" => "workforce_suite",
        "addon_module_keys" => %w[company.website company.register_import],
        "payer_type" => "client",
        "enforcement_mode" => "enforced",
        "limits" => { "custom_domain_limit" => 1 }
      )

      # Same-day second edit updates payer_type to firm
      patch company_path,
        params: {
          payer_type: "firm",
          reason: "Switch payer to firm"
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("version" => 2, "payer_type" => "firm", "plan_key" => "workforce_suite")

      # Operating profile untouched and zero operational switches auto-opened
      expect(profile.reload.attributes).to eq(original_profile_attrs)
      expect(CompanyModuleSwitch.where(company: company)).to be_empty
      expect(EmployeeAppActivation.where(company: company)).to be_empty

      TenantScope.as_system(reason: "Verify company entitlement history and audits") do
        rows = CompanyEntitlement.where(company: company).order(:version).to_a
        expect(rows.map(&:version)).to eq([ 1, 2 ])
        expect(rows[0].superseded_at).to be_present
        expect(rows[0].ends_on).to be_nil
        expect(rows[1].superseded_at).to be_nil

        audits = AuditLog.where(record_type: "CompanyEntitlement", company_id: company.id).order(:id).to_a
        expect(audits.map(&:action)).to eq(%w[company_entitlements#assigned company_entitlements#updated])
      end
    end

    it "allows demo companies for advisory and enforced tests while refusing practice copies at the service layer (422)" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "company-ent-demo" })
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")

      patch "/api/v1/admin/companies/#{demo.id}/entitlements",
        params: { plan_key: "portals_hr", enforcement_mode: "enforced", reason: "Demo enforced test" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("company_id" => demo.id, "demo" => true, "plan_key" => "portals_hr", "enforcement_mode" => "enforced")

      patch "/api/v1/admin/companies/#{practice.id}/entitlements",
        params: { plan_key: "base", enforcement_mode: "advisory", reason: "Practice copy attempt" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body).to include("code" => "practice_copy_refused", "error" => CompanyEntitlement::PRACTICE_COPY_ERROR)
      expect(TenantScope.as_system(reason: "Verify") { CompanyEntitlement.where(company: practice) }).to be_empty
    end

    it "flags open switches, active Employee App activations, and current/future portal profiles as blocking on dry_run and refuses downgrades with 409 in both advisory and enforced modes" do
      assign_initial_plans!(company_plan: "workforce_suite", company_mode: "advisory")

      today = PayrollBusinessClock.today
      TenantScope.with_company(company.id) do
        CompanyModuleSwitch.create!(company: company, key: "hr.checklists", turned_on_by: super_admin, turned_on_at: Time.current)
        EmployeeAppActivation.create!(company: company, part: "employee_portal_enabled", activated_by: super_admin,
          activated_at: Time.current, checks: [])
        # Revoked activation should be ignored
        EmployeeAppActivation.create!(company: company, part: "subdomain_enabled", activated_by: super_admin,
          activated_at: 2.days.ago, revoked_at: 1.day.ago, revoked_by: super_admin, checks: [])
        # Past closed profile should be ignored
        ClientOperatingProfile.create!(company: company, effective_on: today - 30.days, ends_on: today - 1.day,
          version: 1, offering: "payroll_service", hours_source: "manual", client_portal_enabled: true, reason: "Past")
        # Current profile with client_portal_enabled
        current_profile = ClientOperatingProfile.create!(company: company, effective_on: today, ends_on: today + 10.days,
          version: 2, offering: "payroll_service", hours_source: "manual", client_portal_enabled: true, reason: "Current")
        # Future-scheduled profile with employee_portal_enabled
        future_profile = ClientOperatingProfile.create!(company: company, effective_on: today + 11.days, ends_on: nil,
          version: 3, offering: "payroll_service", hours_source: "manual", employee_portal_enabled: true, reason: "Future")
        @current_profile_id = current_profile.id
        @future_profile_id = future_profile.id
      end

      before_count = TenantScope.as_system(reason: "Count") { CompanyEntitlement.where(company: company).count }
      before_audits = TenantScope.as_system(reason: "Count") { AuditLog.where(company_id: company.id).count }

      # Dry-run downgrade to base in advisory mode: flags active dependents as blocking (can_apply: false) without writing
      patch company_path,
        params: { dry_run: true, plan_key: "base", enforcement_mode: "advisory" },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => false)
      advisory_conflicts = response.parsed_body.fetch("conflicts")
      expect(advisory_conflicts).to include("has_conflicts" => true, "has_blocking_conflicts" => true)
      expect(advisory_conflicts.fetch("company_switches")).to contain_exactly(include("key" => "hr.checklists", "blocking" => true))
      expect(advisory_conflicts.fetch("employee_app_activations")).to contain_exactly(include("part" => "employee_portal_enabled", "blocking" => true))
      expect(advisory_conflicts.fetch("operating_profiles")).to contain_exactly(
        include("id" => @current_profile_id, "blocking" => true),
        include("id" => @future_profile_id, "blocking" => true)
      )

      # Advisory downgrade with active dependents is refused with 409 Conflict (no advisory bypass)
      patch company_path,
        params: { plan_key: "base", enforcement_mode: "advisory", reason: "Assign Base in advisory mode" },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect_no_store
      expect(response.parsed_body).to include("code" => "entitlement_conflicts")
      expect(response.parsed_body.dig("conflicts", "has_blocking_conflicts")).to be(true)
      expect(response.parsed_body.dig("conflicts", "company_switches")).to contain_exactly(include("key" => "hr.checklists", "blocking" => true))
      expect(response.parsed_body.dig("conflicts", "employee_app_activations")).to contain_exactly(include("part" => "employee_portal_enabled", "blocking" => true))
      expect(response.parsed_body.dig("conflicts", "operating_profiles").pluck("id")).to eq([ @current_profile_id, @future_profile_id ])

      # Enforced downgrade with active dependents is also refused with 409 Conflict
      patch company_path,
        params: { plan_key: "base", enforcement_mode: "enforced", reason: "Attempt enforced downgrade with open switches" },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:conflict), response.body
      expect_no_store
      expect(response.parsed_body).to include("code" => "entitlement_conflicts")
      enforced_conflicts = response.parsed_body.fetch("conflicts")
      expect(enforced_conflicts).to include("has_blocking_conflicts" => true)
      expect(enforced_conflicts.fetch("company_switches")).to contain_exactly(include("key" => "hr.checklists", "blocking" => true))
      expect(enforced_conflicts.fetch("employee_app_activations")).to contain_exactly(include("part" => "employee_portal_enabled", "blocking" => true))
      expect(enforced_conflicts.fetch("operating_profiles").pluck("id")).to eq([ @current_profile_id, @future_profile_id ])

      # Neither dry-run nor refused downgrades wrote entitlement rows or audit logs
      expect(TenantScope.as_system(reason: "Count") { CompanyEntitlement.where(company: company).count }).to eq(before_count)
      expect(TenantScope.as_system(reason: "Count") { AuditLog.where(company_id: company.id).count }).to eq(before_audits)
    end

    it "renders 409 Conflict when Updater raises a base Updater::Error (such as a concurrent company transfer)" do
      allow_any_instance_of(PlatformEntitlements::Updater)
        .to receive(:update_company!)
        .and_raise(PlatformEntitlements::Updater::Error, "Company moved to another organization; try again")

      patch company_path,
        params: { plan_key: "base", reason: "Concurrent transfer race" },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to eq(
        "error" => "Company moved to another organization; try again",
        "code" => "entitlement_update_conflict"
      )
    end

    it "renders retryable 409 Conflict when ActiveRecord::Deadlocked or ActiveRecord::LockWaitTimeout occurs" do
      [ ActiveRecord::Deadlocked.new("deadlock detected"), ActiveRecord::LockWaitTimeout.new("lock timeout") ].each do |lock_error|
        allow_any_instance_of(PlatformEntitlements::Updater)
          .to receive(:update_company!)
          .and_raise(lock_error)

        patch company_path,
          params: { plan_key: "base", reason: "Transient lock contention" },
          headers: step_up_headers, as: :json

        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to eq(
          "error" => "Concurrent tenant update in progress; retry the entitlement change.",
          "code" => "entitlement_lock_conflict"
        )
      end
    end

    it "refuses downgrading workforce_suite to portals_hr on an enforced demo company while timekeeping.phone_clock is open" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tk-downgrade-demo" })
      PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Assign workforce suite")
        .assign_company!(company: demo, plan_key: "workforce_suite", enforcement_mode: "enforced")
      TenantScope.with_company(demo.id) do
        CompanyModuleSwitch.create!(company: demo, key: "timekeeping.phone_clock", turned_on_by: super_admin, turned_on_at: Time.current)
      end

      patch "/api/v1/admin/companies/#{demo.id}/entitlements",
        params: { plan_key: "portals_hr", reason: "Downgrade off timekeeping" },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("entitlement_conflicts")
      expect(response.parsed_body.dig("conflicts", "company_switches")).to contain_exactly(
        include("key" => "timekeeping.phone_clock", "owning_module" => "company.timekeeping", "blocking" => true)
      )
    end
  end
end
