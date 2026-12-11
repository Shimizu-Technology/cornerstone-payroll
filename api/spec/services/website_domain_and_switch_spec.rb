# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Website publishing switches, per-scope domain limits, and page schema validation" do
  let!(:organization) { create(:organization, name: "Harbor Advisory Firm", slug: "firm-#{SecureRandom.hex(3)}") }
  let!(:primary_company) { create(:company, organization: organization, name: "Firm Primary") }
  let!(:client_company) { create(:company, organization: organization, name: "Managed Employer") }
  let!(:practice_copy) do
    create(
      :company,
      organization: organization,
      name: "Managed Practice Copy",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "training_replay",
      migration_rehearsal_status: "ready",
      migration_source_company: client_company
    )
  end
  let!(:org_admin) { create(:user, organization: organization, company: primary_company, role: :org_admin) }

  before do
    organization.update!(primary_company: primary_company)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  describe "org.website.publishing and company.website.publishing switches" do
    it "registers both switches in PlatformModuleCatalog with 1:1 owning modules" do
      expect(PlatformModuleCatalog.switch_definition("org.website.publishing")).to include(
        registry: :organization_module_switch,
        owning_module: "org.website"
      )
      expect(PlatformModuleCatalog.switch_definition("company.website.publishing")).to include(
        registry: :module_switch,
        owning_module: "company.website"
      )
    end

    it "gates org.website.publishing on verify_isolated_runtime! and org.website entitlement" do
      TenantScope.as_system(reason: "Assign enforced org entitlement") do
        OrganizationEntitlement.create!(
          organization: organization, effective_on: Date.current, version: 1,
          enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops], reason: "Includes implied org.website"
        )
      end

      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "runtime not ready")

      TenantScope.as_system(reason: "Attempt turn on while isolation unready") do
        expect {
          OrganizationModuleSwitchService.turn_on!(
            organization,
            OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
            actor: org_admin,
            expected_id: nil
          )
        }.to raise_error(OrganizationModuleSwitchService::NotReady, /Website data isolation/)
      end

      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_call_original

      TenantScope.as_system(reason: "Turn on when ready") do
        switch = OrganizationModuleSwitchService.turn_on!(
          organization,
          OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
          actor: org_admin,
          expected_id: nil
        )
        expect(switch).to be_open
        expect(OrganizationModuleSwitchService.on?(organization, OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)).to be(true)
      end
    end

    it "gates company.website.publishing on verify_isolated_runtime!, company.website entitlement, and practice-copy refusal" do
      TenantScope.as_system(reason: "Assign enforced company entitlement") do
        CompanyEntitlement.create!(
          company: client_company, organization: organization, effective_on: Date.current, version: 1,
          plan_key: "base", addon_module_keys: %w[company.website], payer_type: "client",
          enforcement_mode: "enforced", reason: "Company Website add-on"
        )
      end

      expect {
        ModuleSwitch.turn_on!(practice_copy, ModuleSwitch::WEBSITE_PUBLISHING_KEY, actor: org_admin, expected_id: nil)
      }.to raise_error(ModuleSwitch::Invalid, /practice copies/)

      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "runtime not ready")
      expect {
        ModuleSwitch.turn_on!(client_company, ModuleSwitch::WEBSITE_PUBLISHING_KEY, actor: org_admin, expected_id: nil)
      }.to raise_error(ModuleSwitch::Invalid, /Website data isolation/)

      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_call_original
      switch = ModuleSwitch.turn_on!(client_company, ModuleSwitch::WEBSITE_PUBLISHING_KEY, actor: org_admin, expected_id: nil)
      expect(switch).to be_open
      expect(ModuleSwitch.on?(client_company, ModuleSwitch::WEBSITE_PUBLISHING_KEY)).to be(true)
    end
  end

  describe "per-scope custom_domain_limit independence, expiry, and lock serialization" do
    let!(:org_site) do
      TenantScope.with_website_org(organization.id) do
        TenantSite.create!(organization: organization, site_host_label: "firm-main", template_key: "accounting_tax_firm")
      end
    end
    let!(:company_site) do
      TenantScope.with_website_company(organization.id, client_company.id) do
        TenantSite.create!(
          organization: organization,
          company: client_company,
          site_host_label: "employer-main",
          template_key: "employer_business"
        )
      end
    end

    before do
      TenantScope.as_system(reason: "Assign org and company entitlements with limit 1 each") do
        OrganizationEntitlement.create!(
          organization: organization, effective_on: Date.current, version: 1,
          enforcement_mode: "enforced", enabled_module_keys: %w[org.website],
          limits: { "custom_domain_limit" => 1 }, reason: "Org Website limit 1"
        )
        CompanyEntitlement.create!(
          company: client_company, organization: organization, effective_on: Date.current, version: 1,
          plan_key: "base", addon_module_keys: %w[company.website], payer_type: "client",
          enforcement_mode: "enforced", limits: { "custom_domain_limit" => 1 }, reason: "Company Website limit 1"
        )
      end
    end

    it "enforces org and company custom_domain_limit independently and auto-expires stale pending claims" do
      # Org claims its 1 allowed domain.
      org_domain = WebsiteDomainService.create_org_domain!(
        organization: organization, site: org_site, hostname: "firm-one.example.test", actor: org_admin
      )
      expect(org_domain.dns_status).to eq("pending")

      # Org cannot claim a 2nd domain.
      expect {
        WebsiteDomainService.create_org_domain!(
          organization: organization, site: org_site, hostname: "firm-two.example.test", actor: org_admin
        )
      }.to raise_error(WebsiteDomainService::DomainLimitExceeded) do |error|
        expect(error.limit).to eq(1)
        expect(error.current_count).to eq(1)
      end

      # Managed employer's company.website add-on is NOT blocked by parent firm's org domain limit!
      company_domain = WebsiteDomainService.create_company_domain!(
        company: client_company, site: company_site, hostname: "employer-one.example.test", actor: org_admin
      )
      expect(company_domain.dns_status).to eq("pending")

      # Company cannot claim a 2nd domain at limit 1.
      expect {
        WebsiteDomainService.create_company_domain!(
          company: client_company, site: company_site, hostname: "employer-two.example.test", actor: org_admin
        )
      }.to raise_error(WebsiteDomainService::DomainLimitExceeded)

      # Stale pending claim expires cleanly and frees the limit slot.
      TenantScope.with_website_org(organization.id) do
        org_domain.update_columns(claim_expires_at: 1.hour.ago)
      end
      replacement = WebsiteDomainService.create_org_domain!(
        organization: organization, site: org_site, hostname: "firm-two.example.test", actor: org_admin
      )
      expect(replacement.hostname).to eq("firm-two.example.test")
      TenantScope.with_website_org(organization.id) do
        expect(org_domain.reload.dns_status).to eq("expired")
      end
    end

    it "acquires OrganizationLock for org claims and Company FOR UPDATE for company claims" do
      expect(OrganizationLock).to receive(:acquire!)
        .with(organization.id, mode: "FOR NO KEY UPDATE")
        .and_call_original

      WebsiteDomainService.create_org_domain!(
        organization: organization, site: org_site, hostname: "locked-org.example.test", actor: org_admin
      )

      allow(Company).to receive(:lock).with("FOR UPDATE").and_call_original
      expect(OrganizationLock).to receive(:acquire!)
        .with(organization.id, mode: "FOR SHARE")
        .and_call_original
      WebsiteDomainService.create_company_domain!(
        company: client_company, site: company_site, hostname: "locked-co.example.test", actor: org_admin
      )
      expect(Company).to have_received(:lock).with("FOR UPDATE")
    end

    it "re-reads updated company entitlement limit and revocation under lock when claiming a domain" do
      # Start with limit 2 and claim 1 domain.
      TenantScope.as_system(reason: "Set company limit 2") do
        CompanyEntitlement.where(company: client_company).update_all(limits: { "custom_domain_limit" => 2 })
      end

      snapshot = WebsiteDomainService.company_runtime_state(client_company)
      expect(snapshot.fetch(:custom_domain_limit)).to eq(2)

      WebsiteDomainService.create_company_domain!(
        company: client_company, site: company_site, hostname: "first-fresh.example.test", actor: org_admin
      )

      # Entitlement drops from 2 -> 1 after initial snapshot; service must re-read under lock and reject 2nd claim.
      TenantScope.as_system(reason: "Lower company limit to 1") do
        CompanyEntitlement.where(company: client_company).update_all(limits: { "custom_domain_limit" => 1 })
      end

      expect {
        WebsiteDomainService.create_company_domain!(
          company: client_company, site: company_site, hostname: "second-stale.example.test", actor: org_admin
        )
      }.to raise_error(WebsiteDomainService::DomainLimitExceeded)

      # Entitlement revokes company.website under enforced mode; service must re-read under lock and refuse.
      TenantScope.as_system(reason: "Revoke company.website under enforced mode") do
        CompanyEntitlement.where(company: client_company).update_all(addon_module_keys: [], enforcement_mode: "enforced")
      end

      expect {
        WebsiteDomainService.create_company_domain!(
          company: client_company, site: company_site, hostname: "revoked-co.example.test", actor: org_admin
        )
      }.to raise_error(WebsiteDomainService::ModuleNotEntitled)
    end
  end

  describe "WebsitePageSchema strict typed validation" do
    it "accepts valid structured sections and rejects raw HTML, script tags, javascript URLs, and inline handlers" do
      valid = [
        {
          "id" => "hero-1",
          "type" => "hero",
          "heading" => "Modern Accounting Services",
          "cta_label" => "Schedule Call",
          "cta_url" => "/contact"
        },
        {
          "id" => "services-1",
          "type" => "service_cards",
          "heading" => "Services",
          "items" => [
            { "title" => "Tax Prep", "description" => "Individual and business filings.", "cta_url" => "https://example.test/info?topic=tax#rates" }
          ]
        },
        {
          "id" => "form-1",
          "type" => "form_embed",
          "form_kind" => "business_tax_inquiry",
          "heading" => "Business Tax Inquiry"
        }
      ]
      expect(WebsitePageSchema.validate_sections(valid, template_key: "accounting_tax_firm", page_key: "home")).to be_empty

      # Rejects business_tax_inquiry on employer_business template.
      expect(WebsitePageSchema.validate_sections(valid, template_key: "employer_business", page_key: "home"))
        .to include(a_string_including("business_tax_inquiry"))

      # Rejects <script>, raw HTML tags, javascript: URLs, protocol-relative URLs, backslashes, and inline event handlers.
      [
        [ { "type" => "hero", "heading" => "<script>alert(1)</script>" } ],
        [ { "type" => "rich_text", "body" => "Hello <b>world</b>" } ],
        [ { "type" => "hero", "heading" => "Safe", "cta_url" => "javascript:alert(1)" } ],
        [ { "type" => "hero", "heading" => "Safe", "cta_url" => "//evil.example/x" } ],
        [ { "type" => "hero", "heading" => "Safe", "image_url" => "/\\evil" } ],
        [ { "type" => "rich_text", "body" => "Click here onload=alert(1)" } ],
        [ { "type" => "hero", "heading" => "Safe", "raw_html" => "<div>nope</div>" } ],
        [ { "type" => "form_embed", "form_kind" => false } ]
      ].each do |bad_sections|
        errors = WebsitePageSchema.validate_sections(bad_sections, template_key: "accounting_tax_firm")
        expect(errors).not_to be_empty, "expected errors for #{bad_sections.inspect}"
      end

      # Rejects aggregate serialized sections exceeding the 200,000-byte DB constraint before save.
      oversized = Array.new(3) do |s_idx|
        {
          "type" => "faq_list",
          "heading" => "FAQ #{s_idx}",
          "items" => Array.new(24) { |q_idx| { "question" => "Question #{q_idx}", "answer" => "a" * 3_500 } }
        }
      end
      expect(WebsitePageSchema.validate_sections(oversized, template_key: "accounting_tax_firm"))
        .to include(a_string_including("200000 bytes"))

      # Rejects default_host exceeding MAX_HOSTNAME_LENGTH (253 chars) to match resolve().
      long_domain = "#{('a' * 63)}.#{('b' * 63)}.#{('c' * 63)}.#{('d' * 57)}"
      expect(WebsiteHostRegistry.default_host("firm", env: { "TENANT_SITES_BASE_DOMAIN" => long_domain })).to be_nil

      # Refuses destroying a TenantSite that has retained children, and refuses incompatible template changes.
      TenantScope.with_website_org(organization.id) do
        site = TenantSite.create!(
          organization: organization,
          site_host_label: "schema-check-firm",
          template_key: "accounting_tax_firm"
        )
        site.pages.create!(
          organization_id: organization.id,
          page_key: "contact",
          title: "Contact",
          slug: "contact",
          sections: [ { "type" => "form_embed", "form_kind" => "business_tax_inquiry", "heading" => "Business Tax Inquiry" } ]
        )
        expect(site.destroy).to be(false)
        expect(site.errors.full_messages.join(" ")).to match(/dependent/i)

        site.template_key = "employer_business"
        expect(site).not_to be_valid
        expect(site.errors[:template_key].join(" ")).to include("business_tax_inquiry")
      end
    end
  end
end

RSpec.describe "WebsiteDomainService concurrency at custom_domain_limit = 1", :rls do
  self.use_transactional_tests = false

  let!(:race_org) { create(:organization, name: "Race Org", slug: "race-org-#{SecureRandom.hex(4)}") }
  let!(:race_company) { create(:company, organization: race_org, name: "Race Co") }
  let!(:race_admin) { create(:user, organization: race_org, company: race_company, role: :org_admin, email: "race-#{SecureRandom.hex(4)}@example.test") }
  let!(:race_site) do
    TenantScope.with_website_org(race_org.id) do
      TenantSite.create!(organization: race_org, site_host_label: "race-#{SecureRandom.hex(3)}", template_key: "accounting_tax_firm")
    end
  end

  before do
    TenantScope.as_system(reason: "Set limit 1 for concurrency test") do
      OrganizationEntitlement.create!(
        organization: race_org, effective_on: Date.current, version: 1,
        enforcement_mode: "enforced", enabled_module_keys: %w[org.website],
        limits: { "custom_domain_limit" => 1 }, reason: "Concurrency test"
      )
    end
  end

  after do
    site_id = race_site.id
    org_id = race_org.id
    TenantScope.as_website_system(reason: "Cleanup concurrency test", actor: "spec", organization_id: org_id) do
      TenantDomain.where(tenant_site_id: site_id).delete_all
      TenantSite.where(id: site_id).delete_all
      connection = ActiveRecord::Base.connection
      connection.transaction do
        connection.execute("SET LOCAL app.website_audit_log_owner_escape_hatch = 'allow_owner_mutation'")
        connection.execute("DELETE FROM website_audit_logs WHERE organization_id = #{Integer(org_id)}")
      end
    end
    TenantScope.as_system(reason: "Cleanup concurrency org") do
      OrganizationEntitlement.where(organization_id: org_id).delete_all
      race_admin.delete
      race_company.delete
      race_org.delete
    end
  end

  it "allows strictly one domain claim under concurrent org requests" do
    barrier = Queue.new
    results = Queue.new
    threads = 2.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.pop
          begin
            domain = WebsiteDomainService.create_org_domain!(
              organization: race_org,
              site: race_site,
              hostname: "race-#{idx}-#{SecureRandom.hex(3)}.example.test",
              actor: race_admin
            )
            results << [ :ok, domain.id ]
          rescue WebsiteDomainService::DomainLimitExceeded => error
            results << [ :limit_exceeded, error.message ]
          end
        end
      end
    end

    2.times { barrier << :go }
    threads.each(&:join)

    outcomes = 2.times.map { results.pop }
    expect(outcomes.count { |status, _| status == :ok }).to eq(1)
    expect(outcomes.count { |status, _| status == :limit_exceeded }).to eq(1)
  end
end
