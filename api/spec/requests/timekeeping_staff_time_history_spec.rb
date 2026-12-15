# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping staff time history", type: :request do
  include EmployeeLinkHelpers

  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor History Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-history-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-history" })
  end
  let!(:other_company) do
    create(:company, organization: organization, name: "Lagoon History Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "lagoon-history-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lagoon-history" })
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_sth_admin", email: "admin@demo-history.example") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_sth_acct", email: "acct@demo-history.example") }
  let!(:employee) { TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") } }

  let(:chunks) do
    [
      history_chunk("req-1", 0, entries: [ history_entry(1, "tax_return_id" => 700), history_entry(2, "client_id" => 77) ],
                                practice_references: [ { "kind" => "tax_return", "id" => 700, "entry_id" => 1, "label" => "2025 1040" } ]),
      history_chunk("req-1", 1, entries: [ history_entry(3, "approval_status" => "pending") ])
    ]
  end
  let(:manifest) { history_export(chunks, export_id: "req-1").first }

  def headers_for(user, target = company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def start_import(user = org_admin)
    post "/api/v1/admin/timekeeping_staff_time_history/imports", params: { manifest: manifest }, as: :json, headers: headers_for(user)
  end

  def send_chunk(import_id, index, chunk = chunks[index])
    post "/api/v1/admin/timekeeping_staff_time_history/imports/#{import_id}/chunks", params: { index: index, chunk: chunk },
                                                                                    as: :json, headers: headers_for(org_admin)
  end

  around do |example|
    saved = %w[AUTH_ENABLED REQUIRE_MFA].index_with { |key| ENV[key] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    refresh_practice_choices!(company)
    CompanyAssignment.create!(user: accountant, company: company)
    allow(TaxStaffAccess::EntranceUrl).to receive(:resolve).and_return("https://tax.example.com/staff/sign-in")
  end

  it "imports an export chunk by chunk, resumes after a lost response, and shows what didn't reconcile" do
    start_import
    expect(response).to have_http_status(:created)
    import_id = response.parsed_body.dig("import", "id")
    expect(response.parsed_body["import"]).to include("status" => "in_progress", "chunk_count" => 2, "next_chunk" => 0)

    send_chunk(import_id, 0)
    expect(response.parsed_body).to include("applied" => true, "completed" => false)
    # The response was lost and the browser sends the same chunk again.
    send_chunk(import_id, 0)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("applied" => false)
    send_chunk(import_id, 1)
    expect(response.parsed_body).to include("applied" => true, "completed" => true)

    get "/api/v1/admin/timekeeping_staff_time_history", headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["summary"]["totals"]).to include("entries" => 3, "revisions" => 3, "practice_references" => 1)
    expect(body["imports"].sole).to include("export_id" => "req-1", "status" => "completed", "received" => include("entries" => 3))
    expect(body["items"].map { |item| item["kind"] }).to include("unmapped_staff", "unmapped_client")
    expect(body["practice_link_available"]).to be(true)
    expect(response.headers["Cache-Control"]).to include("no-store")

    get "/api/v1/admin/timekeeping_staff_time_history/entries/1", headers: headers_for(org_admin)
    expect(response.parsed_body["practice_references"].sole).to include("practice_url" => "https://tax.example.com/admin/returns/700")
    audit = AuditLog.where(action: "timekeeping_staff_time_history#apply_chunk").order(:id).map { |row| row.metadata.slice("chunk", "applied") }
    expect(audit).to eq([ { "chunk" => 1, "applied" => true }, { "chunk" => 1, "applied" => false }, { "chunk" => 2, "applied" => true } ])
  end

  it "records a disposition with a reason and keeps the item listed" do
    import_history!(company, org_admin, manifest, chunks)
    item = TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.find_by!(kind: "unmapped_client") }

    post "/api/v1/admin/timekeeping_staff_time_history/items/#{item.id}/disposition",
         params: { disposition: "accept_as_is", reason: "" }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("reason_required")

    post "/api/v1/admin/timekeeping_staff_time_history/items/#{item.id}/disposition",
         params: { disposition: "accept_as_is", reason: "Client closed in 2025" }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["item"]).to include("status" => "resolved", "disposition" => "accept_as_is", "disposed_by" => org_admin.name)

    get "/api/v1/admin/timekeeping_staff_time_history", params: { status: "all" }, headers: headers_for(org_admin)
    expect(response.parsed_body["items"].find { |row| row["id"] == item.id.to_s }).to include("status" => "resolved")
  end

  it "answers a changed chunk with a conflict and an out-of-order chunk with where to resume" do
    start_import
    import_id = response.parsed_body.dig("import", "id")

    send_chunk(import_id, 1)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "chunk_out_of_order", "details" => { "next_chunk" => 0 })

    send_chunk(import_id, 0, chunks[0].deep_merge("entries" => [ history_entry(1, "hours" => 9.0) ]))
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("chunk_checksum_mismatch")
  end

  it "names the unfinished export when another is started, and stops it on request" do
    start_import
    import_id = response.parsed_body.dig("import", "id")
    other, = history_export([ history_chunk("req-2", 0, entries: [ history_entry(9) ]) ], export_id: "req-2")

    post "/api/v1/admin/timekeeping_staff_time_history/imports", params: { manifest: other }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "import_in_progress", "details" => { "import_id" => import_id.to_i, "export_id" => "req-1" })

    post "/api/v1/admin/timekeeping_staff_time_history/imports/#{import_id}/stop", params: { reason: "Wrong file" }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["import"]).to include("status" => "stopped", "stop_reason" => "Wrong file")
    expect(AuditLog.where(action: "timekeeping_staff_time_history#stop_import").count).to eq(1)

    post "/api/v1/admin/timekeeping_staff_time_history/imports", params: { manifest: other }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:created)
  end

  it "is refused for a company that isn't the practice company and for a role without client administration" do
    CompanyAssignment.create!(user: accountant, company: other_company)
    enable_phone_clock!(other_company)
    get "/api/v1/admin/timekeeping_staff_time_history", headers: headers_for(org_admin, other_company)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("practice_company_only")

    allow(StaffRolePolicy).to receive(:allowed?).and_call_original
    allow(StaffRolePolicy).to receive(:allowed?).with(accountant, :manage_client_administration, anything).and_return(false)
    start_import(accountant)
    expect(response).to have_http_status(:forbidden)
    expect(TenantScope.with_company(company.id) { TimekeepingHistoryImport.count }).to eq(0)
  end

  it "is unavailable while the Phone clock module is off" do
    TenantScope.with_company(company.id) do
      open_switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: open_switch.id, reason: "Rehearsal over")
    end
    get "/api/v1/admin/timekeeping_staff_time_history", headers: headers_for(org_admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  it "answers an unknown or malformed id with not found instead of a validation error or a server error" do
    start_import
    import_id = response.parsed_body.dig("import", "id")
    base = "/api/v1/admin/timekeeping_staff_time_history"

    [ "1abc", "0", "-3", "99999999999999999999", "123456" ].each do |bad|
      post "#{base}/imports/#{bad}/chunks", params: { index: 0, chunk: chunks[0] }, as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found), "chunk #{bad}"
      expect(response.parsed_body["code"]).to eq("import_not_found")

      post "#{base}/imports/#{bad}/stop", params: { reason: "Wrong file" }, as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found), "stop #{bad}"

      post "#{base}/items/#{bad}/disposition", params: { disposition: "exclude", reason: "x" }, as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found), "item #{bad}"
      expect(response.parsed_body["code"]).to eq("item_not_found")

      get "#{base}/entries/#{bad}", headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found), "entry #{bad}"
      expect(response.parsed_body["code"]).to eq("entry_not_found")
    end

    [ "1abc", "-1", "0x1" ].each do |bad|
      post "#{base}/imports/#{import_id}/chunks", params: { index: bad, chunk: chunks[0] }, as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity), "index #{bad}"
      expect(response.parsed_body["code"]).to eq("invalid_chunk")
    end
    expect(TenantScope.with_company(company.id) { TimekeepingHistoryImport.sole }).to have_attributes(status: "in_progress", next_chunk: 0, failed_attempts: 0)
  end

  it "refuses a chunk with a bad value by naming the entry, without a server error or a failed attempt" do
    bad_chunks = [ history_chunk("req-bad", 0, entries: [ history_entry(1), history_entry(2, "hours" => 500) ]) ]
    bad_manifest, = history_export(bad_chunks, export_id: "req-bad")
    post "/api/v1/admin/timekeeping_staff_time_history/imports", params: { manifest: bad_manifest }, as: :json, headers: headers_for(org_admin)
    import_id = response.parsed_body.dig("import", "id")

    send_chunk(import_id, 0, bad_chunks[0])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "invalid_chunk")
    expect(response.parsed_body["error"]).to match(/Time entry 2 in chunk 1 is incomplete \(hours can't be more than 100 hours\)/)
    expect(TenantScope.with_company(company.id) { TimekeepingHistoryImport.sole }).to have_attributes(failed_attempts: 0, next_chunk: 0)
  end

  it "treats a stop or decision reason that isn't text as missing, and records the reason in the audit row" do
    start_import
    import_id = response.parsed_body.dig("import", "id")
    base = "/api/v1/admin/timekeeping_staff_time_history/imports/#{import_id}/stop"

    post base, params: { reason: { note: "why" } }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("reason_required")
    post base, params: { reason: [ "why" ] }, as: :json, headers: headers_for(org_admin)
    expect(response.parsed_body["code"]).to eq("reason_required")

    post base, params: { reason: "Wrong file" }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok)
    expect(AuditLog.find_by!(action: "timekeeping_staff_time_history#stop_import").metadata).to include("reason" => "Wrong file", "export_id" => "req-1")

    import_history!(company, org_admin, *history_export([ history_chunk("req-3", 0, entries: [ history_entry(5, "client_id" => 77) ]) ], export_id: "req-3"))
    item = TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.find_by!(kind: "unmapped_client") }
    post "/api/v1/admin/timekeeping_staff_time_history/items/#{item.id}/disposition",
         params: { disposition: "exclude", reason: "Closed client" }, as: :json, headers: headers_for(org_admin)
    expect(AuditLog.find_by!(action: "timekeeping_staff_time_history#dispose_item").metadata)
      .to include("kind" => "unmapped_client", "disposition" => "exclude", "reason" => "Closed client")

    post "/api/v1/admin/timekeeping_staff_time_history/items/#{item.id}/disposition",
         params: { disposition: "exclude", reason: "Again" }, as: :json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("item_not_open")
  end

  it "keeps an export's manifest and chunks out of the request log" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    logged = filter.filter(
      "manifest" => { "export_id" => "req-1", "users" => [ { "id" => 1, "email" => "ana@demo-history.example" } ] },
      "chunk" => { "entries" => [ { "id" => 1, "hours" => 2.5, "description" => "Bank reconciliation" } ] },
      "wrapped" => { "chunk" => { "entries" => [ { "id" => 2 } ] } },
      "index" => 3, "import_id" => "5", "chunk_count" => 4
    )

    expect(logged).to include("manifest" => "[FILTERED]", "chunk" => "[FILTERED]", "index" => 3, "import_id" => "5", "chunk_count" => 4)
    expect(logged["wrapped"]).to eq("chunk" => "[FILTERED]")
  end

  describe "POST /api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned" do
    let(:bulk_chunks) do
      [
        history_chunk("req-bulk", 0, entries: [
          history_entry(10, "client_id" => nil, "category_id" => nil, "task_id" => nil),
          history_entry(11, "client_id" => nil, "category_id" => nil, "task_id" => nil),
          history_entry(12, "client_id" => 77),
          history_entry(13, "hours" => 3.0, "allocations" => [ { "id" => 13, "hours" => 2.0, "client_id" => 2 } ])
        ])
      ]
    end

    before do
      link_tax_staff!(company, 501, employee: employee, actor: org_admin)
      import_history!(company, org_admin, *history_export(bulk_chunks, export_id: "req-bulk"))
    end

    it "bulk accepts open unassigned_time items, returns refreshed workspace with no-store, and leaves other items open" do
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries without a client" },
           as: :json, headers: headers_for(org_admin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("private")
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include(
        "resolved_count" => 2,
        "disposition" => "accept_as_is",
        "kind" => "unassigned_time"
      )
      expect(body["item_ids_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(body.dig("workspace", "summary", "items", "open_by_kind")).not_to have_key("unassigned_time")
      expect(body.dig("workspace", "items").map { |row| row["kind"] }).to contain_exactly("unmapped_client", "split_mismatch")

      audit = AuditLog.find_by!(action: "timekeeping_staff_time_history#bulk_accept_unassigned")
      expected_reason = "Legacy internal entries without a client"
      expect(audit.metadata).to include(
        "resolved_count" => 2,
        "expected_count" => 2,
        "disposition" => "accept_as_is",
        "kind" => "unassigned_time",
        "reason_sha256" => Digest::SHA256.hexdigest(expected_reason),
        "reason_length" => expected_reason.length
      )
      expect(audit.metadata).not_to have_key("reason")
    end

    it "returns 409 unassigned_count_changed when expected_count does not match live open unassigned_time items" do
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 5, reason: "Legacy internal entries" },
           as: :json, headers: headers_for(org_admin)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include(
        "code" => "unassigned_count_changed",
        "details" => { "expected_count" => 5, "actual_count" => 2 }
      )
      expect(TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.where(kind: "unassigned_time", status: "open").count }).to eq(2)
    end

    it "rejects empty/null/non-unassigned item_ids, missing or Unicode-whitespace reason, and invalid expected_count" do
      split_item = TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.find_by!(kind: "split_mismatch") }

      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 1, reason: "Bad", item_ids: [ split_item.id ] },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_item_kind")

      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Bad", item_ids: [] },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_item_ids")

      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Null ids", item_ids: nil },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_item_ids")

      [ "", "\u00A0", "\u3000" ].each do |blank_reason|
        post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
             params: { expected_count: 2, reason: blank_reason },
             as: :json, headers: headers_for(org_admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("reason_required")
      end

      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 0, reason: "Zero" },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_expected_count")

      expect(TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.where(kind: "unassigned_time", status: "open").count }).to eq(2)
    end

    it "refuses a real ViewAsGrant support session with 403 view_as_read_only through ViewAsEnforcement" do
      saved_allowlist = ENV[DemoOutbound::ENV_KEY]
      ENV[DemoOutbound::ENV_KEY] = "client@demo-history.example"
      support_staff = create(:user, role: :super_admin, organization: organization, company: company,
                                    clerk_id: "user_sth_support", email: "support@demo-history.example", view_as_allowed: true)
      client_user = create(:user, :with_client_assignment, role: :client, organization: organization, company: company,
                                                           email: "client@demo-history.example")
      base = headers_for(support_staff)
      post "/api/v1/auth/view_as", headers: base, params: {
        target_type: "client", target_id: client_user.id, reason: "Verify view-only support session blocks bulk accept."
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      grant_headers = base.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: grant_headers

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_read_only")
      expect(TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.where(kind: "unassigned_time", status: "open").count }).to eq(2)
    ensure
      saved_allowlist.nil? ? ENV.delete(DemoOutbound::ENV_KEY) : ENV[DemoOutbound::ENV_KEY] = saved_allowlist
    end

    it "refuses Clerk Sign in as (act) tokens, View As sessions, unauthorized roles, non-practice companies, and switched-off modules" do
      # Clerk Sign in as ("act" claim)
      act_headers = bearer(org_admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_impersonator" })
                      .merge("X-Company-Id" => company.id.to_s)
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: act_headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonated")

      # View As session
      allow(Current).to receive(:view_as_grant).and_return(instance_double("SupportViewAsGrant", company_id: company.id))
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonated")
      allow(Current).to receive(:view_as_grant).and_call_original

      # Role without client administration
      allow(StaffRolePolicy).to receive(:allowed?).and_call_original
      allow(StaffRolePolicy).to receive(:allowed?).with(accountant, :manage_client_administration, anything).and_return(false)
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: headers_for(accountant)
      expect(response).to have_http_status(:forbidden)

      # Non-practice company
      enable_phone_clock!(other_company)
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: headers_for(org_admin, other_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("practice_company_only")

      # Module switched off
      TenantScope.with_company(company.id) do
        open_switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: open_switch.id, reason: "Test")
      end
      post "/api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned",
           params: { expected_count: 2, reason: "Legacy internal entries" },
           as: :json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      expect(TenantScope.with_company(company.id) { TimekeepingHistoryReconciliationItem.where(kind: "unassigned_time", status: "open").count }).to eq(2)
    end
  end
end
