# frozen_string_literal: true

require "rails_helper"

# p3.05 (#986): proves dual-scope isolated Website RLS, append-only
# website_audit_logs, site_host_label immutability, anti-squatting domain
# uniqueness, tenant_domain_resolve, and OrganizationCompanyTransfer refusal
# under the real non-owner payroll_app role.
RSpec.describe "Universal Website module RLS and database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, name: "Org Alpha", slug: "org-alpha-#{SecureRandom.hex(3)}") }
  let!(:org_b) { create(:organization, name: "Org Beta", slug: "org-beta-#{SecureRandom.hex(3)}") }
  let!(:primary_a) { create(:company, organization: org_a, name: "Alpha Primary") }
  let!(:company_a1) { create(:company, organization: org_a, name: "Alpha Client One") }
  let!(:company_a2) { create(:company, organization: org_a, name: "Alpha Client Two") }
  let!(:company_b1) { create(:company, organization: org_b, name: "Beta Client One") }
  let!(:practice_a) do
    create(
      :company,
      organization: org_a,
      name: "Alpha Practice Copy",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "training_replay",
      migration_rehearsal_status: "ready",
      migration_source_company: company_a1
    )
  end
  let!(:super_admin) { create(:user, organization: org_a, company: primary_a, role: :super_admin) }

  before do
    org_a.update!(primary_company: primary_a)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def as_owner(&)
    connection.execute("RESET ROLE")
    yield
  ensure
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  def refused(pattern = /row-level security|permission denied|insufficient_privilege|check_violation|RLS context missing/)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def seed_sites!
    org_a_site = TenantScope.with_website_org(org_a.id) do
      site = TenantSite.create!(
        organization: org_a,
        site_host_label: "alpha-firm",
        template_key: "accounting_tax_firm",
        status: "draft"
      )
      site.pages.create!(page_key: "home", title: "Alpha Home", slug: "/", sections: [])
      site.releases.create!(version_number: 1, status: "live", snapshot: { "v" => 1 })
      site.domains.create!(hostname: "alpha-firm.example.test", dns_status: "pending", ssl_status: "pending")
      site.form_submissions.create!(form_kind: "contact", submitter_name: "Org Lead", submitter_email: "org-lead@example.test")
      WebsiteAuditLog.append!(
        organization_id: org_a.id, actor_type: "staff", event_category: "mutation",
        action: "seed#org_a", outcome: "success"
      )
      site
    end

    org_b_site = TenantScope.with_website_org(org_b.id) do
      site = TenantSite.create!(
        organization: org_b,
        site_host_label: "beta-firm",
        template_key: "accounting_tax_firm",
        status: "draft"
      )
      site.form_submissions.create!(form_kind: "contact", submitter_name: "Org B Lead", submitter_email: "org-b@example.test")
      site
    end

    company_a1_site = TenantScope.with_website_company(org_a.id, company_a1.id) do
      site = TenantSite.create!(
        organization: org_a,
        company: company_a1,
        site_host_label: "alpha-client-one",
        template_key: "employer_business",
        status: "draft"
      )
      site.pages.create!(page_key: "home", title: "Client One Home", slug: "/", sections: [])
      site.domains.create!(hostname: "client-one.example.test", dns_status: "pending", ssl_status: "pending")
      site.form_submissions.create!(form_kind: "interest", submitter_name: "Client One Lead", submitter_email: "c1@example.test")
      WebsiteAuditLog.append!(
        organization_id: org_a.id, company_id: company_a1.id, actor_type: "client",
        event_category: "mutation", action: "seed#company_a1", outcome: "success"
      )
      site
    end

    company_a2_site = TenantScope.with_website_company(org_a.id, company_a2.id) do
      site = TenantSite.create!(
        organization: org_a,
        company: company_a2,
        site_host_label: "alpha-client-two",
        template_key: "employer_business",
        status: "draft"
      )
      site.form_submissions.create!(form_kind: "interest", submitter_name: "Client Two Lead", submitter_email: "c2@example.test")
      site
    end

    { org_a: org_a_site, org_b: org_b_site, company_a1: company_a1_site, company_a2: company_a2_site }
  end

  it "isolates custom pages and enforces slot and slug constraints under the runtime role" do
    sites = seed_sites!
    enforce_as_runtime_role!
    page = TenantScope.with_website_company(org_a.id, company_a1.id) do
      custom = sites[:company_a1].pages.create!(page_key: "courses", title: "Courses", slug: "courses")
      %w[admin payroll tax].each do |reserved|
        refused(/tenant_site_pages_page_key_check/) { custom.update_columns(slug: reserved) }
        refused(/tenant_site_pages_page_key_check/) { custom.update_columns(page_key: reserved) }
      end
      refused(/tenant_site_pages_page_key_check/) { custom.update_columns(page_slot: 13) }
      refused(/idx_tenant_site_pages_slot/) { custom.update_columns(page_slot: 1) }
      custom
    end
    TenantScope.with_website_company(org_a.id, company_a2.id) do
      expect(TenantSitePage.where(id: page.id).delete_all).to eq(0)
    end
    TenantScope.with_website_org(org_a.id) { expect(TenantSitePage.exists?(page.id)).to be(false) }
  end

  it "registers 7 isolated Website tables outside Payroll sets and passes integrity and runtime checks under payroll_app" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsTables::PROTECTED_TABLES & RlsTables::RLS_WEBSITE_PROTECTED_TABLES).to be_empty
    expect(RlsEnforcement.ordered_tables & RlsTables::RLS_WEBSITE_PROTECTED_TABLES).to be_empty
    expect(DatabaseIntegrity.verify!(connection)).to be(true)

    enforce_as_runtime_role!
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)

    website_rows = RlsDatabase.isolated_table_status(connection).select do |row|
      RlsTables::RLS_WEBSITE_PROTECTED_TABLES.include?(row["table"])
    end
    expect(website_rows.size).to eq(7)
    expect(website_rows).to all(include("installed" => true, "enabled" => true, "forced" => true, "policy" => true))
  end

  it "isolates Website tables from Payroll as_system, Payroll with_company, Tax with_tax_staff, Tax as_tax_system, and kill switch" do
    enforce_as_runtime_role!
    seed_sites!

    TenantScope.as_system(reason: "Verify Payroll as_system sees zero Website rows") do
      WebsiteModuleGuards::TABLES.each do |table|
        expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0), "expected 0 rows in #{table}"
      end
      refused { TenantSite.create!(organization: org_a, site_host_label: "blocked-sys", template_key: "accounting_tax_firm") }
    end

    TenantScope.with_company(company_a1.id) do
      WebsiteModuleGuards::TABLES.each do |table|
        expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0), "expected 0 rows in #{table}"
      end
      refused { TenantSite.create!(organization: org_a, company: company_a1, site_host_label: "blocked-co", template_key: "employer_business") }
    end

    TenantScope.with_tax_staff(org_a.id) do
      WebsiteModuleGuards::TABLES.each do |table|
        expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0), "expected 0 rows in #{table}"
      end
      refused { TenantSite.create!(organization: org_a, site_host_label: "blocked-tax", template_key: "accounting_tax_firm") }
    end

    TenantScope.as_tax_system(reason: "Verify Tax system sees zero Website rows", actor: "spec", organization_id: org_a.id) do
      WebsiteModuleGuards::TABLES.each do |table|
        expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0), "expected 0 rows in #{table}"
      end
    end

    # Even with the Payroll kill switch ON, Website rows remain completely hidden from Payroll scopes.
    allow(RlsConfiguration).to receive(:runtime_url).and_return("postgres://localhost/test")
    stub_const("RlsDatabase::SWITCH_CACHE", Concurrent::AtomicReference.new)
    as_owner do
      TenantScope.as_system(reason: "Enable kill switch") do
        connection.execute("UPDATE rls_admin.rls_kill_switch SET bypass_enabled = true WHERE singleton")
      end
    end
    RlsDatabase::SWITCH_CACHE.set(nil)

    TenantScope.with_company(company_a1.id) do
      expect(connection.select_value("SELECT current_setting('app.rls_mode', true)")).to eq("system")
      expect(connection.select_value("SELECT coalesce(current_setting('app.current_company_id', true), '')")).to eq("")
      expect(connection.select_value("SELECT count(*) FROM tenant_sites")).to eq(0)
    end
  end

  it "enforces strict dual-scope org vs company isolation under payroll_app and never sets app.current_company_id in org scope" do
    enforce_as_runtime_role!
    sites = seed_sites!

    TenantScope.with_website_org(org_a.id) do
      expect(connection.select_value("SELECT coalesce(current_setting('app.current_company_id', true), '')")).to eq("")
      expect(TenantSite.pluck(:id)).to eq([ sites[:org_a].id ])
      expect(TenantSitePage.pluck(:tenant_site_id)).to eq([ sites[:org_a].id ])
      expect(TenantDomain.pluck(:tenant_site_id)).to eq([ sites[:org_a].id ])
      expect(WebsiteFormSubmission.pluck(:tenant_site_id)).to eq([ sites[:org_a].id ])
      expect(WebsiteAuditLog.pluck(:action)).to eq([ "seed#org_a" ])

      # Payroll tables fail closed inside with_website_org.
      expect { Department.count }.to raise_error(TenantScope::MissingContextError, /departments/)

      # Cannot insert a company-scoped site or another org's site.
      refused { TenantSite.create!(organization: org_a, company: company_a1, site_host_label: "wrong-scope", template_key: "employer_business") }
      refused { TenantSite.create!(organization: org_b, site_host_label: "wrong-org", template_key: "accounting_tax_firm") }
    end

    TenantScope.with_website_company(org_a.id, company_a1.id) do
      expect(connection.select_value("SELECT coalesce(current_setting('app.current_company_id', true), '')")).to eq("")
      expect(connection.select_value("SELECT app_try_website_company_id()")).to eq(company_a1.id)
      expect(TenantSite.pluck(:id)).to eq([ sites[:company_a1].id ])
      expect(TenantSitePage.pluck(:tenant_site_id)).to eq([ sites[:company_a1].id ])
      expect(TenantDomain.pluck(:tenant_site_id)).to eq([ sites[:company_a1].id ])
      expect(WebsiteFormSubmission.pluck(:tenant_site_id)).to eq([ sites[:company_a1].id ])
      expect(WebsiteAuditLog.pluck(:action)).to eq([ "seed#company_a1" ])

      # Payroll tables fail closed at the database level inside with_website_company
      # (even when RlsContextGuard is disabled, PostgreSQL refuses because app.current_company_id is unset).
      allow(RlsContextGuard).to receive(:enabled?).and_return(false)
      refused(/RLS context missing/i) do
        connection.select_value("SELECT count(*) FROM departments")
      end
      allow(RlsContextGuard).to receive(:enabled?).and_call_original

      # Cannot insert for another company or org scope.
      refused { TenantSite.create!(organization: org_a, company: company_a2, site_host_label: "other-co", template_key: "employer_business") }
      refused { TenantSite.create!(organization: org_a, company: nil, site_host_label: "org-from-co", template_key: "accounting_tax_firm") }
    end

    TenantScope.with_website_company(org_a.id, company_a2.id) do
      expect(TenantSite.pluck(:id)).to eq([ sites[:company_a2].id ])
      expect(WebsiteFormSubmission.pluck(:submitter_name)).to eq([ "Client Two Lead" ])
    end
  end

  it "allows INSERT-only anonymous public form writes via with_website_public_write with zero SELECT and enforces composite FK" do
    enforce_as_runtime_role!
    sites = seed_sites!

    org_uuid = SecureRandom.uuid
    TenantScope.with_website_public_write(sites[:org_a].id) do
      expect(WebsiteFormSubmission.count).to eq(0)
      WebsiteFormSubmission.insert_all!(
        [ {
          tenant_site_id: sites[:org_a].id,
          organization_id: org_a.id,
          company_id: nil,
          reference_uuid: org_uuid,
          form_kind: "contact",
          status: "new",
          submitter_name: "Public Org Visitor",
          submitter_email: "visitor@example.test",
          payload: { "message" => "Hello" },
          submitted_at: Time.current,
          created_at: Time.current,
          updated_at: Time.current
        } ],
        returning: false
      )
      expect(WebsiteFormSubmission.count).to eq(0)

      # Composite FK rejects mismatched company_id on org site.
      refused(/fk_website_form_submissions_site_scope/) do
        WebsiteFormSubmission.insert_all!(
          [ {
            tenant_site_id: sites[:org_a].id,
            organization_id: org_a.id,
            company_id: company_a1.id,
            reference_uuid: SecureRandom.uuid,
            form_kind: "contact",
            status: "new",
            payload: {},
            submitted_at: Time.current,
            created_at: Time.current,
            updated_at: Time.current
          } ],
          returning: false
        )
      end

      # Policy rejects inserting into another site.
      refused(/row-level security/) do
        WebsiteFormSubmission.insert_all!(
          [ {
            tenant_site_id: sites[:company_a1].id,
            organization_id: org_a.id,
            company_id: company_a1.id,
            reference_uuid: SecureRandom.uuid,
            form_kind: "contact",
            status: "new",
            payload: {},
            submitted_at: Time.current,
            created_at: Time.current,
            updated_at: Time.current
          } ],
          returning: false
        )
      end
    end

    company_uuid = SecureRandom.uuid
    TenantScope.with_website_public_write(sites[:company_a1].id) do
      WebsiteFormSubmission.insert_all!(
        [ {
          tenant_site_id: sites[:company_a1].id,
          organization_id: org_a.id,
          company_id: company_a1.id,
          reference_uuid: company_uuid,
          form_kind: "interest",
          status: "new",
          submitter_name: "Public Company Visitor",
          payload: { "message" => "Interested" },
          submitted_at: Time.current,
          created_at: Time.current,
          updated_at: Time.current
        } ],
        returning: false
      )
      expect(WebsiteFormSubmission.count).to eq(0)
    end

    TenantScope.with_website_org(org_a.id) do
      expect(WebsiteFormSubmission.where(reference_uuid: org_uuid).exists?).to be(true)
      expect(WebsiteFormSubmission.where(reference_uuid: company_uuid).exists?).to be(false)
    end
    TenantScope.with_website_company(org_a.id, company_a1.id) do
      expect(WebsiteFormSubmission.where(reference_uuid: company_uuid).exists?).to be(true)
      expect(WebsiteFormSubmission.where(reference_uuid: org_uuid).exists?).to be(false)
    end
  end

  it "enforces website_audit_logs append-only immutability and mandatory audit logging on as_website_system" do
    enforce_as_runtime_role!
    sites = seed_sites!

    # Direct writes to website_audit_logs by payroll_app are refused.
    TenantScope.with_website_org(org_a.id) do
      refused(/permission denied/) do
        connection.execute(<<~SQL)
          INSERT INTO website_audit_logs (organization_id, actor_type, event_category, action, outcome)
          VALUES (#{org_a.id}, 'staff', 'mutation', 'forged', 'success')
        SQL
      end
      refused(/permission denied/) { connection.execute("UPDATE website_audit_logs SET action = 'tampered'") }
      refused(/permission denied/) { connection.execute("DELETE FROM website_audit_logs") }
      refused(/permission denied/) { connection.execute("TRUNCATE website_audit_logs") }
    end

    # Even as table owner without the escape hatch, triggers block UPDATE/DELETE/TRUNCATE.
    as_owner do
      TenantScope.as_website_system(reason: "Test immutability triggers", actor: "spec", organization_id: org_a.id) do
        refused(/append-only/) { connection.execute("UPDATE website_audit_logs SET action = 'tampered'") }
        refused(/append-only/) { connection.execute("DELETE FROM website_audit_logs") }
        refused(/append-only/) { connection.execute("TRUNCATE website_audit_logs") }
      end
    end

    # as_website_system writes a mandatory audit row and unlocks all Website sites.
    TenantScope.as_website_system(
      reason: "Publish static website bundle",
      actor: "WebsitePublishJob",
      organization_id: org_a.id,
      company_id: company_a1.id,
      action: "website#publish"
    ) do
      expect(TenantSite.count).to eq(4)
      audit = WebsiteAuditLog.newest_first.first
      expect(audit).to have_attributes(
        organization_id: org_a.id,
        company_id: company_a1.id,
        actor_type: "system",
        actor_label: "WebsitePublishJob",
        event_category: "system_scope",
        action: "website#publish",
        outcome: "success",
        reason: "Publish static website bundle"
      )
      # Payroll and Tax tables remain hidden inside as_website_system.
      expect { Department.count }.to raise_error(TenantScope::MissingContextError, /departments/)
      expect(connection.select_value("SELECT count(*) FROM tax_clients")).to eq(0)
    end

    expect(sites[:org_a]).to be_persisted
  end

  it "enforces site_host_label format, global uniqueness, and DB-level immutability once published" do
    enforce_as_runtime_role!
    sites = seed_sites!

    # Global uniqueness across org and company scopes.
    TenantScope.with_website_company(org_b.id, company_b1.id) do
      dup = TenantSite.new(organization: org_b, company: company_b1, site_host_label: "alpha-firm", template_key: "employer_business")
      expect { dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    # Before first publish, site_host_label can change.
    TenantScope.with_website_org(org_a.id) do
      sites[:org_a].update!(site_host_label: "alpha-tax-firm")
      expect(sites[:org_a].reload.site_host_label).to eq("alpha-tax-firm")

      # Once published (first_published_at set), both model and DB trigger block changing site_host_label.
      sites[:org_a].update!(status: "published", first_published_at: Time.current)
      sites[:org_a].site_host_label = "alpha-renamed"
      expect(sites[:org_a]).not_to be_valid
      expect(sites[:org_a].errors[:site_host_label]).to include(/cannot be changed after the site has been published/)

      refused(/site_host_label is immutable once published/) do
        TenantSite.where(id: sites[:org_a].id).update_all(site_host_label: "alpha-renamed")
      end

      refused(/first_published_at cannot be cleared/) do
        TenantSite.where(id: sites[:org_a].id).update_all(status: "draft", first_published_at: nil)
      end
    end
  end

  it "enforces anti-squatting domain uniqueness and resolves only published sites and verified domains" do
    TenantScope.as_system(reason: "Enable publishing switches") do
      OrganizationModuleSwitch.create!(
        organization: org_a,
        key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current,
        checks: {}
      )
      CompanyModuleSwitch.create!(
        company: company_a1,
        key: ModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current,
        turned_on_by: super_admin,
        checks: []
      )
    end

    enforce_as_runtime_role!
    sites = seed_sites!

    # Two sites can both hold unverified pending claims on the same hostname (anti-squatting!).
    TenantScope.with_website_org(org_a.id) do
      sites[:org_a].domains.create!(hostname: "shared-claim.example.test", dns_status: "pending", ssl_status: "pending")
    end
    comp_domain = TenantScope.with_website_company(org_a.id, company_a1.id) do
      sites[:company_a1].domains.create!(hostname: "shared-claim.example.test", dns_status: "pending", ssl_status: "pending")
    end

    # Neither resolves while sites are draft / domains are pending.
    env = { "TENANT_SITES_BASE_DOMAIN" => "sites-platform.example.test" }
    expect(WebsiteHostRegistry.resolve("shared-claim.example.test", env: env)).to be_nil
    expect(WebsiteHostRegistry.resolve("alpha-firm.sites.sites-platform.example.test", env: env)).to be_nil

    # Publish org_a site and verify its domain.
    TenantScope.with_website_org(org_a.id) do
      sites[:org_a].update!(status: "published", first_published_at: Time.current)
      sites[:org_a].domains.find_by!(hostname: "shared-claim.example.test")
        .update!(dns_status: "verified", ssl_status: "active", verified_at: Time.current)
    end

    # Second site CANNOT verify the already-verified hostname.
    TenantScope.with_website_company(org_a.id, company_a1.id) do
      expect {
        connection.transaction(requires_new: true) do
          comp_domain.update!(dns_status: "verified", ssl_status: "active", verified_at: Time.current)
        end
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    # Published org site resolves both default platform host and verified custom domain.
    resolved_default = WebsiteHostRegistry.resolve("alpha-firm.sites.sites-platform.example.test", env: env)
    expect(resolved_default).to include(
      organization_id: org_a.id,
      company_id: nil,
      tenant_site_id: sites[:org_a].id,
      site_host_label: "alpha-firm",
      template_key: "accounting_tax_firm",
      active_capabilities: include("website", "public_forms")
    )
    resolved_custom = WebsiteHostRegistry.resolve("shared-claim.example.test", env: env)
    expect(resolved_custom).to include(tenant_site_id: sites[:org_a].id, organization_id: org_a.id, company_id: nil)

    # Wrong base domain never resolves (prevents attacker domain spoofing).
    expect(WebsiteHostRegistry.resolve("alpha-firm.sites.attacker.example.test", env: env)).to be_nil

    # Unpublished site stops resolving immediately.
    TenantScope.with_website_org(org_a.id) { sites[:org_a].update!(status: "unpublished") }
    expect(WebsiteHostRegistry.resolve("alpha-firm.sites.sites-platform.example.test", env: env)).to be_nil
    expect(WebsiteHostRegistry.resolve("shared-claim.example.test", env: env)).to be_nil

    # Published company site resolves cleanly.
    TenantScope.with_website_company(org_a.id, company_a1.id) do
      sites[:company_a1].update!(status: "published", first_published_at: Time.current)
    end
    resolved_company = WebsiteHostRegistry.resolve("alpha-client-one.sites.sites-platform.example.test", env: env)
    expect(resolved_company).to include(organization_id: org_a.id, company_id: company_a1.id, tenant_site_id: sites[:company_a1].id)
  end

  it "blocks OrganizationCompanyTransfer when company owns a company-scoped tenant_sites row" do
    enforce_as_runtime_role!
    sites = seed_sites!

    # Rejects appending a Website audit event where company_id does not belong to organization_id.
    TenantScope.as_website_system(reason: "Verify cross-org company ownership check", actor: "spec", organization_id: org_a.id) do
      expect {
        WebsiteAuditLog.append!(
          organization_id: org_a.id,
          company_id: company_b1.id,
          event_category: "mutation",
          action: "cross_org_company#attempt",
          outcome: "denied",
          actor_type: "system"
        )
      }.to raise_error(ActiveRecord::StatementInvalid, /company to belong to p_organization_id/)
    end

    # Append a retained Website audit row specifically for company_a2 before teardown.
    company_a2_audit_id = TenantScope.with_website_company(org_a.id, company_a2.id) do
      WebsiteAuditLog.append!(
        organization_id: org_a.id,
        company_id: company_a2.id,
        event_category: "mutation",
        action: "seed#company_a2_retained",
        outcome: "success",
        actor_type: "system"
      )
    end

    TenantScope.as_system(reason: "Check company transfer blocker for company website") do
      expect(connection.select_value("SELECT company_has_tax_or_website_links(#{company_a2.id})")).to be(true)
      expect(connection.select_value("SELECT company_has_tax_or_website_links(#{company_b1.id})")).to be(false)

      transfer = OrganizationCompanyTransfer.new(company: company_a2)
      expect(transfer.preview.fetch(:blockers)).to include(
        "Company is linked from Tax Practice clients or a Website site; unlink or tear down first"
      )
      expect {
        transfer.transfer!(
          name: "Transferred Client Org",
          slug: "transferred-client-#{SecureRandom.hex(3)}",
          expected_source_organization_id: org_a.id,
          actor: super_admin
        )
      }.to raise_error(OrganizationCompanyTransfer::Conflict, /Website site/)
      expect(company_a2.reload.organization_id).to eq(org_a.id)
    end

    # Tearing down only company_a2's site unblocks transfer even though append-only
    # website_audit_logs retains historical rows referencing company_a2, while leaving
    # sibling company_a1's site intact.
    TenantScope.with_website_company(org_a.id, company_a2.id) do
      target_site_id = sites[:company_a2].id
      TenantSite.where(id: target_site_id).update_all(published_release_id: nil)
      WebsiteFormSubmission.where(tenant_site_id: target_site_id).delete_all
      TenantDomain.where(tenant_site_id: target_site_id).delete_all
      TenantSiteRelease.where(tenant_site_id: target_site_id).delete_all
      TenantSitePage.where(tenant_site_id: target_site_id).delete_all
      TenantSite.where(id: target_site_id).delete_all
    end

    TenantScope.with_website_company(org_a.id, company_a1.id) do
      expect(TenantSite.where(id: sites[:company_a1].id).exists?).to be(true)
    end

    TenantScope.as_system(reason: "Verify transfer succeeds after website teardown despite website_audit_logs") do
      expect(connection.select_value("SELECT company_has_tax_or_website_links(#{company_a2.id})")).to be(false)
      moved = OrganizationCompanyTransfer.new(company: company_a2).transfer!(
        name: "Transferred Client Org",
        slug: "transferred-client-#{SecureRandom.hex(3)}",
        expected_source_organization_id: org_a.id,
        actor: super_admin
      )
      expect(company_a2.reload.organization_id).to eq(moved.id)
    end

    TenantScope.as_website_system(reason: "Verify retained audit row remains in source org after transfer", actor: "spec", organization_id: org_a.id) do
      retained = WebsiteAuditLog.find(company_a2_audit_id)
      expect(retained.organization_id).to eq(org_a.id)
      expect(retained.company_id).to eq(company_a2.id)
      expect(retained.action).to eq("seed#company_a2_retained")
    end
  end

  it "keeps TaxClientMasterGuards.schema_sql backward-compatible for earlier migrations (defaults include_website: false)" do
    expect(TaxClientMasterGuards.schema_sql("public")).not_to include("tenant_sites")
    expect(TaxClientMasterGuards.schema_sql("public", include_website: true)).to include("tenant_sites")
  end

  it "isolates a company library from sibling companies, organization sites and Payroll" do
    enforce_as_runtime_role!
    sites = seed_sites!
    asset = TenantScope.with_website_company(org_a.id, company_a1.id) do
      sites[:company_a1].media_assets.create!(organization_id: org_a.id, company_id: company_a1.id,
        storage_key: "sample", sha256: "0" * 64, kind: "photo", alt_text: "Sample", byte_size: 42, content_type: "image/webp")
    end
    TenantScope.with_website_company(org_a.id, company_a2.id) do
      expect(TenantSiteMediaAsset.where(id: asset.id).delete_all).to eq(0)
      expect(TenantSiteMediaAsset.resolve(sites[:company_a2], { "media_asset_id" => asset.id })).to be_nil
    end
    TenantScope.with_website_org(org_a.id) { expect(TenantSiteMediaAsset.exists?(asset.id)).to be(false) }
    TenantScope.with_website_org(org_b.id) { expect(TenantSiteMediaAsset.exists?(asset.id)).to be(false) }
    TenantScope.as_system(reason: "Check media isolation") { expect(TenantSiteMediaAsset.exists?(asset.id)).to be(false) }
  end
end
