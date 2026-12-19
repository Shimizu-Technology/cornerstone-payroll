# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Typed four-surface downgrade preview & atomic revocation cascade", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, client_limit: 5) }
  let(:company) { create(:company, organization: organization, name: "Alpha Payroll Co") }
  let(:second_company) { create(:company, organization: organization, name: "Beta Payroll Co") }
  let(:super_admin) { create(:user, company: company, organization: organization, role: :super_admin, clerk_id: "user_p109_super_admin") }
  let(:org_path) { "/api/v1/admin/organizations/#{organization.id}/entitlements" }
  let(:company_path) { "/api/v1/admin/companies/#{company.id}/entitlements" }

  def step_up_headers(user = super_admin, extra_headers: {}, **claims)
    defaults = { two_factor_enabled: true, fva: [ 20, 0 ] }
    bearer(user.clerk_id, **defaults.merge(claims)).merge(extra_headers)
  end

  def assign_initial_plans!(org_modules: %w[org.firm_ops org.tax_practice], org_mode: "enforced",
                            company_plan: "workforce_suite", company_addons: [], company_mode: "enforced",
                            org_limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 1 },
                            target_company: company)
    assigner = PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Initial plan setup")
    TenantScope.as_system(reason: "Spec initial entitlements") do
      assigner.assign_organization!(organization: organization, enforcement_mode: org_mode,
        enabled_module_keys: org_modules, limits: org_limits)
      assigner.assign_company!(company: target_company, plan_key: company_plan, addon_module_keys: company_addons,
        enforcement_mode: company_mode, payer_type: "firm")
    end
  end

  describe "Organization downgrade preview, drift rejection, and atomic revocation cascade" do
    let!(:demo_company) do
      create(:company, organization: organization, name: "Demo Payroll Co", payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p109-org-cascade-demo" })
    end

    before do
      assign_initial_plans!(org_modules: %w[org.firm_ops org.tax_practice], org_mode: "enforced")
      TenantScope.as_system(reason: "Open org and company switches for p1.09 spec") do
        @firm_ops_switch = OrganizationModuleSwitch.create!(
          organization: organization,
          key: OrganizationModuleSwitch::FIRM_OPS_KEY,
          turned_on_at: 2.days.ago,
          turned_on_by: super_admin,
          checks: { "organization_active" => { "status" => "passed" } }
        )
        @tax_login_switch = OrganizationModuleSwitch.create!(
          organization: organization,
          key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          turned_on_at: 1.day.ago,
          turned_on_by: super_admin,
          checks: { "organization_active" => { "status" => "passed" } }
        )
        organization.update!(tax_staff_shared_login_enabled: true)

        @filing_switch = CompanyModuleSwitch.create!(
          company: demo_company,
          key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
          turned_on_at: 1.day.ago,
          turned_on_by: super_admin,
          checks: []
        )
        # Core Payroll switch must stay open and untouched by org revocation
        @remittance_switch = CompanyModuleSwitch.create!(
          company: company,
          key: "payroll.remittance_estimates",
          turned_on_at: 1.day.ago,
          turned_on_by: super_admin,
          checks: []
        )
      end
    end

    it "returns a typed four-surface confirmation_payload on dry_run, refuses malformed/drifted payloads with 409, and atomically cascades on confirmation" do
      # 1. Dry-run preview returns exact typed confirmation_payload covering open org & company switches
      patch org_path,
        params: { dry_run: true, enforcement_mode: "enforced", enabled_module_keys: [] },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expected_payload = {
        "organization_switch_ids" => [ @firm_ops_switch.id, @tax_login_switch.id ].sort,
        "company_switch_ids" => [ @filing_switch.id ],
        "employee_app_activation_ids" => [],
        "client_portal_profile_ids" => []
      }
      expect(body).to include(
        "dry_run" => true,
        "can_apply" => false,
        "requires_confirmation" => true,
        "confirmation_flags_required" => [ "confirm_downgrade" ],
        "confirmation_payload" => expected_payload
      )
      expect(body.dig("conflicts", "confirmation_payload")).to eq(expected_payload)
      expect(body.dig("conflicts", "organization_switches")).to contain_exactly(
        include("id" => @firm_ops_switch.id, "key" => "org.firm_ops.enabled", "owning_module" => "org.firm_ops", "blocking" => true),
        include("id" => @tax_login_switch.id, "key" => "org.tax_staff_shared_login", "owning_module" => "org.tax_practice", "blocking" => true)
      )
      expect(body.dig("conflicts", "company_switches")).to contain_exactly(
        include("id" => @filing_switch.id, "key" => "payroll.filing_corrections_and_notices", "company_id" => demo_company.id, "blocking" => true)
      )

      # Dry-run with matching confirm_downgrade reports can_apply: true without writing anything
      patch org_path,
        params: { dry_run: true, enforcement_mode: "enforced", enabled_module_keys: [], confirm_downgrade: expected_payload },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("dry_run" => true, "can_apply" => true)

      # 2. Malformed, partial, wrong-type, and duplicate-ID confirm_downgrade payloads return 409 Conflict
      malformed_payloads = [
        "yes",
        expected_payload.except("client_portal_profile_ids"),
        expected_payload.merge("organization_switch_ids" => [ @firm_ops_switch.id.to_s, @tax_login_switch.id.to_s ]),
        expected_payload.merge("company_switch_ids" => [ @filing_switch.id, @filing_switch.id ]),
        expected_payload.merge("extra_surface_ids" => [])
      ]
      malformed_payloads.each do |bad_payload|
        patch org_path,
          params: { enforcement_mode: "enforced", enabled_module_keys: [], reason: "Malformed confirm", confirm_downgrade: bad_payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:conflict), "expected 409 for #{bad_payload.inspect}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("downgrade_confirmation_invalid")
        expect(response.parsed_body["confirmation_payload"]).to eq(expected_payload)
      end

      # 3. Drifted confirm_downgrade (missing ID or extra ID) returns 409 Conflict with zero partial writes
      drifted_payloads = [
        expected_payload.merge("organization_switch_ids" => [ @firm_ops_switch.id ]),
        expected_payload.merge("company_switch_ids" => [ @filing_switch.id, 999_999 ]),
        expected_payload.merge("employee_app_activation_ids" => [ 123 ])
      ]
      drifted_payloads.each do |stale_payload|
        patch org_path,
          params: { enforcement_mode: "enforced", enabled_module_keys: [], reason: "Stale confirm", confirm_downgrade: stale_payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:conflict), "expected 409 for #{stale_payload.inspect}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("downgrade_confirmation_stale")
        expect(response.parsed_body["confirmation_payload"]).to eq(expected_payload)
      end

      # Verify zero partial writes occurred after all refused requests
      TenantScope.as_system(reason: "Verify zero partial writes") do
        expect(@firm_ops_switch.reload).to be_open
        expect(@tax_login_switch.reload).to be_open
        expect(@filing_switch.reload).to be_open
        expect(organization.reload.tax_staff_shared_login_enabled?).to be(true)
        expect(OrganizationEntitlement.current.find_by(organization: organization).enabled_module_keys)
          .to contain_exactly("org.firm_ops", "org.tax_practice")
      end

      # 4. Confirmed PATCH with exact matching confirmation_payload executes atomically!
      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          reason: "Client downgraded firm add-ons",
          confirm_downgrade: expected_payload
        },
        headers: step_up_headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["enabled_module_keys"]).to eq([])
      expect(response.parsed_body["cascade"]).to include(
        "revoked_organization_switch_ids" => [ @firm_ops_switch.id, @tax_login_switch.id ].sort,
        "revoked_company_switch_ids" => [ @filing_switch.id ],
        "revoked_employee_app_activation_ids" => [],
        "updated_profile_ids" => [],
        "cleared_tax_staff_shared_login_flag" => true
      )

      TenantScope.as_system(reason: "Verify atomic org revocation cascade and insert-only audit logs") do
        expect(@firm_ops_switch.reload).not_to be_open
        expect(@firm_ops_switch.turned_off_by_id).to eq(super_admin.id)
        expect(@firm_ops_switch.off_reason).to eq("plan_revoked: Client downgraded firm add-ons")

        expect(@tax_login_switch.reload).not_to be_open
        expect(@tax_login_switch.turned_off_by_id).to eq(super_admin.id)
        expect(@tax_login_switch.off_reason).to eq("plan_revoked: Client downgraded firm add-ons")
        expect(organization.reload.tax_staff_shared_login_enabled?).to be(false)

        expect(@filing_switch.reload).not_to be_open
        expect(@filing_switch.turned_off_by_id).to eq(super_admin.id)
        expect(@filing_switch.off_reason).to eq("plan_revoked: Client downgraded firm add-ons")

        # Core Payroll switch stays open!
        expect(@remittance_switch.reload).to be_open

        org_switch_audits = AuditLog.where(
          organization_id: organization.id,
          action: "organization_module_switch#turned_off",
          record_type: "OrganizationModuleSwitch"
        ).order(:id).to_a
        expect(org_switch_audits.map(&:record_id)).to contain_exactly(@firm_ops_switch.id, @tax_login_switch.id)
        expect(org_switch_audits.all? { |a| a.metadata["cascade_source"] == "plan_revoked" }).to be(true)

        company_switch_audit = AuditLog.find_by!(
          organization_id: organization.id,
          company_id: demo_company.id,
          action: "module_switch#turned_off",
          record_type: "CompanyModuleSwitch",
          record_id: @filing_switch.id
        )
        expect(company_switch_audit.metadata).to include(
          "key" => "payroll.filing_corrections_and_notices",
          "reason" => "plan_revoked: Client downgraded firm add-ons",
          "cascade_source" => "plan_revoked"
        )

        entitlement_audit = AuditLog.where(
          organization_id: organization.id,
          record_type: "OrganizationEntitlement",
          action: "organization_entitlements#updated"
        ).order(:id).last
        expect(entitlement_audit.metadata).to include(
          "revoked_organization_switch_ids" => [ @firm_ops_switch.id, @tax_login_switch.id ].sort,
          "revoked_company_switch_ids" => [ @filing_switch.id ],
          "cleared_tax_staff_shared_login_flag" => true
        )
      end

      # 5. TaxStaffAccess::Verifier immediately refuses shared login after org.tax_practice revocation
      tax_staff = create(:user, company: company, organization: organization, role: :org_admin, clerk_id: "user_p109_tax_staff")
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: tax_staff,
        tax_role: "admin",
        tax_user_id: 101,
        granted_by: super_admin,
        granted_at: Time.current
      )
      fake_verifier = instance_double(ClerkTokenVerifier, clerk_issuer: "https://clerk.example.test", verify: {
        "sub" => tax_staff.clerk_id,
        "azp" => "https://tax.shimizu-technology.com",
        "iat" => Time.current.to_i,
        "fva" => [ 0, 0 ],
        "two_factor_enabled" => true
      })
      verification = TaxStaffAccess::Verifier.new(
        token: "valid-token",
        origin: "https://tax.shimizu-technology.com",
        env: { "TAX_STAFF_ALLOWED_ORIGINS" => "https://tax.shimizu-technology.com" },
        token_verifier: fake_verifier
      ).call
      expect(verification.status).to eq(:forbidden)
      expect(verification.body[:code]).to eq("feature_disabled")
    end

    it "supports combining confirm_downgrade and confirm_limit_below_current in one atomic organization PATCH" do
      second_company # 2 active live payroll companies

      patch org_path,
        params: { dry_run: true, enforcement_mode: "enforced", enabled_module_keys: [], limits: { client_limit: 1 } },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      payload = response.parsed_body.fetch("confirmation_payload")
      expect(response.parsed_body["confirmation_flags_required"]).to contain_exactly("confirm_downgrade", "confirm_limit_below_current")

      # Confirming only downgrade without confirm_limit_below_current still returns 409 client_limit_below_current
      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          limits: { client_limit: 1 },
          confirm_downgrade: payload,
          reason: "Missing limit confirmation"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("client_limit_below_current")
      expect(@firm_ops_switch.reload).to be_open # rolled back!

      # Confirming both succeeds atomically
      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          limits: { client_limit: 1 },
          confirm_downgrade: payload,
          confirm_limit_below_current: true,
          reason: "Confirmed downgrade and limit reduction"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(organization.reload.client_limit).to eq(1)
      expect(@firm_ops_switch.reload).not_to be_open
      expect(@tax_login_switch.reload).not_to be_open
      expect(@filing_switch.reload).not_to be_open
    end

    it "enforces post-revocation 403 module_not_entitled on Firm Operations writes while preserving historical read access" do
      TenantScope.as_system(reason: "Seed historical Firm Ops records") do
        @billing_profile = create(:invoice_billing_profile, organization: organization, is_default: true)
        @recipient = create(:invoice_recipient, organization: organization, company: company)
        @invoice = create(:invoice, :with_line_item, organization: organization, company: company,
          invoice_billing_profile: @billing_profile, invoice_recipient: @recipient, status: "open")
        vendor = ExpenseVendor.create!(organization: organization, name: "Guam Office Supply")
        @expense = Expense.create!(
          organization: organization,
          finance_book: @invoice.finance_book,
          expense_vendor: vendor,
          category: "office_supplies",
          description: "Historical office supplies",
          expense_on: PayrollBusinessClock.today,
          total_amount: 125.00,
          created_by: super_admin
        )
        @transmittal = GeneralTransmittal.create!(
          company: company,
          created_by: super_admin,
          title: "Historical transmittal",
          transmittal_date: PayrollBusinessClock.today,
          status: "draft"
        )
      end

      patch org_path,
        params: { dry_run: true, enforcement_mode: "enforced", enabled_module_keys: [] },
        headers: step_up_headers, as: :json
      payload = response.parsed_body.fetch("confirmation_payload")

      patch org_path,
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          confirm_downgrade: payload,
          reason: "Revoke Firm Ops for retention test"
        },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:ok), response.body

      # New Firm Operations writes refused immediately with 403 module_not_entitled
      post "/api/v1/admin/invoices",
        params: { invoice: { company_id: company.id, invoice_recipient_id: @recipient.id } },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("module_not_entitled")

      post "/api/v1/admin/expenses",
        params: { expense: { description: "New expense", amount_cents: 1000 } },
        headers: step_up_headers, as: :json
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("module_not_entitled")

      # Historical Firm Operations reads & audit logs remain 200 OK
      get "/api/v1/admin/invoices/#{@invoice.id}", headers: step_up_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/expenses/#{@expense.id}", headers: step_up_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/general_transmittals/#{@transmittal.id}", headers: step_up_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/audit_logs", headers: step_up_headers
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "Company downgrade cascade, baseline invariance, future profiles, dormant options, ParityChecker, and subdomain cache invalidation" do
    let(:today) { Date.new(2026, 12, 7) }
    let(:guam_time) { Time.utc(2026, 12, 6, 15, 0) } # 2026-12-07 01:00 Guam

    it "atomically closes company switches, Employee App activations, current & future profiles, clears lifecycle state, invalidates subdomain cache, and keeps ParityChecker green" do
      travel_to guam_time do
        company.update!(subdomain_slug: "alpha-p109-co")
        assign_initial_plans!(company_plan: "workforce_suite", company_mode: "enforced")

        activated_at = 3.days.ago.change(usec: 0)
        TenantScope.with_company(company.id) do
          @hr_parent = CompanyModuleSwitch.create!(company: company, key: "hr.checklists", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @hr_child = CompanyModuleSwitch.create!(company: company, key: "hr.i9_dates", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @core_switch = CompanyModuleSwitch.create!(company: company, key: "payroll.remittance_estimates", turned_on_at: 2.days.ago, turned_on_by: super_admin)

          @act_master = EmployeeAppActivation.create!(company: company, part: EmployeeAppSwitch::MASTER, activated_by: super_admin, activated_at: 2.days.ago, checks: [])
          @act_subdomain = EmployeeAppActivation.create!(company: company, part: EmployeeAppSwitch::SUBDOMAIN, activated_by: super_admin, activated_at: 2.days.ago, checks: [])
          @act_stubs = EmployeeAppActivation.create!(company: company, part: "employee_portal.features.stubs", activated_by: super_admin, activated_at: 2.days.ago, checks: [])

          # v1 clean legacy baseline
          v1_base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 30)
          @v1_baseline = ClientOperatingProfile.create!(v1_base.merge(version: 1, ends_on: today - 11))
          v1_values = OperatingProfileCatalog.values_for(@v1_baseline)

          # v2 active today with client portal, employee portal, subdomain, and lifecycle activation set (audited)
          v2_values = v1_values.merge(
            "client_portal_enabled" => true,
            "employee_portal_enabled" => true,
            "subdomain_enabled" => true,
            "client_portal.employee_lifecycle_mode" => "client_managed",
            "employee_portal.features.stubs" => true
          )
          v2_changed = v2_values.keys.reject { |k| v2_values[k] == v1_values[k] }
          @v1_profile = ClientOperatingProfile.create!(
            OperatingProfileCatalog.attributes_from(v2_values).merge(
              company: company,
              effective_on: today - 10,
              ends_on: today + 13,
              version: 2,
              changed_by: super_admin,
              reason: "Enable portals",
              lifecycle_mode_activated_at: activated_at,
              lifecycle_mode_activation_failed_at: 4.days.ago.change(usec: 0),
              lifecycle_mode_activation_blockers: { "stale" => true }
            )
          )
          AuditLog.record!(
            user: super_admin,
            company_id: company.id,
            organization_id: organization.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name,
            record_id: @v1_profile.id,
            subject_name: company.name,
            event_category: "configuration",
            metadata: {
              version: 2,
              effective_on: (today - 10).iso8601,
              reason: "Enable portals",
              amended: false,
              changed_fields: v2_changed,
              before_values: v1_values.slice(*v2_changed),
              after_values: v2_values.slice(*v2_changed)
            }
          )

          # v3 future-scheduled profile with client portal & employee portal enabled + lifecycle state (audited)
          v3_values = v2_values.merge("year_end.contact.name" => "Scheduled Contact")
          @v2_future = ClientOperatingProfile.create!(
            OperatingProfileCatalog.attributes_from(v3_values).merge(
              company: company,
              effective_on: today + 14,
              ends_on: nil,
              version: 3,
              changed_by: super_admin,
              reason: "Scheduled future update",
              lifecycle_mode_activated_at: activated_at,
              lifecycle_mode_activation_blockers: { "check" => "pending" }
            )
          )
          AuditLog.record!(
            user: super_admin,
            company_id: company.id,
            organization_id: organization.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name,
            record_id: @v2_future.id,
            subject_name: company.name,
            event_category: "configuration",
            metadata: {
              version: 3,
              effective_on: (today + 14).iso8601,
              reason: "Scheduled future update",
              amended: false,
              changed_fields: [ "year_end.contact.name" ],
              before_values: { "year_end.contact.name" => v2_values["year_end.contact.name"] },
              after_values: { "year_end.contact.name" => "Scheduled Contact" }
            }
          )
        end

        # Warm the subdomain registry cache before downgrade
        TenantSubdomainRegistry.invalidate!
        origin = TenantSubdomainRegistry.tenant_origin("alpha-p109-co")
        expect(TenantSubdomainRegistry.enabled_origin_company_id(origin)).to eq(company.id)

        # Dry-run preview returns all affected IDs across surfaces 2, 3, and 4
        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        expected_payload = {
          "organization_switch_ids" => [],
          "company_switch_ids" => [ @hr_parent.id, @hr_child.id ].sort,
          "employee_app_activation_ids" => [ @act_master.id, @act_subdomain.id, @act_stubs.id ].sort,
          "client_portal_profile_ids" => [ @v1_profile.id, @v2_future.id ].sort
        }
        expect(response.parsed_body["confirmation_payload"]).to eq(expected_payload)

        # Confirmed downgrade executes atomically
        patch company_path,
          params: {
            plan_key: "base",
            enforcement_mode: "enforced",
            reason: "Downgrade to Core Payroll",
            confirm_downgrade: expected_payload
          },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["plan_key"]).to eq("base")

        # Subdomain cache immediately drops revoked company!
        expect(TenantSubdomainRegistry.enabled_origin_company_id(origin)).to be_nil

        TenantScope.with_company(company.id) do
          # Surface 2: HR switches closed with plan_revoked; Core Payroll switch untouched
          expect(@hr_parent.reload).not_to be_open
          expect(@hr_parent.off_reason).to eq("plan_revoked: Downgrade to Core Payroll")
          expect(@hr_child.reload).not_to be_open
          expect(@hr_child.off_reason).to eq("plan_revoked: Downgrade to Core Payroll")
          expect(@core_switch.reload).to be_open

          # Surface 3: All Employee App activations revoked with plan_revoked
          expect(EmployeeAppActivation.open.where(company_id: company.id)).to be_empty
          [ @act_master, @act_subdomain, @act_stubs ].each do |act|
            act.reload
            expect(act.revoked_at).to be_present
            expect(act.revoked_by_id).to eq(super_admin.id)
            expect(act.revoke_reason).to eq("plan_revoked: Downgrade to Core Payroll")
          end

          # Surface 4: Current (split v4) and future (amended v3) profiles have portals & Employee App flags off
          # AND all 3 lifecycle_mode_activation_* columns cleared!
          v4_today = ClientOperatingProfile.for_date(company.id, today)
          expect(v4_today.version).to eq(4)
          expect(v4_today).to have_attributes(
            client_portal_enabled: false,
            employee_portal_enabled: false,
            lifecycle_mode_activated_at: nil,
            lifecycle_mode_activation_failed_at: nil,
            lifecycle_mode_activation_blockers: {}
          )
          expect(v4_today.option_value("subdomain_enabled")).to be(false)
          expect(v4_today.option_value("employee_portal.features.stubs")).to be(false)

          @v2_future.reload
          expect(@v2_future).to have_attributes(
            client_portal_enabled: false,
            employee_portal_enabled: false,
            lifecycle_mode_activated_at: nil,
            lifecycle_mode_activation_failed_at: nil,
            lifecycle_mode_activation_blockers: {}
          )
          expect(@v2_future.option_value("subdomain_enabled")).to be(false)

          # v4 split ahead of v3 recorded parent_version: 2 in audit
          v4_audit = AuditLog.find_by!(
            company_id: company.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name,
            record_id: v4_today.id
          )
          expect(v4_audit.metadata["parent_version"]).to eq(2)

          # ParityChecker passes on both today and future date!
          expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today)).to be_passed
          expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today + 14)).to be_passed

          # Subsequent future-dated UpdateService save allocates v5 cleanly via maximum(:version) + 1
          # (ahead of v3) and keeps ParityChecker green across all dates.
          create(:pay_period, company: company, status: "draft",
            start_date: today + 28, end_date: today + 41, pay_date: today + 46)
          v5_future = ClientOperatingProfiles::UpdateService.new(
            company: company,
            actor: super_admin,
            effective_on: (today + 28).iso8601,
            changes: { "year_end.contact.name" => "Post-Downgrade Contact" },
            reason: "Schedule post-downgrade contact update",
            lock_version: @v2_future.lock_version
          ).call
          expect(v5_future.version).to eq(5)
          expect(v5_future.effective_on).to eq(today + 28)
          expect(v5_future.option_value("year_end.contact.name")).to eq("Post-Downgrade Contact")

          v5_audit = AuditLog.find_by!(
            company_id: company.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name,
            record_id: v5_future.id
          )
          expect(v5_audit.metadata["parent_version"]).to eq(3)

          parity_today = ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today)
          parity_future = ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today + 14)
          parity_v5 = ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today + 28)
          expect(parity_today).to be_passed, parity_today.differences.inspect
          expect(parity_future).to be_passed, parity_future.differences.inspect
          expect(parity_v5).to be_passed, parity_v5.differences.inspect
        end

        # Post-downgrade enforcement: turning hr.checklists back on returns 403 module_not_entitled
        patch "/api/v1/admin/companies/#{company.id}/module_switches",
          params: { key: "hr.checklists", on: true, expected_id: @hr_parent.id },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:forbidden), response.body
        expect(response.parsed_body["code"]).to eq("module_not_entitled")
      end
    end

    it "downgrades cleanly on a v1 legacy workbook baseline, preserving v1, workbook EffectiveSettings, legacy_pinned, explicit_override_keys, and ParityChecker parity" do
      travel_to guam_time do
        company.update!(
          pay_frequency: "biweekly",
          payroll_intake_source_types: %w[cornerstone_workbook],
          payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } }
        )
        create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "manual",
          effective_on: today - 29, ends_on: today - 16, confirmed_by: super_admin)
        create(:company_pay_schedule, company: company, effective_on: today - 15, confirmed_by: super_admin)
        earlier_period = create(:pay_period, :committed, company: company,
          start_date: today - 29, end_date: today - 16, pay_date: today - 11)
        current_period = create(:pay_period, company: company,
          start_date: today - 15, end_date: today - 1, pay_date: today + 4)

        assign_initial_plans!(company_plan: "portals_hr", company_mode: "enforced")

        TenantScope.with_company(company.id) do
          attrs = ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(company, before: today)
          @baseline = ClientOperatingProfile.create!(
            attrs.merge(
              client_portal_enabled: true,
              legacy_pinned: true,
              explicit_override_keys: [ "tips.default" ]
            )
          )
          expect(@baseline.legacy_workbook_baseline?).to be(true)
          @baseline_options_before = @baseline.options.deep_dup
          @earlier_before = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: earlier_period)
          @current_before = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: current_period)
          @today_before = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", on: today)
          expect(@today_before.tips_default).to eq("already_paid_out")
        end

        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        payload = response.parsed_body.fetch("confirmation_payload")
        expect(payload["client_portal_profile_ids"]).to eq([ @baseline.id ])

        patch company_path,
          params: {
            plan_key: "base",
            enforcement_mode: "enforced",
            reason: "Downgrade v1 workbook baseline client",
            confirm_downgrade: payload
          },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.with_company(company.id) do
          # v1 baseline row stays intact (only ends_on closed to yesterday)
          @baseline.reload
          expect(@baseline.version).to eq(1)
          expect(@baseline.ends_on).to eq(today - 1)
          expect(@baseline.client_portal_enabled).to be(true)
          expect(@baseline.options).to eq(@baseline_options_before)
          expect(@baseline.legacy_pinned).to be(true)
          expect(@baseline.explicit_override_keys).to eq([ "tips.default" ])

          # v2 carries legacy_pinned, explicit_override_keys, BaselineSplit values, and workbook defaults inheritance
          v2 = ClientOperatingProfile.for_date(company.id, today)
          expect(v2.version).to eq(2)
          expect(v2.client_portal_enabled).to be(false)
          expect(v2.legacy_pinned).to be(true)
          expect(v2.explicit_override_keys).to eq([ "tips.default" ])
          expect(v2.inherits_legacy_workbook_defaults?).to be(true)
          expect(v2.option_value("tips.default")).to eq("already_paid_out")
          expect(v2.option_value("intake.required_sources")).to be_nil

          # Exact resolved workbook EffectiveSettings unchanged before == after (including v2 on today)!
          earlier_after = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: earlier_period)
          current_after = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: current_period)
          today_after = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", on: today)
          expect(earlier_after).to eq(@earlier_before)
          expect(current_after).to eq(@current_before)
          expect(today_after.source).to eq("operating_profile")
          expect(
            [ today_after.tips_default, today_after.overtime_mode, today_after.workweek_alignment, today_after.required_sources ]
          ).to eq(
            [ @today_before.tips_default, @today_before.overtime_mode, @today_before.workweek_alignment, @today_before.required_sources ]
          )

          # ParityChecker passes with 0 differences!
          parity = ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today)
          expect(parity).to be_passed, parity.differences.inspect
        end
      end
    end

    it "downgrades cleanly with non-default dormant/dependent portal options without change_errors crashes" do
      travel_to guam_time do
        client_user = create(:user, company: company, organization: organization, role: :client)
        assign_initial_plans!(company_plan: "portals_hr", company_mode: "enforced")

        TenantScope.with_company(company.id) do
          base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 20)
          v1 = ClientOperatingProfile.create!(base.merge(version: 1, ends_on: today - 16))
          v1_values = OperatingProfileCatalog.values_for(v1)
          v2_values = v1_values.merge(
            "client_portal_enabled" => true,
            "employee_portal_enabled" => true,
            "client_portal.employee_lifecycle_mode" => "client_managed",
            "client_portal.uploaders" => [ client_user.id ],
            "client_portal.sensitive_documents_visible" => true,
            "client_portal.review_first.profile" => false,
            "employee_portal.former_access_years" => 5,
            "employee_portal.features.stubs" => true
          )
          changed = v2_values.keys.reject { |k| v2_values[k] == v1_values[k] }
          @profile = ClientOperatingProfile.create!(
            OperatingProfileCatalog.attributes_from(v2_values).merge(
              company: company,
              effective_on: today - 15,
              version: 2,
              changed_by: super_admin,
              reason: "Configure portal options",
              lifecycle_mode_activated_at: 2.days.ago.change(usec: 0),
              lifecycle_mode_activation_failed_at: 3.days.ago.change(usec: 0),
              lifecycle_mode_activation_blockers: { "blocker" => "old" }
            )
          )
          AuditLog.record!(
            user: super_admin,
            company_id: company.id,
            organization_id: organization.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name,
            record_id: @profile.id,
            subject_name: company.name,
            event_category: "configuration",
            metadata: {
              version: 2,
              effective_on: (today - 15).iso8601,
              reason: "Configure portal options",
              amended: false,
              changed_fields: changed,
              before_values: v1_values.slice(*changed),
              after_values: v2_values.slice(*changed)
            }
          )
        end

        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        payload = response.parsed_body.fetch("confirmation_payload")

        patch company_path,
          params: {
            plan_key: "base",
            enforcement_mode: "enforced",
            reason: "Downgrade with dormant dependent portal options",
            confirm_downgrade: payload
          },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.with_company(company.id) do
          v2 = ClientOperatingProfile.for_date(company.id, today)
          expect(v2).to have_attributes(
            client_portal_enabled: false,
            employee_portal_enabled: false,
            lifecycle_mode_activated_at: nil,
            lifecycle_mode_activation_failed_at: nil,
            lifecycle_mode_activation_blockers: {}
          )
          # Dormant dependent portal options remain preserved as configured!
          expect(v2.option_value("client_portal.employee_lifecycle_mode")).to eq("client_managed")
          expect(v2.option_value("client_portal.uploaders")).to eq([ client_user.id ])
          expect(v2.option_value("client_portal.sensitive_documents_visible")).to be(true)
          expect(v2.option_value("client_portal.review_first.profile")).to be(false)
          expect(v2.option_value("employee_portal.former_access_years")).to eq(5)

          expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: today)).to be_passed
        end
      end
    end

    it "flags a profile whose only enabled portal flag is an EmployeeAppSwitch option key (subdomain_enabled) and clears it on confirmation" do
      travel_to guam_time do
        assign_initial_plans!(company_plan: "portals_hr", company_mode: "enforced")

        TenantScope.with_company(company.id) do
          @profile = ClientOperatingProfile.create!(
            ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 5).merge(
              version: 1,
              client_portal_enabled: false,
              employee_portal_enabled: false,
              options: { "subdomain_enabled" => true }
            )
          )
        end

        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        payload = response.parsed_body.fetch("confirmation_payload")
        expect(payload["client_portal_profile_ids"]).to eq([ @profile.id ])

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "enforced", reason: "Clear subdomain flag", confirm_downgrade: payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.with_company(company.id) do
          v2 = ClientOperatingProfile.for_date(company.id, today)
          expect(v2.option_value("subdomain_enabled")).to be(false)
        end
      end
    end

    it "revokes active EmployeeAppActivations even when no operating profile has portal flags enabled, and records plan_revoked audit" do
      travel_to guam_time do
        assign_initial_plans!(company_plan: "portals_hr", company_mode: "enforced")

        TenantScope.with_company(company.id) do
          @activation = EmployeeAppActivation.create!(
            company: company,
            part: EmployeeAppSwitch::MASTER,
            activated_by: super_admin,
            activated_at: 1.day.ago,
            checks: []
          )
        end

        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        payload = response.parsed_body.fetch("confirmation_payload")
        expect(payload).to eq(
          "organization_switch_ids" => [],
          "company_switch_ids" => [],
          "employee_app_activation_ids" => [ @activation.id ],
          "client_portal_profile_ids" => []
        )

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "enforced", reason: "Revoke stray activation", confirm_downgrade: payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.with_company(company.id) do
          expect(@activation.reload.revoked_at).to be_present
          expect(@activation.revoke_reason).to eq("plan_revoked: Revoke stray activation")
          # Did not spuriously create a baseline ClientOperatingProfile
          expect(ClientOperatingProfile.where(company_id: company.id)).to be_empty
          audit = AuditLog.where(company_id: company.id, action: EmployeeAppSwitch::AUDIT_ACTION).order(:id).last
          expect(audit.metadata).to include("cascade_source" => "plan_revoked", "revoked_activation_ids" => [ @activation.id ])
        end
      end
    end

    it "preserves read-only access to historical HR policies and audit logs after downgrading portals_hr to base" do
      travel_to guam_time do
        assign_initial_plans!(company_plan: "portals_hr", company_mode: "enforced")

        TenantScope.with_company(company.id) do
          @hr_checklists = CompanyModuleSwitch.create!(company: company, key: "hr.checklists", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @hr_policies = CompanyModuleSwitch.create!(company: company, key: "hr.policies", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @policy = CompanyPolicy.create!(
            company: company,
            title: "Historical Employee Handbook",
            owner_party: "client",
            status: "active",
            created_by: super_admin
          )
        end

        patch company_path,
          params: { dry_run: true, plan_key: "base", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        payload = response.parsed_body.fetch("confirmation_payload")

        patch company_path,
          params: { plan_key: "base", enforcement_mode: "enforced", reason: "Downgrade off Portals & HR", confirm_downgrade: payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        # New policy creation is refused while historical policy read remains 200 OK
        post "/api/v1/admin/policies",
          params: { policy: { title: "Blocked New Policy", owner_party: "client" } },
          headers: step_up_headers(super_admin, extra_headers: { "X-Company-Id" => company.id.to_s }), as: :json
        expect(response).not_to be_successful

        get "/api/v1/admin/policies",
          headers: step_up_headers(super_admin, extra_headers: { "X-Company-Id" => company.id.to_s })
        expect(response).to have_http_status(:ok), response.body
        expect(response.body).to include("Historical Employee Handbook")

        get "/api/v1/admin/policies/#{@policy.id}",
          headers: step_up_headers(super_admin, extra_headers: { "X-Company-Id" => company.id.to_s })
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "downgrades workforce_suite to portals_hr closing only timekeeping.phone_clock while leaving Portals & HR switches and profiles open" do
      travel_to guam_time do
        demo = create(:company, organization: organization, name: "Demo TK Co", payroll_environment: "live", demo: true,
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p109-tk-downgrade-demo" })
        assign_initial_plans!(company_plan: "workforce_suite", company_mode: "enforced", target_company: demo)

        TenantScope.with_company(demo.id) do
          @phone_clock = CompanyModuleSwitch.create!(company: demo, key: "timekeeping.phone_clock", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @hr_checklists = CompanyModuleSwitch.create!(company: demo, key: "hr.checklists", turned_on_at: 2.days.ago, turned_on_by: super_admin)
          @profile = ClientOperatingProfile.create!(
            ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(demo, effective_on: today - 5).merge(
              version: 1,
              client_portal_enabled: true
            )
          )
        end

        demo_path = "/api/v1/admin/companies/#{demo.id}/entitlements"
        patch demo_path,
          params: { dry_run: true, plan_key: "portals_hr", enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        payload = response.parsed_body.fetch("confirmation_payload")
        expect(payload).to eq(
          "organization_switch_ids" => [],
          "company_switch_ids" => [ @phone_clock.id ],
          "employee_app_activation_ids" => [],
          "client_portal_profile_ids" => []
        )

        patch demo_path,
          params: { plan_key: "portals_hr", enforcement_mode: "enforced", reason: "Drop Timekeeping only", confirm_downgrade: payload },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.with_company(demo.id) do
          expect(@phone_clock.reload).not_to be_open
          expect(@phone_clock.off_reason).to eq("plan_revoked: Drop Timekeeping only")
          expect(@hr_checklists.reload).to be_open
          expect(@profile.reload.client_portal_enabled).to be(true)
        end
      end
    end

    it "respects also_entitled_by for payroll.register_import when revoking company.register_import with vs without org.firm_ops" do
      travel_to guam_time do
        assign_initial_plans!(org_modules: %w[org.firm_ops], org_mode: "enforced",
          company_plan: "base", company_addons: %w[company.register_import], company_mode: "enforced")

        open_switch = CompanyModuleSwitch.new(id: 777, company: company, key: "payroll.register_import", turned_on_at: Time.current)
        allow(CompanyModuleSwitch).to receive(:open).and_return(
          instance_double(ActiveRecord::Relation, where: instance_double(ActiveRecord::Relation, order: [ open_switch ]))
        )

        # While org holds org.firm_ops, revoking company.register_import has ZERO conflict on payroll.register_import
        patch company_path,
          params: { dry_run: true, addon_module_keys: [], enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("can_apply" => true)
        expect(response.parsed_body["confirmation_payload"]).to eq(
          "organization_switch_ids" => [],
          "company_switch_ids" => [],
          "employee_app_activation_ids" => [],
          "client_portal_profile_ids" => []
        )

        # Once org lacks org.firm_ops, revoking company.register_import flags payroll.register_import in confirmation_payload
        TenantScope.as_system(reason: "Drop org.firm_ops") do
          PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Drop org.firm_ops")
            .assign_organization!(organization: organization, enforcement_mode: "enforced", enabled_module_keys: [])
        end

        patch company_path,
          params: { dry_run: true, addon_module_keys: [], enforcement_mode: "enforced" },
          headers: step_up_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("can_apply" => false, "requires_confirmation" => true)
        expect(response.parsed_body["confirmation_payload"]).to eq(
          "organization_switch_ids" => [],
          "company_switch_ids" => [ 777 ],
          "employee_app_activation_ids" => [],
          "client_portal_profile_ids" => []
        )
      end
    end

    it "attributes all entitlement and cascade audit logs to the target organization when a cross-org super_admin executes downgrades" do
      travel_to guam_time do
        target_org = create(:organization, client_limit: 5)
        target_company = create(:company, organization: target_org, name: "Cross-Org Target Co")
        target_demo = create(:company, organization: target_org, name: "Cross-Org Target Demo",
          payroll_environment: "live", demo: true,
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p109-cross-org-demo" })
        expect(super_admin.organization_id).not_to eq(target_org.id)

        assigner = PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Cross-org baseline")
        TenantScope.as_system(reason: "Seed cross-org target fixtures") do
          assigner.assign_organization!(organization: target_org, enforcement_mode: "enforced",
            enabled_module_keys: %w[org.firm_ops], limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 1 })
          assigner.assign_company!(company: target_company, plan_key: "portals_hr", enforcement_mode: "enforced")

          @target_org_switch = OrganizationModuleSwitch.create!(
            organization: target_org,
            key: OrganizationModuleSwitch::FIRM_OPS_KEY,
            turned_on_at: 2.days.ago,
            turned_on_by: super_admin,
            checks: {}
          )
          @target_filing_switch = CompanyModuleSwitch.create!(
            company: target_demo,
            key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
            turned_on_at: 1.day.ago,
            turned_on_by: super_admin,
            checks: []
          )
          @target_hr_switch = CompanyModuleSwitch.create!(
            company: target_company,
            key: "hr.checklists",
            turned_on_at: 1.day.ago,
            turned_on_by: super_admin,
            checks: []
          )
          @target_activation = EmployeeAppActivation.create!(
            company: target_company,
            part: EmployeeAppSwitch::MASTER,
            activated_by: super_admin,
            activated_at: 1.day.ago,
            checks: []
          )
          @target_profile = ClientOperatingProfile.create!(
            ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(target_company, effective_on: today - 5).merge(
              version: 1,
              client_portal_enabled: true
            )
          )
        end

        # 1. Cross-org organization downgrade cascade
        patch "/api/v1/admin/organizations/#{target_org.id}/entitlements",
          params: {
            enforcement_mode: "enforced",
            enabled_module_keys: [],
            reason: "Cross-org super_admin org downgrade",
            confirm_downgrade: {
              organization_switch_ids: [ @target_org_switch.id ],
              company_switch_ids: [ @target_filing_switch.id ],
              employee_app_activation_ids: [],
              client_portal_profile_ids: []
            }
          },
          headers: step_up_headers(super_admin), as: :json
        expect(response).to have_http_status(:ok), response.body

        # 2. Cross-org company downgrade cascade
        patch "/api/v1/admin/companies/#{target_company.id}/entitlements",
          params: {
            plan_key: "base",
            enforcement_mode: "enforced",
            reason: "Cross-org super_admin company downgrade",
            confirm_downgrade: {
              organization_switch_ids: [],
              company_switch_ids: [ @target_hr_switch.id ],
              employee_app_activation_ids: [ @target_activation.id ],
              client_portal_profile_ids: [ @target_profile.id ]
            }
          },
          headers: step_up_headers(super_admin), as: :json
        expect(response).to have_http_status(:ok), response.body

        TenantScope.as_system(reason: "Verify cross-org audit attribution") do
          org_entitlement_audit = AuditLog.where(
            action: "organization_entitlements#updated",
            record_type: "OrganizationEntitlement"
          ).order(:id).last
          org_switch_audit = AuditLog.find_by!(
            action: "organization_module_switch#turned_off",
            record_type: "OrganizationModuleSwitch",
            record_id: @target_org_switch.id
          )
          filing_switch_audit = AuditLog.find_by!(
            action: "module_switch#turned_off",
            record_type: "CompanyModuleSwitch",
            record_id: @target_filing_switch.id
          )
          company_entitlement_audit = AuditLog.where(
            company_id: target_company.id,
            action: "company_entitlements#updated",
            record_type: "CompanyEntitlement"
          ).order(:id).last
          hr_switch_audit = AuditLog.find_by!(
            action: "module_switch#turned_off",
            record_type: "CompanyModuleSwitch",
            record_id: @target_hr_switch.id
          )
          profile_audit = AuditLog.where(
            company_id: target_company.id,
            action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION,
            record_type: ClientOperatingProfile.name
          ).order(:id).last
          employee_app_audit = AuditLog.where(
            company_id: target_company.id,
            action: EmployeeAppSwitch::AUDIT_ACTION
          ).order(:id).last

          [
            org_entitlement_audit,
            org_switch_audit,
            filing_switch_audit,
            company_entitlement_audit,
            hr_switch_audit,
            profile_audit,
            employee_app_audit
          ].each do |audit|
            expect(audit).to be_present
            expect(audit.organization_id).to eq(target_org.id)
            expect(audit.user_id).to eq(super_admin.id)
          end
        end
      end
    end
  end
end
