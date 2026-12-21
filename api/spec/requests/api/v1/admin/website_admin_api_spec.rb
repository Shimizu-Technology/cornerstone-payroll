# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Website Admin APIs (Organization & Company)", type: :request do
  let!(:org_a) { create(:organization, name: "Alpha Accounting", slug: "alpha-#{SecureRandom.hex(3)}") }
  let!(:org_b) { create(:organization, name: "Beta Accounting", slug: "beta-#{SecureRandom.hex(3)}") }
  let!(:primary_a) { create(:company, organization: org_a, name: "Alpha Primary") }
  let!(:company_a1) { create(:company, organization: org_a, name: "Alpha Client One") }
  let!(:company_a2) { create(:company, organization: org_a, name: "Alpha Client Two") }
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

  let!(:org_admin_a) { create(:user, organization: org_a, company: primary_a, role: :org_admin, clerk_id: "user_org_admin_a_#{SecureRandom.hex(4)}") }
  let!(:plain_admin_a) { create(:user, organization: org_a, company: company_a1, role: :admin, clerk_id: "user_admin_a_#{SecureRandom.hex(4)}") }
  let!(:client_admin_a1) do
    create(:user, organization: org_a, company: company_a1, role: :client, client_access_level: "manager", clerk_id: "user_client_a1_#{SecureRandom.hex(4)}").tap do |user|
      CompanyAssignment.create!(user: user, company: company_a1)
    end
  end
  let!(:client_viewer_a1) do
    create(:user, organization: org_a, company: company_a1, role: :client, client_access_level: "viewer", clerk_id: "user_viewer_a1_#{SecureRandom.hex(4)}").tap do |user|
      CompanyAssignment.create!(user: user, company: company_a1)
    end
  end
  let!(:client_admin_a2) do
    create(:user, organization: org_a, company: company_a2, role: :client, client_access_level: "manager", clerk_id: "user_client_a2_#{SecureRandom.hex(4)}").tap do |user|
      CompanyAssignment.create!(user: user, company: company_a2)
    end
  end
  let!(:org_admin_b) do
    comp_b = create(:company, organization: org_b, name: "Beta Primary")
    create(:user, organization: org_b, company: comp_b, role: :org_admin, clerk_id: "user_org_admin_b_#{SecureRandom.hex(4)}")
  end

  before do
    org_a.update!(primary_company: primary_a)
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Grant org.website and company.website entitlements") do
      OrganizationEntitlement.create!(
        organization: org_a, effective_on: Date.current, version: 1,
        enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops],
        limits: { "custom_domain_limit" => 1 }, reason: "Org Website via Firm Ops"
      )
      OrganizationEntitlement.create!(
        organization: org_b, effective_on: Date.current, version: 1,
        enforcement_mode: "enforced", enabled_module_keys: [], reason: "No Org Website"
      )
      CompanyEntitlement.create!(
        company: company_a1, organization: org_a, effective_on: Date.current, version: 1,
        plan_key: "base", addon_module_keys: %w[company.website], payer_type: "client",
        enforcement_mode: "enforced", limits: { "custom_domain_limit" => 1 }, reason: "Company A1 Website"
      )
      CompanyEntitlement.create!(
        company: company_a2, organization: org_a, effective_on: Date.current, version: 1,
        plan_key: "base", addon_module_keys: [], payer_type: "client",
        enforcement_mode: "enforced", reason: "No Company A2 Website"
      )
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user, claims: {})
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }.merge(claims)
    verifier = instance_double(ClerkTokenVerifier, verify: payload)
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    { "Authorization" => "Bearer test-token" }
  end

  describe "fail-closed 503 when verify_isolated_runtime! fails" do
    it "returns 503 on both org and company website admin endpoints before authentication" do
      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "runtime role not ready")

      get "/api/v1/admin/organizations/#{org_a.id}/website"
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("code")).to eq("website_isolation_unavailable")

      get "/api/v1/admin/companies/#{company_a1.id}/website"
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("code")).to eq("website_isolation_unavailable")
    end
  end

  describe "Organization Website Admin API" do
    let(:base_path) { "/api/v1/admin/organizations/#{org_a.id}/website" }

    it "returns 204 and logs a failed object delete after removing the database record" do
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "sample-library" } }
      site_id = response.parsed_body.dig("site", "id")
      asset = TenantScope.with_website_org(org_a.id) do
        TenantSite.find(site_id).media_assets.create!(organization_id: org_a.id, kind: "photo", alt_text: "Sample",
          storage_key: "website-media/sample", content_type: "image/webp", byte_size: 5, sha256: "a" * 64)
      end
      storage = instance_double(R2StorageService)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:delete).and_raise(R2StorageService::UploadError)
      allow(PayrollTelemetry).to receive(:log)
      # Exercise the callback despite the transactional test wrapper.
      allow(ActiveRecord).to receive(:after_all_transactions_commit).and_yield
      delete "#{base_path}/media/#{asset.id}", headers: headers
      expect(response).to have_http_status(:no_content)
      TenantScope.with_website_org(org_a.id) { expect(TenantSiteMediaAsset.exists?(asset.id)).to be(false) }
      expect(PayrollTelemetry).to have_received(:log).with(:warn, "website_media_storage_delete_failed",
        hash_including(tenant_site_id: site_id, storage_key: asset.storage_key))
    end

    it "trims a favicon URL and removes a whitespace-only value without losing other SEO settings" do
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: {
        template_key: "employer_business", site_host_label: "seabird",
        seo_metadata: { favicon_url: " https://example.com/icon.png ", robots_index: false }
      } }
      expect(response).to have_http_status(:created), response.body
      get base_path, headers: headers
      expect(response.parsed_body.dig("site", "seo_metadata")).to eq("favicon_url" => "https://example.com/icon.png", "robots_index" => false)

      put base_path, headers: headers, as: :json, params: { site: { seo_metadata: { favicon_url: "   ", robots_index: false } } }
      expect(response).to have_http_status(:ok), response.body
      get base_path, headers: headers
      expect(response.parsed_body.dig("site", "seo_metadata")).to eq("robots_index" => false)
    end

    it "creates the employer training preset and checks template changes and SEO settings" do
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "seabird",
        branding: { layout_style: "training_and_tours" } } }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["pages"].pluck("title")).to contain_exactly("Home", "Team", "Programs", "Contact")
      put base_path, headers: headers, as: :json, params: { site: { template_key: "accounting_tax_firm" } }
      expect(response).to have_http_status(:unprocessable_content)
      domain = ("a" * 63 + ".") * 3 + "b" * 61
      put base_path, headers: headers, as: :json, params: { site: { seo_metadata: { analytics_provider: "plausible", analytics_id: domain } } }
      expect(response).to have_http_status(:ok)
      [ { analytics_provider: "plausible", analytics_id: domain + "b" }, { analytics_id: "example.com" }, { analytics_provider: "ga4" }, { analytics_provider: "custom", analytics_id: "example.com" },
        { analytics_provider: "ga4", analytics_id: "G-abc123" }, { analytics_provider: "plausible", analytics_id: "Example.com" },
        { analytics_provider: "cloudflare_web_analytics", analytics_id: "A" * 32 }, { schema_type: "Other" },
        { twitter_card: "custom" }, { favicon_media_asset_id: "1" }, { favicon_url: "http://example.com/icon" } ].each do |seo|
        put base_path, headers: headers, as: :json, params: { site: { seo_metadata: seo } }
        expect(response).to have_http_status(:unprocessable_content), seo.inspect
      end
    end

    it "protects media during a build but releases it when publishing fails before going live" do
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "sample-release" } }
      site_id = response.parsed_body.dig("site", "id")
      asset, release = TenantScope.with_website_org(org_a.id) do
        site = TenantSite.find(site_id)
        photo = site.media_assets.create!(organization_id: org_a.id, kind: "photo", alt_text: "Sample",
          storage_key: "website-media/sample", content_type: "image/webp", byte_size: 5, sha256: "a" * 64)
        [ photo, site.releases.create!(version_number: 1, status: "building", snapshot: { "media" => [ photo.manifest ] }) ]
      end
      path = "#{base_path}/media/#{asset.id}"
      delete path, headers: headers
      expect(response).to have_http_status(:conflict)
      TenantScope.with_website_org(org_a.id) { release.update!(status: "failed") }
      delete path, headers: headers
      expect(response).to have_http_status(:no_content)
    end

    it "uploads, previews, edits and protects referenced photos" do
      require "vips"
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "sample-library" } }
      path = "#{base_path}/media"
      file = Rack::Test::UploadedFile.new(StringIO.new(Vips::Image.black(20, 20).pngsave_buffer), "image/png", true, original_filename: "sample.png")
      post path, headers: headers, params: { file: file, kind: "photo", alt_text: "Sample" }
      expect(response).to have_http_status(:created), response.body
      id = response.parsed_body.dig("media", "id")
      get "#{path}/#{id}/content", headers: headers
      expect(response.media_type).to eq("image/webp")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      put base_path, headers: headers, as: :json, params: { site: { seo_metadata: { favicon_media_asset_id: id } } }
      expect(response).to have_http_status(:ok)
      delete "#{path}/#{id}", headers: headers
      expect(response).to have_http_status(:conflict)
      put base_path, headers: headers, as: :json, params: { site: { seo_metadata: {} } }
      patch "#{path}/#{id}", headers: headers, as: :json, params: { alt_text: "<script>" }
      expect(response).to have_http_status(:unprocessable_content)
      patch "#{path}/#{id}", headers: headers, as: :json, params: { caption: "Sample caption" }
      expect(response).to have_http_status(:ok)
      patch "#{base_path}/pages/home", headers: headers, as: :json, params: {
        page: { sections: [ { type: "hero", heading: "Welcome", media_asset_id: id } ] }
      }
      expect(response).to have_http_status(:ok), response.body
      get path, headers: headers
      expect(response.parsed_body.fetch("media").first).to include("usage_count" => 1, "caption" => "Sample caption")
      delete "#{path}/#{id}", headers: headers
      expect(response).to have_http_status(:conflict)
      patch "#{base_path}/pages/home", headers: headers, as: :json, params: { page: { sections: [] } }
      delete "#{path}/#{id}", headers: headers
      expect(response).to have_http_status(:no_content)
    end

    it "adds, renames, reorders and deletes only custom pages, counting hidden pages too" do
      headers = sign_in(org_admin_a)
      put base_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "harbor-finch" } }
      expect(response).to have_http_status(:created)
      %i[show_in_nav visible].each do |field|
        patch "#{base_path}/pages/home", headers: headers, as: :json, params: { page: { field => nil } }
        expect(response).to have_http_status(:unprocessable_content), response.body
      end
      7.times do |i|
        put "#{base_path}/pages/custom-#{i}", headers: headers, as: :json, params: {
          page: { title: "Course #{i}", slug: "course-#{i}", visible: false, position: i + 5 }
        }
        expect(response).to have_http_status(:created), response.body
      end
      put "#{base_path}/pages/extra", headers: headers, as: :json, params: { page: { title: "Extra", slug: "extra" } }
      expect(response).to have_http_status(:unprocessable_content)
      patch "#{base_path}/pages/custom-0", headers: headers, as: :json, params: {
        page: { title: "Jobs", slug: "jobs", position: 1, show_in_nav: false, visible: true }
      }
      expect(response.parsed_body.fetch("page")).to include("slug" => "jobs", "position" => 1, "show_in_nav" => false)
      patch "#{base_path}/pages/home", headers: headers, as: :json, params: { delete_page: true }
      expect(response).to have_http_status(:unprocessable_content)
      patch "#{base_path}/pages/custom-0", headers: headers, as: :json, params: { delete_page: true }
      expect(response).to have_http_status(:no_content)
      get base_path, headers: headers
      expect(response.parsed_body["pages"].size).to eq(11)
      TenantScope.with_website_org(org_a.id) do
        expect(WebsiteAuditLog.where(action: "tenant_site_page#delete")).to exist
      end
    end

    it "returns the configured platform domain so the site address can be previewed before the site exists" do
      headers = sign_in(org_admin_a)
      previous = ENV.fetch("TENANT_SITES_BASE_DOMAIN", nil)

      ENV["TENANT_SITES_BASE_DOMAIN"] = "Sites-Platform.Example.Test."
      get base_path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("site" => nil, "sites_base_domain" => "sites-platform.example.test")

      ENV.delete("TENANT_SITES_BASE_DOMAIN")
      get "/api/v1/admin/companies/#{company_a1.id}/website", headers: sign_in(client_admin_a1)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("scope" => "company", "sites_base_domain" => nil)
    ensure
      previous.nil? ? ENV.delete("TENANT_SITES_BASE_DOMAIN") : ENV["TENANT_SITES_BASE_DOMAIN"] = previous
    end

    it "lets org_admin manage site, pages, domains, releases, and submissions while enforcing schema, limits, and host lock" do
      headers = sign_in(org_admin_a)

      get base_path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to include("scope" => "organization", "site" => nil, "custom_domain_limit" => 1)

      # Upsert creates org site and seeds structured default pages.
      put base_path, headers: headers, as: :json, params: {
        site: {
          template_key: "accounting_tax_firm",
          site_host_label: "alpha-firm-site",
          branding: { display_name: "Alpha Accounting", primary_color: "#1a365d" },
          seo_metadata: { default_description: "Guam tax and accounting services." }
        }
      }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("site", "site_host_label")).to eq("alpha-firm-site")
      expect(response.parsed_body.fetch("pages").size).to eq(5)

      # Rejects raw HTML / <script> in page sections.
      put "#{base_path}/pages/home", headers: headers, as: :json, params: {
        page: {
          title: "Home",
          slug: "/",
          sections: [ { id: "bad", type: "hero", heading: "<script>alert(1)</script>" } ]
        }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join(" ")).to match(/raw HTML or script/)

      # Accepts clean structured page update.
      put "#{base_path}/pages/home", headers: headers, as: :json, params: {
        page: {
          title: "Alpha Accounting Home",
          slug: "/",
          sections: [ { id: "hero-main", type: "hero", heading: "Trusted Tax Preparation", cta_url: "/contact" } ]
        }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("page", "title")).to eq("Alpha Accounting Home")

      # Custom domain claim + limit enforcement.
      post "#{base_path}/domains", headers: headers, as: :json, params: { hostname: "alpha-accounting.example.test" }
      expect(response).to have_http_status(:created)
      domain_id = response.parsed_body.dig("domain", "id")

      post "#{base_path}/domains", headers: headers, as: :json, params: { hostname: "alpha-second.example.test" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("custom_domain_limit_exceeded")

      delete "#{base_path}/domains/#{domain_id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("domain", "dns_status")).to eq("removed")

      # Releases & Submissions inbox + status update + purge.
      site_id = response.parsed_body # reload site in scope
      expect(site_id).to be_present
      submission_id = TenantScope.with_website_org(org_a.id) do
        site = TenantSite.org_scoped.for_organization(org_a.id).first!
        site.releases.create!(version_number: 1, status: "live", snapshot: { "pages" => 5 })
        site.update!(status: "published", first_published_at: Time.current)
        site.form_submissions.create!(
          form_kind: "contact",
          submitter_name: "Prospective Client",
          submitter_email: "prospect@example.test",
          payload: { "message" => "Need tax help" }
        ).id
      end

      # site_host_label is now immutable after publish.
      patch base_path, headers: headers, as: :json, params: { site: { site_host_label: "alpha-renamed" } }
      expect(response).to have_http_status(:unprocessable_content)

      get "#{base_path}/releases", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("releases").size).to eq(1)

      get "#{base_path}/submissions", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("submissions").first).to include("id" => submission_id, "status" => "new")

      patch "#{base_path}/submissions/#{submission_id}", headers: headers, as: :json, params: { status: "in_progress" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("submission", "status")).to eq("in_progress")

      post "#{base_path}/submissions/#{submission_id}/purge", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("submission", "submitter_email")).to be_nil
      expect(response.parsed_body.dig("submission", "purged_at")).to be_present

      # Audit entries landed in website_audit_logs (not empty).
      TenantScope.with_website_org(org_a.id) do
        expect(WebsiteAuditLog.where(organization_id: org_a.id).pluck(:action)).to include(
          "tenant_site#create", "tenant_site_page#update", "tenant_domain#create", "tenant_domain#remove",
          "website_form_submission#update_status", "website_form_submission#purge"
        )
      end
    end

    it "refuses plain admin, company client admin, cross-org org_admin, unentitled org, and View-As" do
      [ plain_admin_a, client_admin_a1, org_admin_b ].each do |unauthorized|
        get base_path, headers: sign_in(unauthorized)
        expect(response).to have_http_status(:forbidden), "expected 403 for #{unauthorized.role}"
      end

      # Enforced org without org.website entitlement gets 403 module_not_entitled.
      get "/api/v1/admin/organizations/#{org_b.id}/website", headers: sign_in(org_admin_b)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("module_not_entitled")

      # View-As header refused.
      get base_path, headers: sign_in(org_admin_a).merge(ViewAsGrant::HEADER => "grant-token")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("website_view_as_prohibited")
    end
  end

  describe "Company Website Admin API" do
    let(:company_a1_path) { "/api/v1/admin/companies/#{company_a1.id}/website" }
    let(:company_a2_path) { "/api/v1/admin/companies/#{company_a2.id}/website" }

    it "lets authorized company client admin manage only their own company site and isolates them from org and other companies" do
      # Seed org site & submission that client_admin_a1 must NEVER see.
      TenantScope.with_website_org(org_a.id) do
        org_site = TenantSite.create!(organization: org_a, site_host_label: "firm-private", template_key: "accounting_tax_firm")
        org_site.form_submissions.create!(form_kind: "contact", submitter_name: "Firm Secret Lead", submitter_email: "secret@example.test")
      end

      headers = sign_in(client_admin_a1)
      put company_a1_path, headers: headers, as: :json, params: {
        site: { template_key: "employer_business", site_host_label: "client-one-biz" }
      }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("site", "company_id")).to eq(company_a1.id)

      path = "#{company_a1_path}/pages/openings"
      put path, headers: headers, as: :json, params: { page: { title: "Jobs", slug: "api" } }
      expect(response).to have_http_status(:unprocessable_content)
      put path, headers: headers, as: :json, params: { page: { title: "Jobs", slug: "join-us" } }
      expect(response).to have_http_status(:created)
      patch path, headers: headers, as: :json, params: {
        page: { sections: [ { type: "jobs_list", items: [ { title: "Trainer", summary: "<script>bad()</script>" } ] } ] }
      }
      expect(response).to have_http_status(:unprocessable_content)
      patch "#{company_a2_path}/pages/openings", headers: headers, as: :json, params: { delete_page: true }
      expect(response).to have_http_status(:forbidden)

      post "#{company_a1_path}/domains", headers: headers, as: :json, params: { hostname: "client-one-biz.example.test" }
      expect(response).to have_http_status(:created)

      # Company A1 client admin sees ZERO org submissions.
      get "#{company_a1_path}/submissions", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("submissions")).to be_empty

      # Company A1 client admin CANNOT access Company A2 or Org A website.
      get company_a2_path, headers: headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/organizations/#{org_a.id}/website", headers: headers
      expect(response).to have_http_status(:forbidden)

      # Client viewer can read but cannot mutate.
      viewer_headers = sign_in(client_viewer_a1)
      get company_a1_path, headers: viewer_headers
      expect(response).to have_http_status(:ok)
      patch path, headers: viewer_headers, as: :json, params: { delete_page: true }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_view_only")
      patch company_a1_path, headers: viewer_headers, as: :json, params: { site: { branding: { display_name: "Blocked" } } }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_view_only")

      # Enforced company without company.website entitlement gets 403 module_not_entitled.
      get company_a2_path, headers: sign_in(client_admin_a2)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("module_not_entitled")

      # Practice copy is strictly refused.
      get "/api/v1/admin/companies/#{practice_a.id}/website", headers: sign_in(org_admin_a)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("practice_copy_website_prohibited")
    end
  end
end
