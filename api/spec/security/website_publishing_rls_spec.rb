# frozen_string_literal: true

require "rails_helper"

# p3.08 (#989): static publishing, one-click rollback, custom-domain
# verification, and automated teardown under the real non-owner payroll_app
# role. Jobs pinned to one tenant never read or change another tenant's site,
# a domain serves (and gets public form CORS) only after DNS ownership and
# SSL are proven, switching publishing off unpublishes the static host and
# revokes CORS, and every job fails closed when the isolated runtime isn't
# ready.
RSpec.describe "Website publishing under enforced RLS", :rls do
  include EnforcedRlsHelpers
  include ActiveJob::TestHelper

  WebsitePublishingSpecResolver = Struct.new(:txt, :cname) do
    def txt_records(_name) = txt
    def cname_target(_name) = cname
  end

  let(:connection) { ActiveRecord::Base.connection }
  let(:base_domain) { "sites-platform.example.test" }
  let(:portal_base) { "portal-platform.example.test" }
  let(:memory) { WebsitePublisher::Memory.new }
  let!(:org_a) { create(:organization, name: "Harbor Tax Office", slug: "harbor-#{SecureRandom.hex(3)}", portal_host_label: "harbor-#{SecureRandom.hex(2)}") }
  let!(:org_b) { create(:organization, name: "Lagoon Tax Office", slug: "lagoon-#{SecureRandom.hex(3)}") }
  let!(:primary_a) { create(:company, organization: org_a, name: "Harbor Primary") }
  let!(:company_a1) { create(:company, organization: org_a, name: "Reef Bakery Synthetic") }
  let!(:super_admin) { create(:user, organization: org_a, company: primary_a, role: :super_admin) }

  around do |example|
    keys = %w[TENANT_SITES_BASE_DOMAIN TAX_PORTAL_BASE_DOMAIN WEBSITE_PUBLIC_API_ORIGIN WEBSITE_PUBLISHER]
    previous = keys.index_with { |key| ENV.fetch(key, nil) }
    ENV.delete("WEBSITE_PUBLISHER")
    ENV["TENANT_SITES_BASE_DOMAIN"] = base_domain
    ENV["TAX_PORTAL_BASE_DOMAIN"] = portal_base
    ENV["WEBSITE_PUBLIC_API_ORIGIN"] = "https://forms-api.example.test"
    WebsitePublisher.with_adapter(memory) { example.run }
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    org_a.update!(primary_company: primary_a)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Turn on Website publishing for the spec") do
      [ org_a, org_b ].each do |organization|
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
          turned_on_at: Time.current, checks: {})
      end
    end
    TenantScope.with_company(company_a1.id) do
      CompanyModuleSwitch.create!(company: company_a1, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current,
        turned_on_by: super_admin)
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def create_site(organization, label, company: nil, template: "accounting_tax_firm")
    in_scope(organization.id, company&.id) do
      site = TenantSite.create!(organization: organization, company: company, site_host_label: label, template_key: template,
        branding: { "display_name" => label.titleize, "contact_email" => "office@#{label}.example.test" })
      WebsitePageSchema.default_pages_for(template).each { |attrs| site.pages.create!(**attrs) }
      site
    end
  end

  def publish!(site, company: nil, portal_url: nil)
    release = in_site_scope(site) do
      WebsiteReleaseService.request_publish!(site: site, actor: super_admin, portal_url: portal_url)
    end
    expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: site.organization_id, company_id: company&.id)).to eq(:live)
    in_site_scope(site) { release.reload }
  end

  def in_site_scope(site, &)
    in_scope(site.organization_id, site.company_id, &)
  end

  def in_scope(organization_id, company_id, &)
    if company_id
      TenantScope.with_website_company(organization_id, company_id, &)
    else
      TenantScope.with_website_org(organization_id, &)
    end
  end

  it "rebuilds from stored media after edits and keeps the previous release's references" do
    enforce_as_runtime_role!
    site = create_site(org_a, "sample-studio", template: "employer_business")
    bytes = "sample".b
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    baseline = connection.open_transactions
    allow(storage).to receive(:download_with_limit) do
      expect(TenantScope.current).to be_nil
      expect(connection.open_transactions).to eq(baseline)
      bytes
    end
    asset = in_site_scope(site) do
      photo = site.media_assets.create!(organization_id: org_a.id, kind: "photo", alt_text: "Sample",
        storage_key: "website-media/sample", content_type: "image/webp", byte_size: bytes.size, sha256: Digest::SHA256.hexdigest(bytes))
      site.update!(branding: { "logo_media_asset_id" => photo.id })
      photo
    end
    release = in_site_scope(site) { WebsiteReleaseService.request_publish!(site: site, actor: super_admin, portal_url: nil) }
    expect(storage).not_to have_received(:download_with_limit)
    expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:live)
    expect(storage).to have_received(:download_with_limit).once
    files = memory.live_files(site.site_host_label)
    expect(release.snapshot["artifact"]).to eq("sha256" => WebsiteStaticBundle.digest(files), "bytes" => files.values.sum(&:bytesize),
      "files" => files.transform_values { |body| Digest::SHA256.hexdigest(body) })
    in_site_scope(site) do
      asset.update!(alt_text: "Updated")
      site.reload.update!(branding: {})
      expect(TenantSiteMediaAsset.usage(site)[asset.id]).to eq([ "Release 1" ])
      expect(release.snapshot.fetch("media").first.fetch("alt_text")).to eq("Sample")
    end
    expect(WebsiteStaticBundle.build(release.snapshot).sha256).to eq(release.artifact_sha256)
  end

  it "publishes and rolls back only the job's own tenant, as payroll_app" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    site_b = create_site(org_b, "lagoon-tax")
    portal_url = TaxPortalOriginRegistry.portal_origin(org_a.portal_host_label)

    release = TenantScope.with_website_org(org_a.id) do
      WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: portal_url, notes: "First launch")
    end
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
    expect(release.status).to eq("building")
    expect(release.artifact_sha256).to match(/\A\h{64}\z/)

    # A release ID run against another organization or company scope finds nothing.
    expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_b.id, company_id: nil)).to eq(:skipped)
    expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: company_a1.id)).to eq(:skipped)
    expect(memory.calls).to be_empty

    expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:live)
    files = memory.live_files("harbor-tax")
    expect(files.fetch("/_redirects")).to start_with("/portal #{portal_url} 302\n")
    expect(files.fetch("/index.html")).to include("Trusted Tax &amp; Accounting Advisory")

    TenantScope.with_website_org(org_b.id) do
      expect(TenantSiteRelease.count).to eq(0)
      expect(WebsiteAuditLog.where(event_category: "publish").count).to eq(0)
      expect(TenantSite.find(site_b.id).status).to eq("draft")
    end
    TenantScope.with_website_company(org_a.id, company_a1.id) { expect(TenantSiteRelease.count).to eq(0) }

    first = TenantScope.with_website_org(org_a.id) do
      expect(site_a.reload).to have_attributes(status: "published", published_release_id: release.id)
      expect(WebsiteAuditLog.where(event_category: "publish", action: "tenant_site_release#deploy", outcome: "success").count).to eq(1)
      site_a.pages.find_by!(page_key: "home").update!(title: "Welcome")
      release.reload
    end
    second = publish!(site_a, portal_url: portal_url)
    expect(memory.live_files("harbor-tax").fetch("/index.html")).to include(">Welcome</a>")

    WebsiteReleaseService.rollback!(organization_id: org_a.id, company_id: nil, release_id: first.id, actor: super_admin)
    # A release ID from this organization means nothing in another one.
    expect { WebsiteReleaseService.rollback!(organization_id: org_b.id, company_id: nil, release_id: first.id, actor: super_admin) }
      .to raise_error(WebsiteReleaseService::Refused) { |error| expect(error.code).to eq("website_release_not_found") }
    TenantScope.with_website_org(org_a.id) do
      expect(site_a.reload.published_release_id).to eq(first.id)
      expect(second.reload.status).to eq("rolled_back")
      expect(WebsiteAuditLog.where(action: "tenant_site_release#rollback", actor_user_id: super_admin.id).count).to eq(1)
      expect { first.update!(snapshot: {}) }.to raise_error(ActiveRecord::RecordInvalid)
    end
    expect(memory.site("harbor-tax").live_deploy_id).to eq(first.deploy_id)
    expect(memory.site("lagoon-tax")).to be_nil
  end

  it "serves a custom domain and its form CORS only after DNS ownership and SSL, and never for another tenant" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    site_b = create_site(org_b, "lagoon-tax")
    publish!(site_a)
    publish!(site_b)
    hostname = "www.harbor-tax.example.test"

    domain = WebsiteDomainService.create_org_domain!(organization: org_a, site: site_a, hostname: hostname, actor: super_admin)
    check_a = ->(resolver, organization: org_a) {
      WebsiteDomainVerifier.check!(organization_id: organization.id, company_id: nil, domain_id: domain.id, actor: super_admin, resolver: resolver)
    }
    _, check = check_a.call(WebsitePublishingSpecResolver.new([], nil))
    expect(check.ownership_proven).to be(false)
    TenantScope.with_website_org(org_a.id) { expect(domain.reload).to have_attributes(dns_status: "pending", verified_at: nil) }

    _, check = check_a.call(WebsitePublishingSpecResolver.new([ domain.verification_token ], "attacker.example.test"))
    expect(check).to have_attributes(txt_found: true, cname_ok: false, ownership_proven: false)
    # Another organization can't check this domain at all.
    expect { check_a.call(WebsitePublishingSpecResolver.new([ domain.verification_token ], nil), organization: org_b) }
      .to raise_error(WebsiteDomainVerifier::Refused) { |error| expect(error.code).to eq("domain_not_found") }
    expect(memory.calls.map(&:first)).not_to include(:attach_domain)

    memory.set_ssl_status!(hostname, :pending)
    proven = WebsitePublishingSpecResolver.new([ domain.verification_token ], "harbor-tax.sites.#{base_domain}")
    expect { check_a.call(proven) }.to have_enqueued_job(WebsiteDomainSslJob).with(domain.id, org_a.id, nil)
    TenantScope.with_website_org(org_a.id) { expect(domain.reload).to have_attributes(dns_status: "pending", ssl_status: "pending") }

    # Ownership proven but no certificate yet: no resolution and no CORS.
    expect(WebsiteHostRegistry.resolve(hostname)).to be_nil
    expect(WebsiteHostRegistry.public_form_origin?("https://#{hostname}")).to be(false)
    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: domain.id, organization_id: org_a.id, company_id: nil)).to eq(:pending)

    # Another tenant's job can't touch the domain.
    memory.set_ssl_status!(hostname, :active)
    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: domain.id, organization_id: org_b.id, company_id: nil)).to eq(:skipped)
    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: domain.id, organization_id: org_a.id, company_id: nil)).to eq(:active)
    TenantScope.with_website_org(org_a.id) { expect(domain.reload).to have_attributes(dns_status: "verified", ssl_status: "active") }
    expect(WebsiteHostRegistry.resolve(hostname)).to include(tenant_site_id: site_a.id)
    expect(WebsiteHostRegistry.public_form_origin?("https://#{hostname}")).to be(true)

    # The other tenant can neither claim nor attach the verified hostname.
    expect { WebsiteDomainService.create_org_domain!(organization: org_b, site: site_b, hostname: hostname, actor: super_admin) }
      .to raise_error(WebsiteDomainService::DomainConflict)
    expect { memory.attach_domain(site_key: "lagoon-tax", primary_host: "lagoon-tax.sites.#{base_domain}", hostname: hostname) }
      .to raise_error(WebsitePublisher::DomainConflict)
    TenantScope.with_website_org(org_b.id) { expect(TenantDomain.count).to eq(0) }

    # Removing the domain detaches it on the static host and revokes CORS.
    removed = nil
    expect do
      removed = TenantScope.with_website_org(org_a.id) { WebsiteDomainService.remove_domain!(site: site_a, domain: domain, actor: super_admin) }
    end.to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "domain_removed", super_admin.id, domain.id)
    expect(removed.dangling_dns_warning_at).to be_present
    expect(WebsiteHostRegistry.public_form_origin?("https://#{hostname}")).to be(false)
    expect(WebsiteTeardownJob.perform_now(org_a.id, nil, "domain_removed", super_admin.id, domain.id)).to eq(:detached)
    expect(memory.site("harbor-tax").aliases).to be_empty
  end

  it "tears down only the switched-off scope when publishing turns off, warning about dangling DNS" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    site_b = create_site(org_b, "lagoon-tax")
    company_site = create_site(org_a, "reef-bakery", company: company_a1, template: "employer_business")
    publish!(site_a)
    publish!(site_b)
    publish!(company_site, company: company_a1)
    TenantScope.with_website_org(org_a.id) do
      site_a.domains.create!(hostname: "www.harbor-tax.example.test", dns_status: "pending", ssl_status: "pending")
        .update!(dns_status: "verified", ssl_status: "active", verified_at: Time.current)
    end
    memory.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.#{base_domain}", hostname: "www.harbor-tax.example.test")
    expect(WebsiteHostRegistry.public_form_origin?("https://www.harbor-tax.example.test")).to be(true)

    # Company switch off: only the company's site goes down.
    expect do
      TenantScope.with_company(company_a1.id) do
        CompanyModuleSwitch.open.find_by!(company: company_a1, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY)
          .update!(turned_off_at: Time.current, turned_off_by: super_admin, off_reason: "Pausing the bakery site")
      end
    end.to have_enqueued_job(WebsiteTeardownJob).with(nil, company_a1.id, "company_publishing_off", super_admin.id)
    WebsiteTeardownJob.perform_now(nil, company_a1.id, "company_publishing_off", super_admin.id)
    expect(memory.site("reef-bakery")).to be_nil
    expect(memory.site("harbor-tax")).to be_present
    TenantScope.with_website_company(org_a.id, company_a1.id) { expect(company_site.reload.status).to eq("unpublished") }

    # Organization switch off through a plan downgrade.
    expect do
      TenantScope.as_system(reason: "Close the org publishing switch") do
        OrganizationModuleSwitch.open.find_by!(organization: org_a, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)
          .update!(turned_off_at: Time.current, turned_off_by: super_admin, off_reason: "plan_revoked: Website removed from plan")
      end
    end.to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "entitlement_revoked", super_admin.id)
    result = WebsiteTeardownJob.perform_now(org_a.id, nil, "entitlement_revoked", super_admin.id)
    expect(result).to have_attributes(status: :torn_down, removed_hostnames: [ "www.harbor-tax.example.test" ])

    expect(memory.site("harbor-tax")).to be_nil
    expect(memory.site("lagoon-tax")).to be_present
    expect(WebsiteHostRegistry.public_form_origin?("https://www.harbor-tax.example.test")).to be(false)
    expect(WebsiteHostRegistry.public_form_origin?("https://harbor-tax.sites.#{base_domain}")).to be(false)
    expect(WebsiteHostRegistry.public_form_origin?("https://lagoon-tax.sites.#{base_domain}")).to be(true)
    TenantScope.with_website_org(org_a.id) do
      expect(site_a.reload).to have_attributes(status: "unpublished", published_release_id: nil)
      expect(site_a.releases.order(:id).last.status).to eq("unpublished")
      expect(site_a.domains.first).to have_attributes(dns_status: "removed", ssl_status: "removed")
      expect(site_a.domains.first.dangling_dns_warning_at).to be_present
      expect(WebsiteAuditLog.where(event_category: "teardown", outcome: "success").pluck(:action))
        .to include("tenant_site#teardown", "tenant_site#unpublish")
    end
    TenantScope.with_website_org(org_b.id) do
      expect(TenantSite.find(site_b.id).status).to eq("published")
      expect(WebsiteAuditLog.where(event_category: "teardown").count).to eq(0)
    end
  end

  it "fails closed in every job when the isolated runtime isn't ready" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    release = TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) }
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")

    expect { WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil) }
      .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect { WebsiteTeardownService.teardown_site!(organization_id: org_a.id, company_id: nil, trigger: "org_publishing_off") }
      .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect { WebsiteTeardownService.teardown_domain!(organization_id: org_a.id, company_id: nil, tenant_domain_id: 1) }
      .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect { WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: 1, organization_id: org_a.id, company_id: nil) }
      .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect(memory.calls).to be_empty

    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_call_original
    TenantScope.with_website_org(org_a.id) do
      expect(release.reload.status).to eq("building")
      expect(WebsiteAuditLog.where(event_category: "system_scope").count).to eq(0)
    end
  end

  it "refuses to publish or deploy while the static host is unconfigured" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    release = TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) }

    WebsitePublisher.with_adapter(nil) do
      expect { TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) } }
        .to raise_error(WebsiteReleaseService::Refused) { |error| expect(error.code).to eq("website_publisher_unconfigured") }
      expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:failed)
    end
    TenantScope.with_website_org(org_a.id) do
      expect(release.reload.status).to eq("failed")
      expect(site_a.reload.status).to eq("draft")
      expect(WebsiteAuditLog.where(action: "tenant_site_release#deploy", outcome: "error").count).to eq(1)
    end
  end

  # A Memory host that runs a block in the middle of an upload or restore.
  class WebsitePublishingSpecInterruptedHost < WebsitePublisher::Memory
    attr_accessor :during_deploy, :during_restore

    def deploy(**)
      result = super
      during_deploy&.call
      result
    end

    def restore(**)
      result = super
      during_restore&.call
      result
    end
  end

  def close_org_switch!(reason = "Taking the site down")
    TenantScope.as_system(reason: "Close the org publishing switch") do
      OrganizationModuleSwitch.open.find_by!(organization: org_a, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)
        .update!(turned_off_at: Time.current, turned_off_by: super_admin, off_reason: reason)
    end
  end

  def reopen_org_switch!
    TenantScope.as_system(reason: "Reopen the org publishing switch") do
      OrganizationModuleSwitch.create!(organization: org_a, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current, checks: {})
    end
  end

  describe "teardown racing a publish" do
    let(:memory) { WebsitePublishingSpecInterruptedHost.new }

    it "never goes live after a teardown lands mid-upload, even if publishing comes back on" do
      enforce_as_runtime_role!
      site_a = create_site(org_a, "harbor-tax")
      release = TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) }
      memory.during_deploy = lambda do
        memory.during_deploy = nil
        close_org_switch!
        expect(WebsiteTeardownService.teardown_site!(organization_id: org_a.id, company_id: nil, trigger: "org_publishing_off").status).to eq(:torn_down)
        reopen_org_switch!
      end

      expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:superseded)
      expect(memory.site("harbor-tax")).to be_nil
      TenantScope.with_website_org(org_a.id) do
        # Never published, so it stays a draft; it never flips to published.
        expect(site_a.reload).to have_attributes(status: "draft", published_release_id: nil)
        expect(release.reload).to have_attributes(status: "unpublished", published_at: nil)
        expect(release.deploy_id).to start_with("mem-")
      end
      # Its deploy ID was recorded, but it never went live, so it can't be rolled back to (#1332).
      expect { WebsiteReleaseService.rollback!(organization_id: org_a.id, company_id: nil, release_id: release.id, actor: super_admin) }
        .to raise_error(WebsiteReleaseService::Refused) { |error| expect(error.code).to eq("website_release_not_restorable") }
    end

    it "takes a deploy down when publishing turns off mid-upload, retrying through WebsiteTeardownJob if the host fails" do
      enforce_as_runtime_role!
      site_a = create_site(org_a, "harbor-tax")
      release = TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) }
      memory.during_deploy = lambda do
        memory.during_deploy = nil
        close_org_switch!
        memory.fail_next!(:unpublish, WebsitePublisher::Transient.new("host busy"))
      end

      expect { expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:failed) }
        .to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "org_publishing_off", nil)
      expect(memory.site("harbor-tax")).to be_present # the host refused the first takedown
      TenantScope.with_website_org(org_a.id) do
        expect(site_a.reload.status).to eq("draft")
        expect(release.reload.status).to eq("failed")
      end

      WebsiteTeardownJob.perform_now(org_a.id, nil, "org_publishing_off", nil)
      expect(memory.site("harbor-tax")).to be_nil
      TenantScope.with_website_org(org_a.id) { expect(site_a.reload.status).not_to eq("published") }
    end

    it "takes a rollback back down when publishing turns off during the restore" do
      enforce_as_runtime_role!
      site_a = create_site(org_a, "harbor-tax")
      first = publish!(site_a)
      publish!(site_a)
      memory.during_restore = -> { close_org_switch! }

      expect { WebsiteReleaseService.rollback!(organization_id: org_a.id, company_id: nil, release_id: first.id, actor: super_admin) }
        .to raise_error(WebsiteReleaseService::Refused) { |error| expect(error.code).to eq("website_publishing_off") }
      expect(memory.site("harbor-tax")).to be_nil
      TenantScope.with_website_org(org_a.id) { expect(site_a.reload.published_release_id).not_to eq(first.id) }
    end
  end

  it "retries unpublishing a domain-only site after a host failure" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    hostname = "www.harbor-tax.example.test"
    TenantScope.with_website_org(org_a.id) do
      site_a.domains.create!(hostname: hostname, dns_status: "pending", ssl_status: "pending").update!(verified_at: Time.current)
    end
    memory.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.#{base_domain}", hostname: hostname)
    close_org_switch!
    memory.fail_next!(:unpublish, WebsitePublisher::Transient.new("host busy"))

    expect { WebsiteTeardownService.teardown_site!(organization_id: org_a.id, company_id: nil, trigger: "org_publishing_off") }
      .to raise_error(WebsitePublisher::Transient)
    expect(memory.site("harbor-tax")).to be_present
    TenantScope.with_website_org(org_a.id) { expect(site_a.domains.first.dns_status).to eq("removed") }

    expect(WebsiteTeardownService.teardown_site!(organization_id: org_a.id, company_id: nil, trigger: "org_publishing_off").status).to eq(:torn_down)
    expect(memory.site("harbor-tax")).to be_nil
    TenantScope.with_website_org(org_a.id) do
      expect(WebsiteAuditLog.where(action: "tenant_site#unpublish").order(:id).pluck(:outcome)).to eq(%w[error success])
    end
  end

  it "detaches expired routed claims and holds certificates while publishing is off" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    publish!(site_a)
    stale, waiting = TenantScope.with_website_org(org_a.id) do
      [ [ "old.harbor-tax.example.test", 7.days.from_now ], [ "new.harbor-tax.example.test", 10.days.from_now ] ].map do |hostname, expires|
        site_a.domains.create!(hostname: hostname, dns_status: "pending", ssl_status: "pending")
          .tap { |domain| domain.update!(verified_at: Time.current, claim_expires_at: expires) }
      end
    end
    memory.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.#{base_domain}", hostname: stale.hostname)
    memory.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.#{base_domain}", hostname: waiting.hostname)

    expect do
      TenantScope.with_website_org(org_a.id) { TenantDomain.expire_stale_claims!(site: site_a, now: 8.days.from_now) }
    end.to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "domain_removed", nil, stale.id)
    TenantScope.with_website_org(org_a.id) do
      expect(stale.reload).to have_attributes(dns_status: "expired")
      expect(stale.dangling_dns_warning_at).to be_present
      expect(waiting.reload.dns_status).to eq("pending")
    end
    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: stale.id, organization_id: org_a.id, company_id: nil)).to eq(:skipped)
    WebsiteTeardownJob.perform_now(org_a.id, nil, "domain_removed", nil, stale.id)
    expect(memory.site("harbor-tax").aliases).to eq([ waiting.hostname ])

    close_org_switch!
    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: waiting.id, organization_id: org_a.id, company_id: nil)).to eq(:publishing_off)
    TenantScope.with_website_org(org_a.id) { expect(waiting.reload.dns_status).to eq("pending") }
  end

  describe "late changes during a publish or teardown" do
    let(:memory) { WebsitePublishingSpecInterruptedHost.new }

    it "never takes a release live for an address that changed mid-upload" do
      enforce_as_runtime_role!
      site_a = create_site(org_a, "harbor-tax")
      release = TenantScope.with_website_org(org_a.id) { WebsiteReleaseService.request_publish!(site: site_a, actor: super_admin, portal_url: nil) }
      memory.during_deploy = lambda do
        memory.during_deploy = nil
        # Bypasses the model guard, as a direct write would.
        TenantScope.with_website_org(org_a.id) { TenantSite.where(id: site_a.id).update_all(site_host_label: "harbor-renamed") }
      end

      expect(WebsiteReleaseService.deploy!(release_id: release.id, organization_id: org_a.id, company_id: nil)).to eq(:superseded)
      expect(memory.site("harbor-tax")).to be_nil
      TenantScope.with_website_org(org_a.id) do
        expect(release.reload.status).to eq("failed")
        expect(site_a.reload).to have_attributes(status: "draft", published_release_id: nil)
      end
    end

    it "leaves the host alone when publishing came back on before a delayed teardown reached it" do
      enforce_as_runtime_role!
      site_a = create_site(org_a, "harbor-tax")
      publish!(site_a)
      close_org_switch!
      allow(WebsiteReleaseService).to receive(:publishing_on?).and_return(false, true)

      result = WebsiteTeardownService.teardown_site!(organization_id: org_a.id, company_id: nil, trigger: "org_publishing_off")
      expect(result.status).to eq(:torn_down)
      expect(memory.site("harbor-tax")).to be_present
      expect(memory.calls.map(&:first)).not_to include(:unpublish)
      TenantScope.with_website_org(org_a.id) do
        expect(WebsiteAuditLog.where(action: "tenant_site#unpublish").pluck(:reason)).to eq([ "Publishing was turned back on" ])
      end
    end
  end

  it "never overwrites a domain an admin removed while its certificate was being checked" do
    enforce_as_runtime_role!
    site_a = create_site(org_a, "harbor-tax")
    publish!(site_a)
    domain = TenantScope.with_website_org(org_a.id) do
      site_a.domains.create!(hostname: "www.harbor-tax.example.test", dns_status: "pending", ssl_status: "pending")
        .tap { |record| record.update!(verified_at: Time.current) }
    end
    memory.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.#{base_domain}", hostname: domain.hostname)
    allow(memory).to receive(:domain_ssl_status).and_wrap_original do |original, **args|
      TenantScope.with_website_org(org_a.id) { WebsiteDomainService.remove_domain!(site: site_a, domain: domain.reload, actor: super_admin) }
      original.call(**args)
    end

    expect(WebsiteDomainVerifier.poll_ssl!(tenant_domain_id: domain.id, organization_id: org_a.id, company_id: nil)).to eq(:skipped)
    TenantScope.with_website_org(org_a.id) { expect(domain.reload).to have_attributes(dns_status: "removed", ssl_status: "removed") }
    expect(WebsiteHostRegistry.resolve(domain.hostname)).to be_nil
  end
end
