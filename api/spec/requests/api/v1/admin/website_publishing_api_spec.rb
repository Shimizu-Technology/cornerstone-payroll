# frozen_string_literal: true

require "rails_helper"

# p3.08 (#989): Website admin publish, rollback, custom-domain verification,
# and teardown warnings, with every refusal audited and admin scoping intact.
RSpec.describe "Website publishing admin API", type: :request do
  include ActiveJob::TestHelper

  let(:base_domain) { "sites-platform.example.test" }
  let(:memory) { WebsitePublisher::Memory.new }
  let!(:org_a) { create(:organization, name: "Alpha Accounting", slug: "alpha-#{SecureRandom.hex(3)}", portal_host_label: "alpha-#{SecureRandom.hex(2)}") }
  let!(:org_b) { create(:organization, name: "Beta Accounting", slug: "beta-#{SecureRandom.hex(3)}") }
  let!(:primary_a) { create(:company, organization: org_a, name: "Alpha Primary") }
  let!(:company_a1) { create(:company, organization: org_a, name: "Alpha Client One") }
  let!(:company_a2) { create(:company, organization: org_a, name: "Alpha Client Two") }
  let!(:org_admin_a) { create(:user, organization: org_a, company: primary_a, role: :org_admin, clerk_id: "user_org_admin_a_#{SecureRandom.hex(4)}") }
  let!(:client_admin_a1) do
    create(:user, organization: org_a, company: company_a1, role: :client, client_access_level: "manager", clerk_id: "user_client_a1_#{SecureRandom.hex(4)}").tap do |user|
      CompanyAssignment.create!(user: user, company: company_a1)
    end
  end
  let!(:client_admin_a2) do
    create(:user, organization: org_a, company: company_a2, role: :client, client_access_level: "manager", clerk_id: "user_client_a2_#{SecureRandom.hex(4)}").tap do |user|
      CompanyAssignment.create!(user: user, company: company_a2)
    end
  end
  let!(:org_admin_b) do
    create(:user, organization: org_b, company: create(:company, organization: org_b, name: "Beta Primary"), role: :org_admin,
      clerk_id: "user_org_admin_b_#{SecureRandom.hex(4)}")
  end
  let(:org_path) { "/api/v1/admin/organizations/#{org_a.id}/website" }
  let(:company_path) { "/api/v1/admin/companies/#{company_a1.id}/website" }

  around do |example|
    keys = %w[TENANT_SITES_BASE_DOMAIN TAX_PORTAL_BASE_DOMAIN WEBSITE_PUBLIC_API_ORIGIN WEBSITE_PUBLISHER]
    previous = keys.index_with { |key| ENV.fetch(key, nil) }
    ENV["TENANT_SITES_BASE_DOMAIN"] = base_domain
    ENV["TAX_PORTAL_BASE_DOMAIN"] = "portal-platform.example.test"
    ENV["WEBSITE_PUBLIC_API_ORIGIN"] = "https://forms-api.example.test"
    ENV.delete("WEBSITE_PUBLISHER")
    WebsitePublisher.with_adapter(memory) { example.run }
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    org_a.update!(primary_company: primary_a)
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Grant Website entitlements") do
      OrganizationEntitlement.create!(organization: org_a, effective_on: Date.current, version: 1, enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops], limits: { "custom_domain_limit" => 1 }, reason: "Org Website via Firm Ops")
      CompanyEntitlement.create!(company: company_a1, organization: org_a, effective_on: Date.current, version: 1, plan_key: "base",
        addon_module_keys: %w[company.website], payer_type: "client", enforcement_mode: "enforced", reason: "Company Website")
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user, impersonated: false)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    payload["act"] = { "sub" => "user_support" } if impersonated
    allow(ClerkTokenVerifier).to receive(:new).and_return(instance_double(ClerkTokenVerifier, verify: payload))
    { "Authorization" => "Bearer test-token" }
  end

  def turn_on_org_publishing!
    TenantScope.as_system(reason: "Turn on org Website publishing") do
      OrganizationModuleSwitch.create!(organization: org_a, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current, checks: {})
    end
  end

  def create_site!(path, headers, label)
    put path, headers: headers, as: :json, params: { site: { template_key: "accounting_tax_firm", site_host_label: label,
                                                             branding: { display_name: "Alpha Accounting", contact_phone: "671-555-0100" } } }
    expect(response).to have_http_status(:created), response.body
  end

  def audit_rows(action)
    TenantScope.with_website_org(org_a.id) { WebsiteAuditLog.where(action: action).order(:id).pluck(:outcome, :reason) }
  end

  it "publishes a firm site in the background, reports it live, and rolls back in one click" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")

    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("website_publishing_off")
    expect(audit_rows("tenant_site_release#publish")).to eq([ %w[denied website_publishing_off] ])

    turn_on_org_publishing!
    get "#{org_path}/publishing", headers: headers
    expect(response.parsed_body).to include("publishing_on" => true, "publisher_configured" => true, "site_status" => "draft",
      "default_host" => "alpha-firm-site.sites.#{base_domain}",
      "portal_redirect_url" => "https://#{org_a.portal_host_label}.portal.portal-platform.example.test")
    expect(response.parsed_body.fetch("readiness_checks").map { |check| check["status"] }.uniq).to eq([ "passed" ])

    expect do
      post "#{org_path}/publish", headers: headers, as: :json, params: { notes: "Launch", redirects: [ { from: "/old-contact", to: "/contact" } ] }
    end.to have_enqueued_job(WebsitePublishJob)
    expect(response).to have_http_status(:accepted), response.body
    first_id = response.parsed_body.dig("release", "id")
    expect(response.parsed_body.fetch("release")).to include("status" => "building", "version_number" => 1)

    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("website_publish_in_progress")

    perform_enqueued_jobs(only: WebsitePublishJob)
    expect(memory.live_files("alpha-firm-site").fetch("/_redirects")).to include("/old-contact /contact 301")

    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:accepted)
    perform_enqueued_jobs(only: WebsitePublishJob)
    # Redirect rules carry forward when a publish doesn't send new ones.
    expect(memory.live_files("alpha-firm-site").fetch("/_redirects")).to include("/old-contact /contact 301")

    get "#{org_path}/releases", headers: headers
    releases = response.parsed_body.fetch("releases")
    expect(releases.map { |release| release.slice("version_number", "current", "rollback_eligible") })
      .to eq([ { "version_number" => 2, "current" => true, "rollback_eligible" => false },
               { "version_number" => 1, "current" => false, "rollback_eligible" => true } ])
    expect(releases.first.fetch("content_sha256")).to match(/\A\h{64}\z/)

    post "#{org_path}/releases/#{first_id}/rollback", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("site", "published_release_id")).to eq(first_id)
    expect(response.parsed_body.dig("release", "current")).to be(true)

    post "#{org_path}/releases/#{first_id}/rollback", headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(audit_rows("tenant_site_release#rollback").map(&:first)).to eq(%w[success denied])
  end

  it "carries forward the live release's redirects, not a rolled-back release's, and never strands a release it couldn't queue" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")
    turn_on_org_publishing!

    publish = lambda do |params = {}|
      post "#{org_path}/publish", headers: headers, as: :json, params: params
      expect(response).to have_http_status(:accepted), response.body
      perform_enqueued_jobs(only: WebsitePublishJob)
      response.parsed_body.dig("release", "id")
    end
    first_id = publish.call(redirects: [ { from: "/kept", to: "/contact" } ])
    publish.call(redirects: [ { from: "/dropped", to: "/contact" } ])
    post "#{org_path}/releases/#{first_id}/rollback", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    publish.call
    redirects = memory.live_files("alpha-firm-site").fetch("/_redirects")
    expect(redirects).to include("/kept /contact 301")
    expect(redirects).not_to include("/dropped")

    allow(WebsitePublishJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "queue down")
    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("website_publish_queue_unavailable")
    TenantScope.with_website_org(org_a.id) { expect(TenantSiteRelease.where(status: "building").count).to eq(0) }
    expect(audit_rows("tenant_site_release#publish").last).to eq(%w[error website_publish_queue_unavailable])
  end

  describe "one deploy attempt per publish (#1332)" do
    let(:headers) { sign_in(org_admin_a) }

    before do
      create_site!(org_path, headers, "alpha-firm-site")
      turn_on_org_publishing!
    end

    def queue_publish!
      post "#{org_path}/publish", headers: headers, as: :json
      expect(response).to have_http_status(:accepted), response.body
      response.parsed_body.dig("release", "id")
    end

    def release_row(id)
      TenantScope.with_website_org(org_a.id) { TenantSiteRelease.find(id) }
    end

    it "marks a slow deploy failed with its ID, never retries or redeploys it, and publishes again only when asked" do
      allow(memory).to receive(:deploy) do |on_created:, **|
        on_created.call("dep-slow-1")
        raise WebsitePublisher::DeployUnconfirmed.new("dep-slow-1", "still not ready after 30 status checks, last state: processing")
      end
      first_id = queue_publish!
      perform_enqueued_jobs(only: WebsitePublishJob)

      expect(memory).to have_received(:deploy).once
      expect(enqueued_jobs).to be_empty
      expect(release_row(first_id)).to have_attributes(status: "failed", deploy_id: "dep-slow-1")
      expect(release_row(first_id).notes).to include("accepted deploy dep-slow-1", "before publishing again")
      expect(audit_rows("tenant_site_release#deploy").last).to eq([ "error", release_row(first_id).notes.delete_prefix("Publish failed: ") ])

      # A redelivered or repeated job for the failed release does nothing.
      WebsitePublishJob.perform_now(first_id, org_a.id, nil, org_admin_a.id)
      expect(memory).to have_received(:deploy).once

      get "#{org_path}/releases", headers: headers
      expect(response.parsed_body.fetch("releases").first).to include("status" => "failed", "deploy_id" => "dep-slow-1", "rollback_eligible" => false)

      allow(memory).to receive(:deploy).and_call_original
      second_id = queue_publish!
      post "#{org_path}/publish", headers: headers, as: :json
      expect(response.parsed_body.fetch("code")).to eq("website_publish_in_progress")
      perform_enqueued_jobs(only: WebsitePublishJob)
      expect(release_row(second_id).status).to eq("live")
      expect(memory).to have_received(:deploy).twice
    end

    it "fails at once with the reason when writes are paused, without touching the host" do
      release_id = queue_publish!
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)
      allow(memory).to receive(:deploy).and_call_original
      perform_enqueued_jobs(only: WebsitePublishJob)

      expect(memory).not_to have_received(:deploy)
      expect(enqueued_jobs).to be_empty
      expect(release_row(release_id).status).to eq("failed")
      expect(release_row(release_id).notes).to include("Writes were paused for maintenance, so nothing was sent to the static host")
    end

    it "fails at once, and isn't retried, when the host is busy before accepting a deploy" do
      release_id = queue_publish!
      memory.fail_next!(:deploy, WebsitePublisher::Transient.new("The static host is busy (HTTP 503)"))
      perform_enqueued_jobs(only: WebsitePublishJob)

      expect(enqueued_jobs).to be_empty
      expect(memory.calls.count { |operation, _| operation == :deploy }).to eq(1)
      expect(release_row(release_id)).to have_attributes(status: "failed", deploy_id: nil)
      expect(release_row(release_id).notes).to eq("Publish failed: The static host is busy (HTTP 503)")
    end

    it "never starts a second deploy for a release whose deploy already started" do
      release_id = queue_publish!
      allow(memory).to receive(:deploy).and_wrap_original do |original, on_created:, **args|
        original.call(**args, on_created: lambda { |deploy_id|
          on_created.call(deploy_id)
          WebsitePublishJob.perform_now(release_id, org_a.id, nil, org_admin_a.id)
        })
      end
      perform_enqueued_jobs(only: WebsitePublishJob)

      expect(memory).to have_received(:deploy).once
      expect(release_row(release_id).status).to eq("live")
    end

    it "lets only one of two runs that both passed the duplicate check reach the host (the claim)" do
      release_id = queue_publish!
      nested = nil
      allow(WebsiteStaticBundle).to receive(:build).and_wrap_original do |original, *args|
        bundle = original.call(*args)
        if nested.nil?
          nested = :running
          # A second run for the same release, before the first has claimed it or called the host.
          nested = WebsiteReleaseService.deploy!(release_id: release_id, organization_id: org_a.id, company_id: nil)
        end
        bundle
      end
      allow(memory).to receive(:deploy).and_call_original

      outer = WebsiteReleaseService.deploy!(release_id: release_id, organization_id: org_a.id, company_id: nil)
      expect([ nested, outer ]).to eq(%i[live skipped])
      expect(memory).to have_received(:deploy).once
      expect(release_row(release_id).status).to eq("live")
    end

    it "skips a second run that starts while the first holds its claim inside the host call, before the host accepts" do
      release_id = queue_publish!
      second = nil
      allow(memory).to receive(:deploy).and_wrap_original do |original, **args|
        expect(release_row(release_id)).to have_attributes(status: "building")
        expect(release_row(release_id).deploy_id).to start_with(WebsiteReleaseService::DEPLOY_CLAIM_PREFIX)
        second = WebsiteReleaseService.deploy!(release_id: release_id, organization_id: org_a.id, company_id: nil)
        original.call(**args)
      end

      expect(WebsiteReleaseService.deploy!(release_id: release_id, organization_id: org_a.id, company_id: nil)).to eq(:live)
      expect(second).to eq(:skipped)
      expect(memory).to have_received(:deploy).once
      expect(release_row(release_id).status).to eq("live")
      expect(release_row(release_id).deploy_id).to start_with("mem-")
    end

    it "leaves no claim on a release an unexpected error stopped mid-deploy" do
      release_id = queue_publish!
      allow(memory).to receive(:deploy).and_raise(ArgumentError, "adapter bug")

      expect { WebsitePublishJob.perform_now(release_id, org_a.id, nil, org_admin_a.id) }.to raise_error(ArgumentError)
      expect(release_row(release_id)).to have_attributes(status: "failed", deploy_id: nil)
    end

    it "drops a second queued job for the same release while one runs" do
      job = WebsitePublishJob.new(41, org_a.id, nil, org_admin_a.id)
      expect(job.concurrency_key).to eq("WebsitePublishJob/website-publish:41")
      expect(WebsitePublishJob.concurrency_limit).to eq(1)
      expect(WebsitePublishJob.concurrency_on_conflict).to eq(:discard)
      expect(WebsitePublishJob.concurrency_duration).to be > Integer(WebsitePublisher::Netlify::DEPLOY_POLL_BUDGET).seconds
    end

    it "never offers a rollback to a release whose deploy was interrupted before it went live" do
      release_id = queue_publish!
      allow(memory).to receive(:deploy).and_wrap_original do |original, **args|
        deploy = original.call(**args)
        # What a teardown does to a release still uploading.
        WebsiteReleaseService.in_system_scope(release_id, { organization_id: org_a.id, company_id: nil }, "Spec teardown mid-upload") do |release, _site|
          release.update!(status: "unpublished")
        end
        deploy
      end
      perform_enqueued_jobs(only: WebsitePublishJob)
      expect(release_row(release_id)).to have_attributes(status: "unpublished", published_at: nil)
      expect(release_row(release_id).deploy_id).to start_with("mem-")

      get "#{org_path}/releases", headers: headers
      expect(response.parsed_body.fetch("releases").first).to include("id" => release_id, "rollback_eligible" => false)
      post "#{org_path}/releases/#{release_id}/rollback", headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("website_release_not_restorable")
    end

    it "keeps the whole failure reason after a full-length note" do
      post "#{org_path}/publish", headers: headers, as: :json, params: { notes: "n" * WebsiteReleaseService::NOTES_MAX }
      expect(response).to have_http_status(:accepted), response.body
      release_id = response.parsed_body.dig("release", "id")
      memory.fail_next!(:deploy, WebsitePublisher::DeployFailed.new("The static host refused the request (HTTP 422)"))
      perform_enqueued_jobs(only: WebsitePublishJob)

      notes = release_row(release_id).notes
      expect(notes.length).to be <= WebsiteReleaseService::NOTES_MAX
      expect(notes).to start_with("nnn").and end_with("\n\nPublish failed: The static host refused the request (HTTP 422)")
    end

    it "keeps the deploy ID on the failed release even when recording it early failed, and never shows the claim" do
      release_id = queue_publish!
      allow(WebsiteReleaseService).to receive(:record_deploy_started!).and_return(nil)
      allow(memory).to receive(:deploy) do |on_created:, **|
        on_created.call("dep-unrecorded-2")
        get "#{org_path}/publishing", headers: headers
        expect(response.parsed_body.dig("building_release", "deploy_id")).to be_nil
        expect(release_row(release_id).deploy_id).to start_with(WebsiteReleaseService::DEPLOY_CLAIM_PREFIX)
        raise WebsitePublisher::DeployUnconfirmed.new("dep-unrecorded-2", "The static host is busy (HTTP 503)")
      end
      perform_enqueued_jobs(only: WebsitePublishJob)

      expect(release_row(release_id)).to have_attributes(status: "failed", deploy_id: "dep-unrecorded-2")
    end

    it "clears the claim when the host refused before any deploy existed" do
      release_id = queue_publish!
      memory.fail_next!(:deploy, WebsitePublisher::DeployFailed.new("The static host wouldn't create the site; that name may already be taken"))
      perform_enqueued_jobs(only: WebsitePublishJob)
      expect(release_row(release_id)).to have_attributes(status: "failed", deploy_id: nil)
    end

    it "marks the release failed and surfaces an unexpected error without retrying it" do
      release_id = queue_publish!
      allow(WebsiteReleaseService).to receive(:deploy!).and_raise(ArgumentError, "boom")

      expect { WebsitePublishJob.perform_now(release_id, org_a.id, nil, org_admin_a.id) }.to raise_error(ArgumentError)
      expect(WebsitePublishJob.rescue_handlers).to be_empty # no retry_on or discard_on
      expect(enqueued_jobs.count { |job| job["job_class"] == "WebsitePublishJob" }).to eq(1) # only the original queued run
      expect(release_row(release_id).notes).to eq("Publish failed: The publish stopped unexpectedly (ArgumentError). Check the static host before publishing again")
    end
  end

  it "refuses to change the site address while a publish is building" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")
    turn_on_org_publishing!
    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:accepted)

    put org_path, headers: headers, as: :json, params: { site: { site_host_label: "alpha-renamed" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors").join).to include("while a publish is in progress")
  end

  it "keeps cleanup state when the host fails partway through attaching a domain" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")
    turn_on_org_publishing!
    post "#{org_path}/domains", headers: headers, as: :json, params: { hostname: "www.alpha-firm.example.test" }
    domain = response.parsed_body.fetch("domain")
    resolver = instance_double(WebsiteDomainVerifier::Resolver, txt_records: [ domain.fetch("verification_token") ], cname_target: nil)
    allow(WebsiteDomainVerifier::Resolver).to receive(:new).and_return(resolver)

    memory.fail_next!(:attach_domain, WebsitePublisher::Transient.new("ssl provisioning timed out"))
    post "#{org_path}/domains/#{domain['id']}/verify", headers: headers, as: :json
    expect(response).to have_http_status(:bad_gateway)
    expect(response.parsed_body.fetch("error")).to include("didn't finish connecting this domain")
    expect(response.parsed_body.fetch("error")).not_to include("Nothing changed")

    get "#{org_path}/domains/#{domain['id']}", headers: headers
    expect(response.parsed_body.dig("domain", "ownership_proven")).to be(true)
    expect { delete "#{org_path}/domains/#{domain['id']}", headers: headers }
      .to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "domain_removed", org_admin_a.id, domain.fetch("id"))
  end

  it "refuses cleanly and audits when the host is unconfigured, unreachable, or writes are paused" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")
    turn_on_org_publishing!

    WebsitePublisher.with_adapter(nil) do
      post "#{org_path}/publish", headers: headers, as: :json
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("code")).to eq("website_publisher_unconfigured")
    end
    expect(audit_rows("tenant_site_release#publish")).to eq([ %w[denied website_publisher_unconfigured] ])

    post "#{org_path}/publish", headers: headers, as: :json
    perform_enqueued_jobs(only: WebsitePublishJob)
    post "#{org_path}/publish", headers: headers, as: :json
    perform_enqueued_jobs(only: WebsitePublishJob)
    first_id = TenantScope.with_website_org(org_a.id) { TenantSiteRelease.order(:version_number).first.id }
    memory.fail_next!(:restore, WebsitePublisher::Transient.new("busy"))
    post "#{org_path}/releases/#{first_id}/rollback", headers: headers, as: :json
    expect(response).to have_http_status(:bad_gateway)
    expect(response.parsed_body.fetch("code")).to eq("website_host_unavailable")
    expect(audit_rows("tenant_site_release#rollback").map(&:first)).to eq([ "error" ])

    allow(WriteMaintenance).to receive(:enabled?).and_return(true)
    post "#{org_path}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("write_maintenance")
  end

  describe "website_editor isolation" do
    let(:editor) { create(:user, organization: org_a, company: company_a1, role: :website_editor, clerk_id: "user_editor_#{SecureRandom.hex(4)}") }
    let(:headers) { sign_in(editor) }

    before do
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      CompanyAssignment.create!(user: editor, company: company_a1)
    end

    it "requires a separate assigned login and refuses promotion" do
      admin_headers = sign_in(org_admin_a)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:create_clerk_invitation).and_return(success: true)
      input = { role: "website_editor", email: "studio@example.test", name: "Studio Editor" }
      post "/api/v1/admin/users", headers: admin_headers, as: :json, params: { user: input }
      expect(response).to have_http_status(:unprocessable_content)
      post "/api/v1/admin/users", headers: admin_headers, as: :json, params: { user: input.merge(company_ids: [ company_a1.id ]) }
      expect(response).to have_http_status(:created), response.body
      login = User.find(response.parsed_body.dig("data", "id"))
      expect(login.website_company_ids).to eq([ company_a1.id ])
      patch "/api/v1/admin/users/#{login.id}", headers: admin_headers, as: :json, params: { user: { role: "manager" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(login.reload).to be_website_editor
    end

    it "refuses employee links, workspace discovery and invite claims" do
      %w[links workspaces].each do |path|
        get "/api/v1/employee/#{path}", headers: headers
        expect(response).to have_http_status(:forbidden), path
      end
      expect_any_instance_of(EmployeeLinks::Claim).not_to receive(:clerk_identity)
      expect(EmployeeLinks::Claim.call(user: editor, token: nil, code: nil, date_of_birth: nil, ssn_last4: nil)).to be_nil
    end

    it "hides Website assignments during Clerk impersonation" do
      get "/api/v1/auth/me", headers: sign_in(editor, impersonated: true)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("roles")).not_to have_key("website_editor")
      expect(response.parsed_body.fetch("user").keys & %w[website_company_ids website_companies]).to be_empty
    end

    it "exposes only assigned website access, never payroll company context" do
      TenantScope.with_company(company_a2.id) do
        CompanyEntitlement.create!(company: company_a2, organization: org_a, effective_on: Date.current, version: 1, plan_key: "base",
          addon_module_keys: [], payer_type: "client", enforcement_mode: "enforced", reason: "No Website module")
      end
      CompanyAssignment.create!(user: editor, company: company_a2)
      get "/api/v1/auth/me", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("roles")).to include("website_editor" => true, "staff" => false, "client" => false)
      expect(response.parsed_body.dig("user", "website_companies")).to eq([ { "id" => company_a1.id, "name" => company_a1.name } ])
      expect(response.parsed_body.fetch("user")).to include("website_company_ids" => [ company_a1.id ], "company_id" => nil,
        "capabilities" => [], "assigned_company_ids" => [])
      expect(response.parsed_body.fetch("features")).to be_nil
      get "/api/v1/admin/companies/#{company_a2.id}/website", headers: headers
      expect(response).to have_http_status(:forbidden)
    end

    it "denies other sites, employees, payroll, client, time, tax and user management" do
      paths = %w[admin/employees admin/pay_periods admin/payroll_history client/pay_periods supervisor/today tax_practice/clients admin/users]
      [ org_path, "/api/v1/admin/companies/#{company_a2.id}/website", *paths.map { |path| "/api/v1/#{path}" } ].each do |path|
        get path, headers: headers.merge("X-Company-Id" => company_a1.id.to_s)
        expect(response).to have_http_status(:forbidden), "#{path}: #{response.status}"
      end
    end

    it "manages a standalone roster and publishes its protected headshot" do
      require "vips"
      TenantScope.with_company(company_a1.id) do
        CompanyModuleSwitch.create!(company: company_a1, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current, turned_on_by: org_admin_a)
      end
      put company_path, headers: headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "studio-team",
        notification_settings: { include_details_in_email: true } } }
      expect(response).to have_http_status(:created), response.body
      get company_path, headers: headers
      expect(response.parsed_body.dig("site", "notification_settings", "include_details_in_email")).to be(true)
      put company_path, headers: headers, as: :json, params: { site: { template_key: "accounting_tax_firm" } }
      expect(response).to have_http_status(:unprocessable_content)
      get "#{company_path}/submissions", headers: headers
      expect(response).to have_http_status(:ok)
      file = Rack::Test::UploadedFile.new(StringIO.new(Vips::Image.black(20, 20).pngsave_buffer), "image/png", true, original_filename: "sample.png")
      post "#{company_path}/media", headers: headers, params: { file: file, kind: "photo", alt_text: "Sample" }
      expect(response).to have_http_status(:created), response.body
      id = response.parsed_body.dig("media", "id")
      put company_path, headers: headers, as: :json, params: { site: { seo_metadata: { favicon_media_asset_id: id } } }
      expect(response).to have_http_status(:ok), response.body
      member = { name: "Sample Member", role: "Director", media_asset_id: id, image_alt: "Studio director", featured: true }
      patch "#{company_path}/pages/home", headers: headers, as: :json, params: { page: { sections: [ { type: "team_roster", items: [ member ] } ] } }
      expect(response).to have_http_status(:ok), response.body
      delete "#{company_path}/media/#{id}", headers: headers
      expect(response).to have_http_status(:conflict)
      allow(WebsiteMediaStorage).to receive(:load).and_call_original
      post "#{company_path}/publish", headers: headers, as: :json
      expect(response).to have_http_status(:accepted), response.body
      expect(WebsiteMediaStorage).not_to have_received(:load)
      perform_enqueued_jobs(only: WebsitePublishJob)
      expect(memory.live_files("studio-team").fetch("/index.html")).to include("Sample Member", '<link rel="icon" href="/assets/media/', 'alt="Studio director"')
    end
  end

  it "keeps company and organization publishing scoped to their own admins" do
    TenantScope.with_company(company_a1.id) do
      CompanyModuleSwitch.create!(company: company_a1, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current, turned_on_by: org_admin_a)
    end
    company_headers = sign_in(client_admin_a1)
    put company_path, headers: company_headers, as: :json, params: { site: { template_key: "employer_business", site_host_label: "client-one-site" } }
    expect(response).to have_http_status(:created), response.body
    post "#{company_path}/publish", headers: company_headers, as: :json
    expect(response).to have_http_status(:accepted), response.body
    perform_enqueued_jobs(only: WebsitePublishJob)
    expect(memory.live_files("client-one-site").fetch("/_redirects")).to eq("")

    post "#{org_path}/publish", headers: sign_in(client_admin_a1), as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{company_path}/publish", headers: sign_in(client_admin_a2), as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{org_path}/publish", headers: sign_in(org_admin_b), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "walks a custom domain through DNS instructions, verification, and removal with a dangling-DNS warning" do
    headers = sign_in(org_admin_a)
    create_site!(org_path, headers, "alpha-firm-site")
    turn_on_org_publishing!
    post "#{org_path}/domains", headers: headers, as: :json, params: { hostname: "www.alpha-firm.example.test" }
    expect(response).to have_http_status(:created), response.body
    domain = response.parsed_body.fetch("domain")
    expect(domain.dig("verification", "txt_record")).to eq(
      "type" => "TXT", "name" => "_site-verify.www.alpha-firm.example.test", "value" => domain.fetch("verification_token")
    )
    expect(domain.dig("verification", "routing_record", "value")).to eq("alpha-firm-site.sites.#{base_domain}")
    expect(domain).to include("serving" => false, "ownership_proven" => false)

    resolver = instance_double(WebsiteDomainVerifier::Resolver, txt_records: [], cname_target: nil)
    allow(WebsiteDomainVerifier::Resolver).to receive(:new).and_return(resolver)
    post "#{org_path}/domains/#{domain['id']}/verify", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("check", "ownership_proven")).to be(false)
    expect(response.parsed_body.fetch("message")).to match(/couldn't find the TXT record/)

    allow(resolver).to receive(:txt_records).and_return([ domain.fetch("verification_token") ])
    memory.set_ssl_status!("www.alpha-firm.example.test", :pending)
    expect { post "#{org_path}/domains/#{domain['id']}/verify", headers: headers, as: :json }.to have_enqueued_job(WebsiteDomainSslJob)
    expect(response.parsed_body.dig("domain", "ownership_proven")).to be(true)
    expect(response.parsed_body.dig("domain", "serving")).to be(false)

    get "#{org_path}/domains/#{domain['id']}", headers: sign_in(org_admin_b)
    expect(response).to have_http_status(:forbidden)

    headers = sign_in(org_admin_a)
    expect { delete "#{org_path}/domains/#{domain['id']}", headers: headers }
      .to have_enqueued_job(WebsiteTeardownJob).with(org_a.id, nil, "domain_removed", org_admin_a.id, domain.fetch("id"))
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("dangling_dns_warning")).to include("www.alpha-firm.example.test", "alpha-firm-site.sites.#{base_domain}")
    get "#{org_path}/publishing", headers: headers
    expect(response.parsed_body.fetch("dangling_dns_warnings").map { |warning| warning["hostname"] }).to eq([ "www.alpha-firm.example.test" ])
  end
end
