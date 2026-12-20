# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxCutover::ReadinessChecker do
  let(:secret_names) { [ "Preflight Firm Sensitive", "Preflight Practice Sensitive", "Preflight Admin Sensitive", "preflight-admin@firm.example.test" ] }
  let(:organization) { create(:organization, name: secret_names[0], tax_staff_shared_login_enabled: true) }
  let(:company) { create(:company, organization: organization, name: secret_names[1]) }
  let(:admin) do
    create(:user, organization: organization, company: company, role: :org_admin, name: secret_names[2], email: secret_names[3])
  end
  let(:website_env) do
    {
      "WEBSITE_PUBLISHER" => "netlify",
      "NETLIFY_API_URL" => "https://api.netlify.example.test/api/v1",
      "NETLIFY_API_TOKEN" => "nfp_preflight_token_value_never_printed",
      "NETLIFY_SITE_NAME_PREFIX" => "cp-",
      "TENANT_SITES_BASE_DOMAIN" => "sites-platform.example.test",
      "WEBSITE_PUBLIC_API_ORIGIN" => "https://api.platform.example.test"
    }
  end
  let(:env) { website_env }

  around do |example|
    saved = ENV.fetch(TaxPortal::EmailHold::ENV_KEY, nil)
    ENV.delete(TaxPortal::EmailHold::ENV_KEY)
    example.run
  ensure
    saved.nil? ? ENV.delete(TaxPortal::EmailHold::ENV_KEY) : ENV[TaxPortal::EmailHold::ENV_KEY] = saved
  end

  before do
    allow(TaxDocumentScanner).to receive(:readiness_failure).and_return(nil)
    allow(TaxDocumentStorage).to receive(:configuration_failure).and_return(nil)
    allow(OrganizationModuleSwitchService).to receive(:isolated_runtime_failure).and_return(nil)
  end

  def checker(mode: :pre_cutover, **overrides)
    described_class.new(organization_id: organization.id.to_s, practice_company_id: company.id.to_s, mode: mode, env: env, **overrides)
  end

  def check(result, key)
    result[:checks].find { |entry| entry[:key] == key }
  end

  def system(&)
    TenantScope.as_system(reason: "Spec tax cutover preflight", &)
  end

  def ready_for_cutover!(wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION, org_modules: %w[org.tax_practice],
                         org_enforcement: "enforced")
    system do
      OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
        enforcement_mode: org_enforcement, enabled_module_keys: org_modules, limits: {}, reason: "Spec preflight entitlement")
      ClientProfitabilitySetting.create!(organization: organization, practice_company: company)
      TaxStaffAccessGrant.create!(organization: organization, user: admin, tax_role: "admin", status: "active", granted_at: Time.current)
      organization.update!(portal_host_label: "preflightfirm")
      CompanyEntitlement.create!(company: company, organization: organization, effective_on: Date.current, version: 1,
        plan_key: "workforce_suite", payer_type: "client", enforcement_mode: "enforced", reason: "Spec preflight plan")
    end
    TenantScope.with_company(company.id) do
      TimekeepingPolicySetting.create!(company: company, kiosk_wording_approved_at: Time.current, kiosk_wording_approved_by_user_id: admin.id,
        kiosk_wording_approved_revision: wording_revision)
      TimekeepingPracticeChoice.create!(company: company, kind: "client", source_id: 7, name: "Internal", first_seen_revision: "r1",
        last_seen_revision: "r1", last_synced_at: Time.current)
      TimekeepingHistoryImport.create!(company: company, export_id: "preflight-1", manifest_checksum: "a" * 64, manifest: {},
        range_start: Date.new(2026, 1, 1), range_end: Date.new(2026, 6, 30), chunk_count: 1, next_chunk: 1, status: "completed",
        completed_at: Time.current, started_by_user: admin)
    end
    system { WorkHourStaffLink.create!(organization: organization, tax_user_id: 41, disposition: "no_payroll") }
  end

  def switch_on!(key)
    system { OrganizationModuleSwitch.create!(organization: organization, key: key, turned_on_at: Time.current, checks: {}) }
  end

  describe "arguments" do
    it "fails closed on missing or non-numeric IDs, an unknown mode, and a scope it can't check" do
      expect { described_class.new(organization_id: nil, practice_company_id: "1") }
        .to raise_error(described_class::InvalidArguments, "invalid_organization_id")
      expect { described_class.new(organization_id: "1", practice_company_id: "1x") }
        .to raise_error(described_class::InvalidArguments, "invalid_practice_company_id")
      expect { described_class.new(organization_id: "1", practice_company_id: "1", mode: :anything) }
        .to raise_error(described_class::InvalidArguments, "invalid_mode")
      expect { described_class.from_env(env: { "ORGANIZATION_ID" => "1", "PRACTICE_COMPANY_ID" => "1", "MODE" => "later" }) }
        .to raise_error(described_class::InvalidArguments, "invalid_mode")

      other_company = create(:company)
      expect { described_class.new(organization_id: organization.id, practice_company_id: other_company.id, env: env).call }
        .to raise_error(described_class::InvalidArguments, "practice_company_not_in_organization")
      expect { described_class.new(organization_id: Organization.maximum(:id).to_i + 1, practice_company_id: company.id).call }
        .to raise_error(described_class::InvalidArguments, "organization_not_found")

      system { organization.update!(status: "inactive") }
      expect { checker.call }.to raise_error(described_class::InvalidArguments, "organization_not_active")
    end

    it "refuses a blank MODE, a non-boolean allow_demo and IDs beyond the bigint range" do
      base = { "ORGANIZATION_ID" => "1", "PRACTICE_COMPANY_ID" => "1" }
      expect(described_class.from_env(env: base)).to be_a(described_class)
      expect { described_class.from_env(env: base.merge("MODE" => "")) }.to raise_error(described_class::InvalidArguments, "invalid_mode")
      expect { described_class.from_env(env: base.merge("MODE" => "  ")) }.to raise_error(ArgumentError, "invalid_mode")
      expect { described_class.from_env(env: base.merge("ALLOW_DEMO" => "yes")) }
        .to raise_error(described_class::InvalidArguments, "invalid_allow_demo")
      expect { described_class.from_env(env: base.merge("ALLOW_DEMO" => "")) }
        .to raise_error(described_class::InvalidArguments, "invalid_allow_demo")
      expect { described_class.from_env(env: base.merge("ALLOW_DEMO" => "   ")) }
        .to raise_error(described_class::InvalidArguments, "invalid_allow_demo")
      expect(described_class.from_env(env: base.merge("ALLOW_DEMO" => "0"))).to be_a(described_class)

      [ "yes", 1, nil, "true" ].each do |value|
        expect { described_class.new(organization_id: 1, practice_company_id: 1, allow_demo: value) }
          .to raise_error(described_class::InvalidArguments, "invalid_allow_demo")
      end
      expect { described_class.new(organization_id: 1, practice_company_id: 1, mode: "") }
        .to raise_error(described_class::InvalidArguments, "invalid_mode")

      expect { described_class.new(organization_id: "9223372036854775808", practice_company_id: 1) }
        .to raise_error(described_class::InvalidArguments, "invalid_organization_id")
      expect { described_class.new(organization_id: 1, practice_company_id: "9999999999999999999") }
        .to raise_error(described_class::InvalidArguments, "invalid_practice_company_id")
      expect { described_class.new(organization_id: "9223372036854775807", practice_company_id: company.id).call }
        .to raise_error(described_class::InvalidArguments, "organization_not_found")
    end

    it "refuses a demo organization unless ALLOW_DEMO=1" do
      demo = create(:organization, demo: true)
      demo_company = create(:company, organization: demo)
      expect { described_class.new(organization_id: demo.id, practice_company_id: demo_company.id).call }
        .to raise_error(described_class::InvalidArguments, "demo_organization_refused")

      result = described_class.from_env(env: { "ORGANIZATION_ID" => demo.id.to_s, "PRACTICE_COMPANY_ID" => demo_company.id.to_s,
                                               "ALLOW_DEMO" => "1" }).call
      expect(result).to include(mode: "pre_cutover", organization_id: demo.id, practice_company_id: demo_company.id)
      expect(check(result, "organization_active")).to include(status: "pass", demo: true)
    end
  end

  describe "pre_cutover" do
    it "passes for a staged firm and reports only IDs, counts, booleans, revisions and codes" do
      ready_for_cutover!
      expect(OrganizationAdminMfaEnrollment).not_to receive(:status)
      expect(ClerkInvitationService).not_to receive(:new)

      result = checker.call

      expect(result[:blockers]).to eq([])
      expect(result[:ok]).to be(true)
      expect(check(result, "tax_admin_grants")).to include(status: "pass", active_grants: 1, active_admin_grants: 1, eligible_admin_grants: 1)
      expect(check(result, "tax_portal_email_hold")).to include(status: "pass", held: true, reason: "env_unset")
      expect(check(result, "native_master_off")).to include(status: "pass", native_master_enabled: false)
      expect(check(result, "tax_staff_shared_login")).to include(flag_enabled: true, switch_on: false)
      expect(check(result, "tax_practice_entitled")).to include(status: "pass", entitled: true)
      expect(check(result, "website_entitled")).to include(status: "pass", entitled: true)
      expect(check(result, "staging_switches_listed")).to include(status: "pass", missing_keys: [])
      expect(check(result, "dark_switches_off")).to include(status: "pass", on_keys: [])
      expect(check(result, "phone_clock")).to include(status: "pass", on: false, ready: true, blocking_checks: [])
      expect(check(result, "kiosk_wording_approval")).to include(
        status: "pass", approved: true, revision_current: true,
        approved_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION
      )
      expect(check(result, "work_hour_staff_links")).to include(active: 1, employee: 0, no_payroll: 1)
      expect(check(result, "practice_choices")).to include(active_by_source: { "cornerstone_tax" => { "client" => 1 } })
      expect(check(result, "staff_time_history")).to include(
        completed_imports: 1, in_progress_imports: 0, latest_import_status: "completed", open_review_items: 0
      )
      expect(check(result, "website_publisher")).to include(
        provider: "netlify", configured: true, netlify_site_name_prefix_valid: true, netlify_api_token_present: true
      )
      readiness = check(result, "tax_switch_readiness")
      expect(readiness).to include(org_admin_mfa: "not_checked_offline", unexpected_blocking_checks: [])
      workspace = readiness[:switches].find { |row| row[:key] == OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY }
      expect(workspace).to include(visible: true, on: false, entitled: true, permitted: true,
        blocking_checks: [ "tax_practice_counsel_clearance" ])
      expect(workspace.keys).to contain_exactly(:key, :visible, :on, :entitled, :permitted, :ready, :blocking_checks)

      json = JSON.generate(result)
      (secret_names + [ website_env["NETLIFY_API_TOKEN"], "api.netlify.example.test", "sites-platform.example.test" ]).each do |value|
        expect(json).not_to include(value)
      end
    end

    it "reads without writing: one READ ONLY transaction, no INSERT, UPDATE or DELETE, and a write attempt fails" do
      ready_for_cutover!
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
      before = system { [ Organization.find(organization.id).updated_at, OrganizationModuleSwitch.count, TaxStaffAccessGrant.count ] }

      refusal = nil
      allow(TaxPortal::EmailHold).to receive(:status_for).and_wrap_original do |original, org|
        Organization.where(id: org.id).update_all(updated_at: 1.day.ago)
        original.call(org)
      rescue ActiveRecord::StatementInvalid => error
        refusal = error.cause
        raise
      end
      result = checker.call
      ActiveSupport::Notifications.unsubscribe(subscriber)

      expect(statements).to include("SET TRANSACTION READ ONLY")
      writes = statements.grep(/\A\s*(INSERT|DELETE)\b/i) + statements.grep(/\A\s*UPDATE\b/i).reject { |sql| sql.include?(%("organizations")) }
      expect(writes).to eq([])
      expect(refusal).to be_a(PG::ReadOnlySqlTransaction)
      expect(check(result, "tax_portal_email_hold")).to include(status: "fail", error_class: "ActiveRecord::StatementInvalid")
      expect(result[:blockers]).to include("tax_portal_email_hold")
      expect(system { [ Organization.find(organization.id).updated_at, OrganizationModuleSwitch.count, TaxStaffAccessGrant.count ] })
        .to eq(before)
      # The read-only mode ends with the checker's own transaction.
      expect { system { organization.update!(client_limit: 5) } }.not_to raise_error
    end

    it "blocks on a released email hold, the native master on early, stale wording and an invalid site prefix" do
      ready_for_cutover!(wording_revision: "revision-5")
      ENV[TaxPortal::EmailHold::ENV_KEY] = organization.id.to_s
      switch_on!(OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
      switch_on!(OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY)
      env.merge!("NETLIFY_SITE_NAME_PREFIX" => "Bad_Prefix", "NETLIFY_API_TOKEN" => "")

      result = checker.call

      expect(result[:ok]).to be(false)
      expect(result[:blockers]).to include("tax_portal_email_hold", "native_master_off", "dark_switches_off", "phone_clock",
        "kiosk_wording_approval", "website_publisher", "netlify_site_name_prefix", "netlify_api_token")
      expect(check(result, "tax_portal_email_hold")).to include(held: false, reason: "released")
      expect(check(result, "dark_switches_off")).to include(
        on_keys: [ OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY ]
      )
      expect(check(result, "phone_clock")).to include(blocking_checks: [ "kiosk_wording_not_approved" ])
      expect(check(result, "kiosk_wording_approval")).to include(approved: true, approved_revision: "revision-5", revision_current: false)
      expect(check(result, "netlify_site_name_prefix")).to eq(key: "netlify_site_name_prefix", status: "fail", valid: false)
      expect(JSON.generate(result)).not_to include("Bad_Prefix")
    end

    it "blocks an advisory organization without the Tax or Website entitlement, whose Tax switches aren't listed" do
      ready_for_cutover!(org_modules: [], org_enforcement: "advisory")

      result = checker.call

      expect(check(result, "tax_practice_entitled")).to include(status: "fail", entitled: false, permitted: true)
      expect(check(result, "website_entitled")).to include(status: "fail", entitled: false, permitted: true)
      expect(check(result, "staging_switches_listed")).to include(
        status: "fail",
        missing_keys: [ OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
                        OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY ]
      )
      expect(result[:ok]).to be(false)
    end

    [ OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
      OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY ].each do |key|
      it "blocks dark staging while #{key} is on" do
        ready_for_cutover!
        switch_on!(key)

        result = checker.call

        expect(result[:blockers]).to eq([ "dark_switches_off" ])
        expect(check(result, "dark_switches_off")).to include(on_keys: [ key ])
      end
    end

    it "blocks Phone clock conflicts even while it is on, and without the timekeeping entitlement or a live company" do
      ready_for_cutover!(wording_revision: "revision-5")
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(an_instance_of(Company), ModuleSwitch::PHONE_CLOCK_KEY).and_return(true)
      system { CompanyEntitlement.where(company_id: company.id).delete_all }
      allow_any_instance_of(Company).to receive(:operating?).and_return(false)

      result = checker.call

      expect(check(result, "phone_clock")).to include(
        status: "fail", on: true, ready: false,
        blocking_checks: %w[timekeeping_not_entitled company_not_live kiosk_wording_not_approved]
      )
    end

    it "never reports stored revision or source strings it doesn't recognize" do
      sensitive = [ "SSN 123-45-6789 for Preflight Client", "feed of Preflight Client Sensitive" ]
      ready_for_cutover!(wording_revision: sensitive[0])
      TenantScope.with_company(company.id) do
        TimekeepingPracticeChoice.create!(company: company, source_instance: sensitive[1], kind: "category", source_id: 8,
          name: "Category", first_seen_revision: "r1", last_seen_revision: "r1", last_synced_at: Time.current)
        TimekeepingPracticeChoice.create!(company: company, source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE, kind: "client",
          source_id: 9, name: "Native", first_seen_revision: "r1", last_seen_revision: "r1", last_synced_at: Time.current)
      end

      result = checker.call

      expect(check(result, "kiosk_wording_approval")).to include(approved_revision: "[unrecognized]", revision_current: false)
      expect(check(result, "practice_choices")).to include(
        active_by_source: { "cornerstone_tax" => { "client" => 1 }, "other" => { "category" => 1 }, "tax_practice" => { "client" => 1 } }
      )
      json = JSON.generate(result)
      sensitive.each { |value| expect(json).not_to include(value) }
      expect(json).not_to include("123-45-6789")

      TenantScope.with_company(company.id) do
        setting = TimekeepingPolicySetting.find_by!(company_id: company.id)
        setting.update_columns(kiosk_wording_approved_revision: "revision-1234567", version: setting.version + 1)
      end
      expect(check(checker.call, "kiosk_wording_approval")).to include(approved_revision: "revision-1234567", revision_current: false)
    end

    it "blocks on an invalid hold list, no Tax admin, missing staff links and unfinished history" do
      system do
        OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
          enforcement_mode: "enforced", enabled_module_keys: %w[org.tax_practice], limits: {}, reason: "Spec preflight entitlement")
      end
      ENV[TaxPortal::EmailHold::ENV_KEY] = "all"

      result = checker.call

      expect(result[:blockers]).to include("tax_admin_grants", "practice_company_matches_profitability", "tax_portal_email_hold",
        "work_hour_staff_links", "practice_choices", "staff_time_history", "kiosk_wording_approval")
      expect(check(result, "tax_portal_email_hold")).to include(held: true, reason: "invalid_configuration")
      expect(check(result, "kiosk_wording_approval")).to include(approved: false, approved_revision: nil)
    end

    it "excludes inactive or ineligible users from eligible Tax admin grants while keeping total active counts" do
      ready_for_cutover!
      system { admin.update!(active: false) }

      deactivated = checker.call
      expect(deactivated[:blockers]).to include("tax_admin_grants")
      expect(check(deactivated, "tax_admin_grants")).to include(
        status: "fail", active_grants: 1, active_admin_grants: 1, eligible_admin_grants: 0
      )

      ineligible = create(:user, organization: organization, company: company, role: :employee)
      system do
        TaxStaffAccessGrant.create!(organization: organization, user: ineligible, tax_role: "admin", status: "active",
          granted_at: Time.current)
      end

      still_ineligible = checker.call
      expect(still_ineligible[:blockers]).to include("tax_admin_grants")
      expect(check(still_ineligible, "tax_admin_grants")).to include(
        status: "fail", active_grants: 2, active_admin_grants: 2, eligible_admin_grants: 0
      )

      eligible = create(:user, organization: organization, company: company, role: :admin)
      system do
        TaxStaffAccessGrant.create!(organization: organization, user: eligible, tax_role: "admin", status: "active",
          granted_at: Time.current)
      end

      recovered = checker.call
      expect(recovered[:blockers]).not_to include("tax_admin_grants")
      expect(check(recovered, "tax_admin_grants")).to include(
        status: "pass", active_grants: 3, active_admin_grants: 3, eligible_admin_grants: 1
      )
    end

    it "requires the latest Staff Time History import to be completed and clears once a newer import completes" do
      ready_for_cutover!
      TenantScope.with_company(company.id) do
        TimekeepingHistoryImport.create!(company: company, export_id: "preflight-2-stopped", manifest_checksum: "b" * 64, manifest: {},
          range_start: Date.new(2026, 7, 1), range_end: Date.new(2026, 9, 30), chunk_count: 2, next_chunk: 1, status: "stopped",
          stopped_at: Time.current, started_by_user: admin, stopped_by_user: admin)
      end

      stopped = checker.call
      expect(stopped[:blockers]).to include("staff_time_history")
      expect(check(stopped, "staff_time_history")).to include(
        status: "fail", completed_imports: 1, stopped_imports: 1, latest_import_status: "stopped", open_review_items: 0
      )

      TenantScope.with_company(company.id) do
        TimekeepingHistoryImport.create!(company: company, export_id: "preflight-3-completed", manifest_checksum: "c" * 64, manifest: {},
          range_start: Date.new(2026, 7, 1), range_end: Date.new(2026, 9, 30), chunk_count: 2, next_chunk: 2, status: "completed",
          completed_at: Time.current, started_by_user: admin)
      end

      recovered = checker.call
      expect(recovered[:blockers]).not_to include("staff_time_history")
      expect(check(recovered, "staff_time_history")).to include(
        status: "pass", completed_imports: 2, stopped_imports: 1, latest_import_status: "completed", open_review_items: 0
      )
    end
  end

  describe "post_cutover_retirement" do
    let(:env) do
      {
        "TAX_STAFF_AUTH_SHARED_SECRET" => "legacy-shared-secret-value", "CORNERSTONE_TAX_API_URL" => "https://legacy-tax.example.test",
        "PAYROLL_WORK_HOURS_SECRET" => " "
      }
    end

    it "reports the native master, other legacy-feed organizations, shared login and legacy env as booleans only" do
      system do
        ClientProfitabilitySetting.create!(organization: organization, practice_company: company)
        TaxStaffAccessGrant.create!(organization: organization, user: admin, tax_role: "admin", status: "active", granted_at: Time.current)
      end
      straggler = create(:organization)
      system { ClientProfitabilitySetting.create!(organization: straggler, practice_company: create(:company, organization: straggler)) }
      native_clock_master_on!(organization)
      switch_on!(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)

      result = checker(mode: :post_cutover_retirement).call

      expect(result[:mode]).to eq("post_cutover_retirement")
      expect(check(result, "native_master_on")).to include(status: "pass")
      expect(check(result, "legacy_feed_organizations")).to include(status: "fail", count: 1, organization_ids: [ straggler.id ])
      expect(check(result, "tax_staff_shared_login_retired")).to include(status: "fail", switch_on: true, flag_enabled: true)
      expect(check(result, "tax_staff_grants_kept")).to include(status: "pass", active_grants: 1)
      expect(check(result, "legacy_env_retired")[:present]).to eq(
        "TAX_STAFF_AUTH_SHARED_SECRET" => true, "TAX_STAFF_ENTRANCE_URL" => false, "TAX_STAFF_ALLOWED_ORIGINS" => false,
        "CORNERSTONE_TAX_API_URL" => true, "PAYROLL_WORK_HOURS_SECRET" => false, "LEGACY_TAX_DATABASE_URL" => false
      )
      expect(check(result, "shared_login_dependent_organizations")).to include(status: "fail", count: 1, organization_ids: [ organization.id ])
      expect(result[:blockers]).to eq(
        %w[legacy_feed_organizations tax_staff_shared_login_retired shared_login_dependent_organizations legacy_env_retired]
      )
      json = JSON.generate(result)
      expect(json).not_to include("legacy-shared-secret-value")
      expect(json).not_to include("legacy-tax.example.test")
    end

    it "passes once every organization is native, shared login is retired with grants kept, and legacy env is gone" do
      system { TaxStaffAccessGrant.create!(organization: organization, user: admin, tax_role: "employee", status: "active", granted_at: Time.current) }
      system { ClientProfitabilitySetting.create!(organization: organization, practice_company: company) }
      native_clock_master_on!(organization)
      system { organization.update!(tax_staff_shared_login_enabled: false) }
      env.clear

      result = checker(mode: :post_cutover_retirement).call

      expect(result).to include(ok: true, blockers: [])
      expect(check(result, "tax_staff_shared_login_retired")).to include(switch_on: false, flag_enabled: false)
    end

    it "blocks while any other organization still uses shared login, by flag or by open switch, without a profitability setting" do
      system { TaxStaffAccessGrant.create!(organization: organization, user: admin, tax_role: "employee", status: "active", granted_at: Time.current) }
      native_clock_master_on!(organization)
      system { organization.update!(tax_staff_shared_login_enabled: false) }
      flagged = create(:organization, tax_staff_shared_login_enabled: true)
      switched = create(:organization)
      system do
        OrganizationModuleSwitch.create!(organization: switched, key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          turned_on_at: Time.current, checks: {})
      end
      env.clear

      result = checker(mode: :post_cutover_retirement).call

      expect(result[:blockers]).to eq(%w[shared_login_dependent_organizations])
      expect(check(result, "shared_login_dependent_organizations")).to include(
        count: 2, organization_ids: [ flagged.id, switched.id ].sort
      )
      expect(check(result, "legacy_feed_organizations")).to include(status: "pass")
    end

    it "blocks when the native master is off or no Tax staff grant remains" do
      system { organization.update!(tax_staff_shared_login_enabled: false) }
      env.clear

      result = checker(mode: :post_cutover_retirement).call

      expect(result[:blockers]).to eq(%w[native_master_on tax_staff_grants_kept])
    end
  end
end
