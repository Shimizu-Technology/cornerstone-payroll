# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin external workforce history (p3.12 / #885)", type: :request do
  include EmployeeLinkHelpers
  include ExternalWorkforceHistoryHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:other_company) { aire_demo_company(name: "Other Demo", organization: organization) }
  let(:real_company) { create(:company, organization: organization, name: "Real Client Co") }
  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ewh_org_admin") }
  let(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_ewh_admin") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_ewh_manager") }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_ewh_accountant") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let(:bundle_dir) { Dir.mktmpdir("ewh-request") }
  let(:base) { "/api/v1/admin/external_workforce_history" }

  before do
    enable_phone_clock_for!(company, org_admin)
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("worker", aire_worker(12, first_name: "Ben", last_name: "Santos", is_active: false,
        terminated_at: "2026-06-30T17:00:00.000Z")),
      bundle_record("time_entry", aire_time_entry(501, user_id: 11))
    ])
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company,
        reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir), authorize: ->(_locked) { org_admin })
    end
  end

  after { FileUtils.remove_entry(bundle_dir) }

  def headers_for(user, target = company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def snapshot
    TenantScope.with_company(company.id) { ExternalWorkforceSnapshot.where(company_id: company.id).sole }
  end

  def mapping(worker_id)
    TenantScope.with_company(company.id) { ExternalWorkforceIdentityMapping.find_by!(company_id: company.id, source_worker_id: worker_id) }
  end

  it "lets firm admins inspect snapshots, retrieve and verify original records, and filter worker mappings" do
    get base, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    body = response.parsed_body
    expect(body.fetch("snapshots")).to contain_exactly(include("snapshot_key" => "aire-full-2026-12-07", "status" => "completed",
      "stored_record_count" => 3, "expected_record_count" => 3))
    expect(body.dig("mapping_counts", "by_worker_status")).to eq("current" => 1, "former" => 1)

    get "#{base}/snapshots/#{snapshot.id}", headers: headers_for(firm_admin)
    expect(response.parsed_body).to include("stored_record_counts" => { "time_entry" => 1, "worker" => 2 },
      "expected_record_counts" => { "time_entry" => 1, "worker" => 2 })

    get "#{base}/snapshots/#{snapshot.id}/records", params: { record_type: "time_entry" }, headers: headers_for(firm_admin)
    record_row = response.parsed_body.fetch("records").sole
    expect(record_row).to include("record_type" => "time_entry", "source_id" => "501")
    expect(record_row).not_to have_key("canonical_payload")

    get "#{base}/records/#{record_row.fetch('id')}", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    retrieved = response.parsed_body
    expected = ExternalWorkforceHistory::Contract.canonical_json(aire_time_entry(501, user_id: 11))
    expect(retrieved).to include("verified" => true, "canonical_payload" => expected,
      "payload_sha256" => Digest::SHA256.hexdigest(expected), "computed_sha256" => Digest::SHA256.hexdigest(expected))
    expect(AuditLog.where(action: "external_workforce_history#record_retrieved", company_id: company.id).count).to eq(1)

    post "#{base}/snapshots/#{snapshot.id}/verify", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("verified" => true, "status" => "verified", "record_total" => 3)
    expect(snapshot).to have_attributes(status: "verified", verified_by_user_id: firm_admin.id)

    get "#{base}/identity_mappings", params: { filter: "former" }, headers: headers_for(firm_admin)
    expect(response.parsed_body.fetch("mappings")).to contain_exactly(include("source_worker_id" => "12", "worker_status" => "former"))
    get "#{base}/identity_mappings", params: { filter: "proposed" }, headers: headers_for(firm_admin)
    proposed = response.parsed_body.fetch("mappings").sole
    expect(proposed).to include("source_worker_id" => "11", "proposal_basis" => "email_and_name",
      "proposed_employee" => include("id" => ana.id), "employee" => nil,
      "login_link" => include("status" => "unverified", "payroll_login_linked" => false))
    get "#{base}/identity_mappings", params: { filter: "nonsense" }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "records dispositions and login-link verification separately" do
    post "#{base}/identity_mappings/#{mapping('11').id}/disposition", headers: headers_for(org_admin),
      params: { disposition: "matched", employee_id: ana.id, reason: "Email and name match", lock_version: 0 }.to_json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("mapping")).to include("disposition" => "matched", "employee" => include("id" => ana.id),
      "decision" => include("by" => org_admin.name, "reason" => "Email and name match"))

    post "#{base}/identity_mappings/#{mapping('11').id}/login_link", headers: headers_for(org_admin),
      params: { status: "verified" }.to_json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("payroll_login_missing")

    post "#{base}/identity_mappings/#{mapping('12').id}/login_link", headers: headers_for(org_admin),
      params: { status: "not_applicable_former" }.to_json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("mapping", "login_link")).to include("status" => "not_applicable_former", "by" => org_admin.name)

    post "#{base}/identity_mappings/#{mapping('12').id}/disposition", headers: headers_for(org_admin),
      params: { disposition: "former_worker_archive_only", reason: "x" }.to_json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("reason_required")
  end

  it "refuses managers and accountants, with no-store on every refusal" do
    [ manager, accountant ].each do |user|
      get base, headers: headers_for(user)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to include("no-store")
      post "#{base}/identity_mappings/#{mapping('11').id}/disposition", headers: headers_for(user),
        params: { disposition: "unmatched", reason: "Not them" }.to_json
      expect(response).to have_http_status(:forbidden)
    end
    expect(mapping("11")).to have_attributes(disposition: "proposed", disposition_source: "system")

    get base, headers: { "X-Company-Id" => company.id.to_s }
    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "returns 404 when the phone clock is off and for a live company, without revealing anything" do
    latest = TenantScope.with_company(company.id) { CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY) }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
    end

    [ [ :get, base ], [ :get, "#{base}/snapshots/#{snapshot.id}" ], [ :post, "#{base}/snapshots/#{snapshot.id}/verify" ],
      [ :get, "#{base}/identity_mappings" ], [ :post, "#{base}/identity_mappings/#{mapping('11').id}/disposition" ] ].each do |verb, path|
      public_send(verb, path, headers: headers_for(org_admin))
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
    end

    get base, headers: headers_for(org_admin, real_company)
    expect(response).to have_http_status(:not_found)
  end

  it "keeps another company's records and mappings out of reach" do
    platform = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_ewh_platform")
    enable_phone_clock_for!(other_company, platform)
    record_id = TenantScope.with_company(company.id) { ExternalWorkforceSnapshotRecord.where(company_id: company.id).first.id }

    get "#{base}/records/#{record_id}", headers: headers_for(platform, other_company)
    expect(response).to have_http_status(:not_found)
    get "#{base}/snapshots/#{snapshot.id}", headers: headers_for(platform, other_company)
    expect(response).to have_http_status(:not_found)
    post "#{base}/identity_mappings/#{mapping('11').id}/disposition", headers: headers_for(platform, other_company),
      params: { disposition: "unmatched", reason: "Wrong company" }.to_json
    expect(response).to have_http_status(:not_found)
    expect(mapping("11").disposition).to eq("proposed")
  end

  describe "support sessions" do
    def record
      TenantScope.with_company(company.id) { ExternalWorkforceSnapshotRecord.where(company_id: company.id).first! }
    end

    # [verb, path, params] for every endpoint of the controller.
    def endpoints
      [
        [ :get, base ],
        [ :get, "#{base}/snapshots/#{snapshot.id}" ],
        [ :post, "#{base}/snapshots/#{snapshot.id}/verify" ],
        [ :get, "#{base}/snapshots/#{snapshot.id}/records" ],
        [ :get, "#{base}/records/#{record.id}" ],
        [ :get, "#{base}/identity_mappings" ],
        [ :post, "#{base}/identity_mappings/#{mapping('11').id}/disposition", { disposition: "unmatched", reason: "Support attempt" } ],
        [ :post, "#{base}/identity_mappings/#{mapping('11').id}/login_link", { status: "verified" } ]
      ]
    end

    # Each endpoint must answer with [status, code]; `outcome` maps the verb to it.
    def expect_refused_everywhere(headers, outcome)
      endpoints.each do |verb, path, params|
        public_send(verb, path, headers: headers, params: (params || {}).to_json)
        expect([ path, response.status, response.parsed_body["code"] ]).to eq([ path, *outcome.fetch(verb) ])
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
      expect(mapping("11").disposition).to eq("proposed")
      expect(snapshot.status).to eq("completed")
    end

    context "with a real View As grant (ViewAsEnforcement is not bypassed)" do
      let(:support) do
        create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_ewh_support",
          view_as_allowed: true)
      end
      let(:client) do
        create(:user, :with_client_assignment, company: company, role: :client, clerk_id: "user_ewh_client",
          email: "ewh.client@harborfinch.test")
      end

      before do
        # A demo company accepts only listed login addresses; list the viewed client's.
        allow(DemoOutbound).to receive(:allowed?).and_call_original
        allow(DemoOutbound).to receive(:allowed?).with("ewh.client@harborfinch.test").and_return(true)
      end

      around do |example|
        saved = ENV["REQUIRE_MFA"]
        ENV["REQUIRE_MFA"] = "true"
        example.run
      ensure
        ENV["REQUIRE_MFA"] = saved
      end

      def support_headers(**extra)
        bearer(support.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s,
          "CONTENT_TYPE" => "application/json").merge(extra)
      end

      def grant_token
        post "/api/v1/auth/view_as", params: { target_type: "client", target_id: client.id, reason: "Investigate a display question" }.to_json,
          headers: support_headers
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.fetch("token")
      end

      it "turns away every endpoint before the controller runs: 404 view_as_unavailable on reads, 403 view_as_read_only on writes" do
        token = grant_token
        expect_refused_everywhere(support_headers(ViewAsGrant::HEADER => token),
          get: [ 404, "view_as_unavailable" ], post: [ 403, "view_as_read_only" ])
      end
    end

    it "also refuses a View As grant that is already applied when the controller runs (defense in depth)" do
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
      expect_refused_everywhere(headers_for(org_admin), get: [ 403, "view_as_forbidden" ], post: [ 403, "view_as_forbidden" ])
    end

    it "refuses Sign in as (Clerk act) sessions on every endpoint" do
      expect_refused_everywhere(
        bearer(org_admin.clerk_id, act: { "sub" => "user_support" }).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json"),
        get: [ 403, "view_as_forbidden" ], post: [ 403, "view_as_forbidden" ]
      )
    end

    it "still serves the same person's direct session" do
      get base, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
    end
  end
end
