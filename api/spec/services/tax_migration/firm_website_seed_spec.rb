# frozen_string_literal: true

require "rails_helper"

# p4.06 (#998): the migrated firm's five-page static site and its legacy
# cornerstone-tax _redirects rules. Every page, /form-2848 included, is a
# static file; only the legacy /admin, /staff, /intake and /portal URLs
# redirect, and the ID-carrying ones go through the API redirector before
# any catch-all.
RSpec.describe TaxMigration::FirmWebsiteSeed do
  include ActiveJob::TestHelper

  let(:base_domain) { "sites-seed.example.test" }
  let(:api_origin) { "https://forms-api.example.test" }
  let(:staff_origin) { "https://payroll-staff.example.test" }
  let(:portal_url) { "https://seed-firm.portal.portal-seed.example.test" }
  let(:memory) { WebsitePublisher::Memory.new }
  let!(:organization) { create(:organization, name: "Sample Tax Office", portal_host_label: "seed-firm") }
  let!(:company) { create(:company, organization: organization) }
  let!(:operator) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:profile) { { phone: "671-555-0100", email: "office@seed-firm.example.test", hours: "Mon-Fri 8-5" } }
  let(:seed) { described_class.new(organization: organization, actor: operator, site_host_label: "seed-firm", profile: profile) }
  let(:site_host) { "seed-firm.sites.#{base_domain}" }

  around do |example|
    env = { "TENANT_SITES_BASE_DOMAIN" => base_domain, "TAX_PORTAL_BASE_DOMAIN" => "portal-seed.example.test",
            "WEBSITE_PUBLIC_API_ORIGIN" => api_origin, "FRONTEND_URL" => staff_origin, "WEBSITE_PUBLISHER" => nil }
    previous = env.keys.index_with { |key| ENV.fetch(key, nil) }
    env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    WebsitePublisher.with_adapter(memory) { example.run }
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before { RlsDatabase.reset_isolated_runtime_cache! }
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def turn_on_publishing!
    TenantScope.as_system(reason: "Turn on org Website publishing") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current, checks: {})
    end
  end

  def pages(site)
    TenantScope.with_website_org(organization.id) { site.pages.ordered.to_a }
  end

  describe TaxMigration::LegacyRedirectManifest do
    let(:rules) do
      described_class.rules(site_host: site_host, api_origin: api_origin, staff_origin: staff_origin, portal_url: portal_url)
    end

    it "sends ID and sign-in URLs to the redirector before any static rule or catch-all" do
      froms = rules.pluck("from")
      redirector = "#{api_origin}/api/v1/public/legacy_tax_redirect"
      sign_in = "#{redirector}?kind=staff_sign_in&host=#{site_host}"
      expect(rules.first(9)).to eq([
        { "from" => "/admin/clients/:legacy_id", "to" => "#{redirector}?kind=admin_client&host=#{site_host}&legacy_id=:legacy_id", "status" => 302 },
        { "from" => "/admin/returns/:legacy_id", "to" => "#{redirector}?kind=admin_return&host=#{site_host}&legacy_id=:legacy_id", "status" => 302 },
        { "from" => "/portal/returns/:legacy_id", "to" => "#{redirector}?kind=portal_return&host=#{site_host}&legacy_id=:legacy_id", "status" => 302 },
        { "from" => "/staff/sign-in", "query" => { "return_to" => ":return_to" }, "to" => "#{sign_in}&return_to=:return_to", "status" => 302 },
        { "from" => "/staff/sign-in", "query" => { "redirect_url" => ":redirect_url" }, "to" => "#{sign_in}&redirect_url=:redirect_url", "status" => 302 },
        { "from" => "/staff/sign-in", "to" => sign_in, "status" => 302 },
        { "from" => "/staff/sign-in/*", "query" => { "return_to" => ":return_to" }, "to" => "#{sign_in}&return_to=:return_to", "status" => 302 },
        { "from" => "/staff/sign-in/*", "query" => { "redirect_url" => ":redirect_url" }, "to" => "#{sign_in}&redirect_url=:redirect_url", "status" => 302 },
        { "from" => "/staff/sign-in/*", "to" => sign_in, "status" => 302 }
      ])
      expect(froms.last(3)).to eq(%w[/admin/* /staff/* /portal/*])
      expect(froms).to include("/admin", "/admin/operations", "/admin/tasks", "/admin/activity", "/admin/settings", "/admin/users",
        "/admin/time", "/admin/schedule", "/staff", "/intake", "/portal", "/portal/returns", "/portal/documents", "/portal/settings")
      expect(froms).not_to include("/", "/about", "/services", "/form-2848", "/contact")
      to = rules.to_h { |rule| [ rule["from"], rule["to"] ] }
      expect(to).to include("/admin/tasks" => "#{staff_origin}/tax/daily-tasks", "/admin/activity" => "#{staff_origin}/tax/audit-logs",
        "/portal/documents" => "#{portal_url}/returns", "/portal/*" => "#{portal_url}/:splat", "/intake" => "/contact/")
      # Every destination is the redirector, the staff app, the portal, or a page on the site.
      expect(rules.pluck("to")).to all(satisfy { |to| to.start_with?("#{redirector}?", "#{staff_origin}/", "#{portal_url}/", "/contact/") })
    end

    it "leaves out portal rules without a branded portal and refuses a non-https origin" do
      without = described_class.rules(site_host: site_host, api_origin: api_origin, staff_origin: staff_origin)
      expect(without.pluck("from").grep(%r{\A/portal})).to be_empty

      [ { api_origin: "http://forms-api.example.test" }, { staff_origin: "https://staff.example.test/app" },
        { portal_url: "javascript:alert(1)" }, { site_host: "evil.example.test/x" } ].each do |override|
        arguments = { site_host: site_host, api_origin: api_origin, staff_origin: staff_origin, portal_url: portal_url }.merge(override)
        expect { described_class.rules(**arguments) }.to raise_error(ArgumentError), override.inspect
      end
    end
  end

  it "seeds the five typed pages idempotently with SEO text and a Form 2848 resource page" do
    site = seed.seed!
    first = pages(site).map { |page| [ page.page_key, page.slug, page.position, page.id ] }
    expect(first.map { |key, slug, position, _| [ key, slug, position ] })
      .to eq([ [ "home", "/", 0 ], [ "about", "about", 1 ], [ "services", "services", 2 ], [ "resource", "form-2848", 3 ], [ "contact", "contact", 4 ] ])
    pages(site).each do |page|
      expect(page.seo_title).to be_present
      expect(page.seo_description).to be_present
      expect(WebsitePageSchema.validate_sections(page.sections, template_key: "accounting_tax_firm", page_key: page.page_key)).to eq([])
    end
    expect(site.reload).to have_attributes(template_key: "accounting_tax_firm", site_host_label: "seed-firm", company_id: nil, status: "draft")
    expect(site.branding).to include("display_name" => "Sample Tax Office", "contact_phone" => "671-555-0100")

    TenantScope.with_website_org(organization.id) { site.pages.find_by(page_key: "about").update!(title: "Edited", sections: []) }
    again = described_class.new(organization: organization, actor: operator, site_host_label: "ignored-label", profile: profile).seed!
    expect(again.id).to eq(site.id)
    expect(pages(again).map { |page| [ page.page_key, page.slug, page.position, page.id ] }).to eq(first)
    expect(pages(again).find { |page| page.page_key == "about" }.title).to eq("About")
    expect(TenantScope.with_website_org(organization.id) { TenantSite.org_scoped.for_organization(organization).count }).to eq(1)
    actions = TenantScope.with_website_org(organization.id) { WebsiteAuditLog.where(action: "tenant_site#legacy_seed").pluck(:outcome) }
    expect(actions).to eq(%w[success success])
  end

  it "publishes /form-2848 and every other page as static files, with the legacy _redirects rules" do
    turn_on_publishing!
    seed.seed!
    release = seed.publish!

    expect(enqueued_jobs.map { |job| job["job_class"] }).to include("WebsitePublishJob")
    expect(release.snapshot.fetch("platform_redirects").pluck("from")).to include("/admin/clients/:legacy_id", "/portal/returns/:legacy_id")
    perform_enqueued_jobs
    files = memory.live_files("seed-firm")

    expect(files.keys).to include("/index.html", "/about/index.html", "/services/index.html", "/form-2848/index.html",
      "/contact/index.html", "/intake/business/index.html", "/sitemap.xml", "/robots.txt", "/_redirects")
    form_page = files.fetch("/form-2848/index.html")
    expect(form_page).to include("Form 2848: Power of Attorney")
    # A plain static page: the bundle's own script only, and no redirect away from it.
    expect(form_page.scan(/<script\b[^>]*\bsrc=[^>]*>/)).to eq([ %(<script src="/assets/site.js" defer>) ])
    expect(form_page).not_to include("legacy_tax_redirect", "http-equiv=\"refresh\"")
    expect(files.fetch("/sitemap.xml")).to include("https://#{site_host}/form-2848/")
    expect(files.fetch("/robots.txt")).to include("Sitemap: https://#{site_host}/sitemap.xml")

    # The sign-in rules forward each return path parameter, ahead of the bare
    # rule that opens Tax home.
    sign_in = "#{api_origin}/api/v1/public/legacy_tax_redirect?kind=staff_sign_in&host=#{site_host}"
    expect(files.fetch("/_redirects").lines.grep(%r{\A/staff/sign-in})).to eq([
      "/staff/sign-in return_to=:return_to #{sign_in}&return_to=:return_to 302\n",
      "/staff/sign-in redirect_url=:redirect_url #{sign_in}&redirect_url=:redirect_url 302\n",
      "/staff/sign-in #{sign_in} 302\n",
      "/staff/sign-in/* return_to=:return_to #{sign_in}&return_to=:return_to 302\n",
      "/staff/sign-in/* redirect_url=:redirect_url #{sign_in}&redirect_url=:redirect_url 302\n",
      "/staff/sign-in/* #{sign_in} 302\n"
    ])
    redirects = files.fetch("/_redirects").lines.map(&:split).map { |fields| fields.reject { |field| field.match?(/\A[a-z_]+=:[a-z_]+\z/) } }
    froms = redirects.map(&:first)
    expect(froms).not_to include("/form-2848", "/form-2848/", "/", "/about", "/services", "/contact")
    expect(froms.index("/admin/clients/:legacy_id")).to be < froms.index("/admin/*")
    expect(froms.index("/portal/returns/:legacy_id")).to be < froms.index("/portal/*")
    expect(froms.index("/staff/sign-in/*")).to be < froms.index("/staff/*")
    expect(froms.count("/portal")).to eq(1)
    expect(froms.count("/portal/*")).to eq(1)
    expect(redirects.to_h { |from, to, _| [ from, to ] }.fetch("/portal/returns/:legacy_id"))
      .to eq("#{api_origin}/api/v1/public/legacy_tax_redirect?kind=portal_return&host=#{site_host}&legacy_id=:legacy_id")

    # A later publish without new rules keeps the legacy rules.
    later = TenantScope.with_website_org(organization.id) do
      WebsiteReleaseService.request_publish!(site: TenantSite.org_scoped.for_organization(organization).first, actor: operator,
        portal_url: portal_url)
    end
    expect(later.snapshot.fetch("platform_redirects")).to eq(release.snapshot.fetch("platform_redirects"))
  end

  it "refuses to publish before publishing is on or the site is seeded, and refuses an inactive operator" do
    expect { seed.publish! }.to raise_error(TaxMigration::Refused, /Website publishing/)
    turn_on_publishing!
    expect { seed.publish! }.to raise_error(TaxMigration::Refused, /Seed the firm's site first/)

    operator.update!(active: false)
    expect { seed.seed! }.to raise_error(TaxMigration::Refused, /active staff operator/)
  end

  it "refuses to publish cleanly when the published sites base domain isn't configured" do
    turn_on_publishing!
    seed.seed!
    ENV.delete("TENANT_SITES_BASE_DOMAIN")

    expect { seed.publish! }.to raise_error(TaxMigration::Refused, /TENANT_SITES_BASE_DOMAIN/)
    expect(enqueued_jobs).to be_empty
  end

  it "restores swapped page slugs on a rerun, keeping every page's ID" do
    site = seed.seed!
    ids = pages(site).to_h { |page| [ page.page_key, page.id ] }
    TenantScope.with_website_org(organization.id) do
      site.pages.find_by(page_key: "about").update!(slug: "team")
      site.pages.find_by(page_key: "services").update!(slug: "about")
      site.pages.find_by(page_key: "contact").update!(slug: "services")
    end

    seed.seed!

    expect(pages(site).to_h { |page| [ page.page_key, [ page.id, page.slug ] ] }).to eq(
      "home" => [ ids["home"], "/" ], "about" => [ ids["about"], "about" ], "services" => [ ids["services"], "services" ],
      "resource" => [ ids["resource"], "form-2848" ], "contact" => [ ids["contact"], "contact" ]
    )
  end

  it "marks the release failed when the publish job can't be queued, so the next publish isn't blocked" do
    turn_on_publishing!
    seed.seed!
    allow(WebsitePublishJob).to receive(:perform_later).and_raise(StandardError, "queue unavailable")

    expect { seed.publish! }.to raise_error(StandardError, "queue unavailable")
    failed = TenantScope.with_website_org(organization.id) { TenantSiteRelease.where(organization_id: organization.id).sole }
    expect(failed).to have_attributes(status: "failed")
    expect(failed.notes).to include("Publish failed: it couldn't be queued")

    allow(WebsitePublishJob).to receive(:perform_later).and_call_original
    expect(seed.publish!).to have_attributes(status: "building", version_number: 2)
    expect(enqueued_jobs.map { |job| job["job_class"] }).to eq(%w[WebsitePublishJob])
  end

  describe "a later publish without new platform rules" do
    let(:site) { TenantScope.with_website_org(organization.id) { TenantSite.org_scoped.for_organization(organization).first } }

    def republish(portal_url:, **options)
      TenantScope.with_website_org(organization.id) do
        WebsiteReleaseService.request_publish!(site: site, actor: operator, portal_url: portal_url, **options).tap do |release|
          release.update!(status: "failed")
        end
      end
    end

    it "keeps the legacy rules after a teardown, and an explicit [] still clears them" do
      turn_on_publishing!
      seed.seed!
      first = seed.publish!
      perform_enqueued_jobs
      TenantScope.as_system(reason: "Turn Website publishing off") do
        OrganizationModuleSwitch.where(organization: organization, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)
          .update_all(turned_off_at: Time.current, off_reason: "Spec teardown")
      end
      WebsiteTeardownService.teardown_site!(organization_id: organization.id, company_id: nil, trigger: "org_publishing_off",
        adapter: memory)
      expect(site.reload).to have_attributes(status: "unpublished", published_release_id: nil)
      turn_on_publishing!

      after_teardown = republish(portal_url: portal_url)
      expect(after_teardown.snapshot.fetch("platform_redirects")).to eq(first.snapshot.fetch("platform_redirects"))

      cleared = republish(portal_url: portal_url, platform_redirects: [])
      expect(cleared.snapshot.fetch("platform_redirects")).to eq([])
      expect(cleared.snapshot.dig("artifact", "files")).not_to be_empty
      expect(republish(portal_url: portal_url).snapshot.fetch("platform_redirects")).to eq([])
      # The earlier release keeps its own rules for rollback.
      expect(first.reload.snapshot.fetch("platform_redirects")).not_to be_empty
    end

    it "points the portal rules at the current portal origin when the label changed before the portal opened" do
      turn_on_publishing!
      seed.seed!
      first = seed.publish!
      TenantScope.with_website_org(organization.id) { first.update!(status: "failed") }
      TenantScope.as_system(reason: "Rename the portal before it opens") { organization.update!(portal_host_label: "renamed-firm") }
      renamed = "https://renamed-firm.portal.portal-seed.example.test"

      release = republish(portal_url: renamed)

      rules = release.snapshot.fetch("platform_redirects").to_h { |rule| [ rule["from"], rule["to"] ] }
      expect(rules).to include("/portal" => "#{renamed}/returns", "/portal/settings" => "#{renamed}/settings",
        "/portal/*" => "#{renamed}/:splat")
      expect(rules.fetch("/portal/returns/:legacy_id")).to include("/api/v1/public/legacy_tax_redirect?kind=portal_return")
      expect(release.snapshot.to_json).not_to include(portal_url)
      expect(first.reload.snapshot.fetch("platform_redirects").pluck("to")).to include("#{portal_url}/settings")

      # With no portal at all, the portal rules go and the staff rules stay.
      without = republish(portal_url: nil).snapshot.fetch("platform_redirects")
      expect(without.pluck("from").grep(%r{\A/portal})).to be_empty
      expect(without.pluck("from")).to include("/admin/clients/:legacy_id", "/staff/sign-in")
    end
  end

  it "refuses when the isolated runtime isn't ready" do
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "broken")

    expect { seed.seed! }.to raise_error(TaxMigration::Refused, /isolated Website runtime/)
  end
end
