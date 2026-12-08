# frozen_string_literal: true

require "rails_helper"

# p3.15 (#888): the cutoff carry over HTTP, and what a carried acknowledgment
# does on the real p3.06 manager endpoints and the real kiosk. A manager and a
# kiosk worker who acknowledged the notice AIRE had in effect are not asked
# again while the notice and stage are unchanged; a changed notice or stage
# asks again, and clocking never waits on it.
RSpec.describe "External workforce cutoff carry", type: :request do
  include_context "cutoff carry fixture"
  include EmployeeLinkHelpers

  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_carry_sup", email: "sup.carry@demo-clock.example")
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Carry Client", subdomain_slug: "real-carry-co") }
  let!(:dark_demo) { aire_demo_company(name: "Dark Carry Demo", organization: organization) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sup.carry@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    in_company { CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin) }
    dark_admin = create(:user, role: :org_admin, organization: organization, company: dark_demo)
    enable_phone_clock_for!(dark_demo, dark_admin)
  end

  def staff_headers(user, target: company, act: nil)
    bearer(user.clerk_id, **(act ? { act: act } : {})).merge("X-Company-Id" => target.id.to_s,
      "X-Organization-Id" => target.organization_id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def carry_path(snapshot_id, suffix = nil)
    "/api/v1/admin/external_workforce_history/snapshots/#{snapshot_id}/cutoff_carry#{suffix}"
  end

  # Pairs a tablet in PIN-only mode and issues a PIN for the employee. Sets @device_token and @pin.
  def kiosk_session!(employee = worker)
    in_company do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { org_admin }
      site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Harbor Line", code: "HL" }, authorize: auth)[:id])
      category = TimekeepingWorkCategory.find(assignments.create_work_category!(company: company, params: { name: "Line", code: "LN" }, authorize: auth)[:id])
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ site.id ], primary_site_id: site.id, work_category_ids: [ category.id ] }, authorize: auth)
      @site_id = site.id
    end
    put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: staff_headers(org_admin)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_id, name: "Line Tablet" }.to_json, headers: staff_headers(org_admin)
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
    @device_token = response.parsed_body.fetch("device_token")
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: staff_headers(org_admin)
    @pin = response.parsed_body.fetch("pin")
  end

  def kiosk_post(path, params = {}, session_token: nil)
    headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device_token }
    headers["X-Kiosk-Session-Token"] = session_token if session_token
    post path, params: params.to_json, headers: headers
  end

  def kiosk_notice
    kiosk_post("/api/v1/kiosk/sessions", { pin: @pin })
    expect(response).to have_http_status(:created), response.body
    @session_token = response.parsed_body.fetch("session_token")
    response.parsed_body.fetch("cutoff_notice")
  end

  def manager_notice(user = manager)
    path = user.time_supervisor? ? "/api/v1/supervisor/timekeeping_cutoff" : "/api/v1/admin/timekeeping_cutoff"
    get path, headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  describe "admin preview, run and history" do
    let!(:snapshot_id) do
      import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-http", company: company, actor: org_admin)
    end

    before { match_workers! }

    it "previews without writing, carries once, and lists the receipt and what still needs an operator" do
      post carry_path(snapshot_id, "/preview"), headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to include("dry_run" => true)
      expect(response.parsed_body["counts"]).to include("carried_events" => 2, "carried_acknowledgements" => 3, "unresolved" => 2)
      expect(in_company { [ TimekeepingCutoffEvent.count, ExternalWorkforceCutoffCarryRun.count ] }).to eq([ 0, 0 ])

      post carry_path(snapshot_id), headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).to include("dry_run" => false)
      post carry_path(snapshot_id), headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["counts"]).to include("carried_events" => 0, "carried_acknowledgements" => 0, "unchanged" => 6)

      get "/api/v1/admin/external_workforce_history/cutoff_carry", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["runs"].size).to eq(2)
      expect(body["runs"].first).to include("snapshot_key" => "aire-cutoff-http", "actor_user_id" => org_admin.id)
      expect(body["unresolved"].map { |item| [ item["source_id"], item["reason_code"] ] }).to eq([ %w[504 unmapped_actor], %w[505 publication_not_found] ])
      expect(body["totals"]).to include({ "disposition" => "carried", "reason_code" => "carried", "count" => 5 })
      expect(in_company { AuditLog.where(action: "external_workforce_history#cutoff_carry_executed").count }).to eq(2)
    end

    it "is firm-admin only: never a manager, time supervisor, employee, Sign in as or View as" do
      [ manager, supervisor ].each do |user|
        post carry_path(snapshot_id), headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden)
        get "/api/v1/admin/external_workforce_history/cutoff_carry", headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden)
      end
      post carry_path(snapshot_id), headers: staff_headers(org_admin, act: { "sub" => "user_support_agent" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      expect(in_company { [ TimekeepingCutoffEvent.count, ExternalWorkforceCutoffCarryRun.count ] }).to eq([ 0, 0 ])
    end

    it "refuses an employee's sign-in and a support View as session, and carries nothing for either" do
      employee_user = create(:user, role: :employee, clerk_id: "user_carry_employee")
      in_company { EmployeeAccountLink.create!(user: employee_user, company: company, employee: worker, status: "active") }

      post carry_path(snapshot_id), headers: staff_headers(employee_user)
      expect(response).to have_http_status(:forbidden)
      post carry_path(snapshot_id, "/preview"), headers: staff_headers(employee_user)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/external_workforce_history/cutoff_carry", headers: staff_headers(employee_user)
      expect(response).to have_http_status(:forbidden)

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
      post carry_path(snapshot_id), headers: staff_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      get "/api/v1/admin/external_workforce_history/cutoff_carry", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(in_company { [ TimekeepingCutoffEvent.count, TimekeepingCutoffAcknowledgement.count, ExternalWorkforceCutoffCarryRun.count ] })
        .to eq([ 0, 0, 0 ])
    end

    it "answers 404 for a real company and for a demo company without the cutoff controls switch" do
      [ real_company, dark_demo ].each do |target|
        post carry_path(snapshot_id, "/preview"), headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")
        get "/api/v1/admin/external_workforce_history/cutoff_carry", headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found)
      end
    end

    it "refuses an unverified snapshot with a stable code" do
      unverified = import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-unverified", company: company, actor: org_admin, verify: false)

      post carry_path(unverified), headers: staff_headers(org_admin)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("snapshot_not_verified")
    end
  end

  describe "after the carry, on the real manager endpoint and the real kiosk" do
    let!(:supervisor_link) do
      in_company { EmployeeAccountLink.create!(user: supervisor, company: company, employee: create(:employee, company: company, department: nil), status: "active") }
    end

    before do
      import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-live", company: company, actor: org_admin).tap do |id|
        @snapshot_id = id
      end
      match_workers!
      carry(@snapshot_id)
    end

    it "shows the manager and the kiosk worker their carried acknowledgment while the notice and stage are unchanged" do
      kiosk_session!
      body = manager_notice
      expect(body["cutoff"]).to include("notice_version" => 2, "source" => "override", "stage" => "24h", "cutoff_at" => "2026-12-17T21:00:00+10:00")
      expect(body["notice"]).to include("stage" => "24h", "acknowledged" => true)

      notice = kiosk_notice
      expect(notice).to include("stage" => "24h", "acknowledged" => true, "cutoff_at" => "2026-12-17T21:00:00+10:00")
      expect(notice["notice_id"]).to eq(body.dig("notice", "notice_id"))

      # An acknowledgment AIRE never recorded for this person is still asked for.
      expect(manager_notice(supervisor).dig("notice", "acknowledged")).to be(false)
      kiosk_post("/api/v1/kiosk/clock/in", { action_key: "carry-in" }, session_token: @session_token)
      expect(response).to have_http_status(:created), response.body
    end

    it "asks again when the stage advances, and clocking continues once acknowledged" do
      kiosk_session!
      travel_to(guam.local(2026, 12, 17, 18, 30))
      body = manager_notice
      expect(body["cutoff"]).to include("stage" => "4h", "notice_version" => 2)
      expect(body["notice"]).to include("stage" => "4h", "acknowledged" => false)
      post "/api/v1/admin/timekeeping_cutoff/acknowledge", params: { notice_id: body.dig("notice", "notice_id"), stage: "4h" }.to_json,
        headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(manager_notice.dig("notice", "acknowledged")).to be(true)

      kiosk_post("/api/v1/kiosk/sessions", { pin: @pin })
      notice = response.parsed_body.fetch("cutoff_notice")
      session_token = response.parsed_body.fetch("session_token")
      expect(notice).to include("stage" => "4h", "acknowledged" => false)
      kiosk_post("/api/v1/kiosk/clock/in", { action_key: "carry-stage-in" }, session_token: session_token)
      expect(response).to have_http_status(:created), response.body
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", { notice_id: notice["notice_id"], stage: "4h" }, session_token: session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("cutoff_notice", "acknowledged")).to be(true)
      kiosk_post("/api/v1/kiosk/clock/out", { action_key: "carry-stage-out" }, session_token: session_token)
      expect(response).to have_http_status(:ok), response.body
    end

    it "asks again when the notice changes, shows the carried history to operators, and keeps clocking" do
      kiosk_session!
      old_notice_id = manager_notice.dig("notice", "notice_id")

      post "/api/v1/admin/timekeeping_cutoff/changes",
        params: { pay_period_id: pay_period.id, lock_action: "change", cutoff_at: guam.local(2026, 12, 17, 22).iso8601, reason: "Native move",
                  request_id: SecureRandom.uuid, expected_notice_version: 2 }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      history = response.parsed_body.dig("cutoff", "history")
      expect(history.map { |entry| entry["reason"] }).to eq([ "Native move", "Payroll cutoff moved for staffing", "Holiday week" ])
      expect(history.map { |entry| entry["actor_name"] }).to eq([ "Chels Admin", "Ben Santos (owner, AIRE)", "Chels (org_admin, Payroll)" ])
      expect(history.map { |entry| entry["imported_from"] }).to eq([ nil, { "system" => "aire", "source_id" => "402" }, { "system" => "aire", "source_id" => "401" } ])
      expect(history.last).to include("created_at" => "2026-12-10T09:00:00+10:00", "previous_cutoff_at" => "2026-12-17T17:00:00+10:00",
        "cutoff_at" => "2026-12-17T20:00:00+10:00")

      body = manager_notice
      expect(body["cutoff"]).to include("notice_version" => 3)
      expect(body.dig("notice", "notice_id")).not_to eq(old_notice_id)
      expect(body["notice"]).to include("acknowledged" => false)
      notice = kiosk_notice
      expect(notice).to include("acknowledged" => false)
      kiosk_post("/api/v1/kiosk/clock/in", { action_key: "carry-notice-in" }, session_token: @session_token)
      expect(response).to have_http_status(:created), response.body
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", { notice_id: old_notice_id, stage: "24h" }, session_token: @session_token)
      expect(response).to have_http_status(:conflict)
      post "/api/v1/admin/timekeeping_cutoff/acknowledge", params: { notice_id: body.dig("notice", "notice_id"), stage: "24h" }.to_json,
        headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", { notice_id: notice["notice_id"], stage: "24h" }, session_token: @session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("cutoff_notice", "acknowledged")).to be(true)
    end

    it "keeps the same carried results after a rerun" do
      kiosk_session!
      before = manager_notice
      carry(@snapshot_id)
      expect(manager_notice).to eq(before)
      expect(kiosk_notice).to include("acknowledged" => true)
    end
  end

  describe "a working manager who also clocks in, on the real manager endpoint and the real kiosk" do
    before do
      @snapshot_id = import_verified_snapshot!(aire_cutoff_records(dual_role: true), key: "aire-cutoff-dual", company: company, actor: org_admin)
      match_workers!
      carry(@snapshot_id)
    end

    it "shows the one carried acknowledgment on both surfaces, and asks again when the stage advances" do
      kiosk_session!(manager_employee)
      body = manager_notice
      expect(body["cutoff"]).to include("notice_version" => 2, "stage" => "24h")
      expect(body["notice"]).to include("stage" => "24h", "acknowledged" => true)
      notice = kiosk_notice
      expect(notice).to include("stage" => "24h", "acknowledged" => true, "notice_id" => body.dig("notice", "notice_id"))

      travel_to(guam.local(2026, 12, 17, 18, 30))
      expect(manager_notice.dig("notice", "acknowledged")).to be(false)
      kiosk_post("/api/v1/kiosk/sessions", { pin: @pin })
      expect(response.parsed_body.fetch("cutoff_notice")).to include("stage" => "4h", "acknowledged" => false)
    end
  end
end
