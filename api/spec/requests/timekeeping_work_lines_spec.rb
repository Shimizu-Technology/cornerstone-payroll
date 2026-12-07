# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping work lines: Log my day, split sessions and required details", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor Lines Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-lines-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-lines" })
  end
  let!(:home_company) { create(:company, organization: organization, name: "Lines Home Live Co", payroll_environment: "live") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_wl_admin", email: "admin@demo-lines.example") }
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Rita Reviewer", clerk_id: "user_wl_reviewer")
  end
  let!(:outsider) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Otto Outside", clerk_id: "user_wl_outsider")
  end
  let!(:employee) do
    TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@demo-lines.example") }
  end
  let!(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_wl_worker", email: "ana@demo-lines.example") }
  let!(:link) do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active", activated_at: 2.days.ago)
    end
  end

  let(:origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:guam) { Time.find_zone!("Pacific/Guam") }

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |k| ENV[k] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "ana@demo-lines.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 5, 7, 0))
    example.run
  ensure
    travel_back
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    CompanyAssignment.create!(user: reviewer, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: outsider, company: company, granted_by: org_admin)
    refresh_practice_choices!(company)
    setup_review_group!
  end

  def staff_headers(user)
    { "X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id))
  end

  def worker_headers
    bearer(worker.clerk_id, azp: origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Employee-Link-Id" => link.id.to_s, "Origin" => origin, "CONTENT_TYPE" => "application/json")
  end

  def choice_id(kind, source_id)
    practice_choice(company, kind, source_id).id.to_s
  end

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def setup_review_group!
    post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Main Office", code: "MO" }.to_json, headers: staff_headers(org_admin)
    @site_id = response.parsed_body.dig("site", "id")
    post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Practice", code: "PR" }.to_json, headers: staff_headers(org_admin)
    @category_id = response.parsed_body.dig("work_category", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Tax Team", code: "TAX" }.to_json, headers: staff_headers(org_admin)
    @group_id = response.parsed_body.dig("review_group", "id")
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
      params: { review_group_id: @group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{@group_id}/reviewers", params: { user_id: reviewer.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
  end

  # A completed clock session from in_at to out_at (Guam), optionally started
  # under a practice choice.
  def clock_session!(key, in_at, out_at, practice_choice: nil)
    shift_id = nil
    travel_to(in_at) do
      body = { action_key: "#{key}-in", site_id: @site_id, work_category_id: @category_id }
      body[:practice_choice] = practice_choice if practice_choice
      post "/api/v1/employee/clock/in", params: body.to_json, headers: worker_headers
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")
    end
    travel_to(out_at) do
      post "/api/v1/employee/clock/out", params: { action_key: "#{key}-out" }.to_json, headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
    end
    shift_id
  end

  def set_rules!(required_from:, task_required:)
    get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
    version = response.parsed_body.dig("rules", "version")
    put "/api/v1/admin/timekeeping_work_details/settings",
      params: { required_from: required_from, task_required: task_required, expected_version: version }.to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
  end

  def submit_day_log(key, work_date, lines)
    post "/api/v1/employee/work_lines/day_logs", params: { action_key: key, work_date: work_date, lines: lines }.to_json, headers: worker_headers
  end

  def alpha_bookkeeping(minutes, **extra)
    { minutes: minutes, client_id: choice_id("client", 2), category_id: choice_id("category", 10) }.merge(extra)
  end

  def internal_meeting(minutes, **extra)
    { minutes: minutes, client_id: choice_id("client", 1), category_id: choice_id("category", 11) }.merge(extra)
  end

  describe "Log my day" do
    it "offers the editor the choices, the task rule per category and the date limits" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        get "/api/v1/employee/work_lines", headers: worker_headers
      end

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("enabled" => true, "local_date" => "2026-12-07")
      expect(body["limits"]).to include("earliest_work_date" => "2026-11-06", "latest_work_date" => "2026-12-07", "max_lines" => 30)
      expect(body["rules"]).to eq("required_from" => nil, "task_required" => false)
      expect(body.dig("choices", "categories")).to contain_exactly(
        a_hash_including("name" => "Bookkeeping", "has_active_tasks" => true),
        a_hash_including("name" => "Meetings with Dafne", "has_active_tasks" => false)
      )
      expect(body["suggestions"]).to eq("recent_clients" => [], "recent_descriptions" => [])
    end

    it "saves duration-only lines with month, quarter and year service periods for review, once per action key" do
      lines = [
        alpha_bookkeeping(90, task_id: choice_id("task", 20), period_type: "month", period_start: "2026-11-01", description: "November bank rec"),
        alpha_bookkeeping(45, period_type: "quarter", period_start: "2026-10-01", description: "Q4 review"),
        internal_meeting(30, period_type: "year", period_start: "2026-01-01")
      ]
      travel_to(guam.local(2026, 12, 7, 17, 0)) { submit_day_log("day-1", "2026-12-07", lines) }

      expect(response).to have_http_status(:created), response.body
      log = response.parsed_body.fetch("work_log")
      expect(log).to include("kind" => "day_log", "work_date" => "2026-12-07", "total_minutes" => 165, "review_status" => "pending", "version" => 1)
      expect(log["lines"].map { |line| [ line["minutes"], line["period_type"], line["period_start"] ] }).to eq(
        [ [ 90, "month", "2026-11-01" ], [ 45, "quarter", "2026-10-01" ], [ 30, "year", "2026-01-01" ] ]
      )
      expect(log["lines"].first).to include("client" => a_hash_including("name" => "Alpha Co"), "task" => a_hash_including("name" => "Bank reconciliation"),
                                            "description" => "November bank rec", "missing" => [])

      travel_to(guam.local(2026, 12, 7, 17, 1)) { submit_day_log("day-1", "2026-12-07", lines) }
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("work_log", "id")).to eq(log["id"])

      travel_to(guam.local(2026, 12, 7, 17, 2)) { submit_day_log("day-1", "2026-12-07", lines.first(1)) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_log_key_reused")
      expect(in_company { [ TimekeepingWorkLog.count, TimekeepingWorkLine.count ] }).to eq([ 1, 3 ])
    end

    it "keeps the saved service periods available to profitability reporting" do
      travel_to(guam.local(2026, 12, 7, 17, 0)) do
        submit_day_log("day-prof", "2026-12-07", [
          alpha_bookkeeping(60, period_type: "month", period_start: "2026-11-01"),
          alpha_bookkeeping(30, period_type: "year", period_start: "2026-01-01")
        ])
      end
      expect(response).to have_http_status(:created)

      rows = in_company { Timekeeping::WorkLines.profitability_rows(company: company, from: Date.new(2026, 12, 1), to: Date.new(2026, 12, 31)) }
      expect(rows.map { |row| row.slice(:source, :minutes, :client_source_id, :period_type, :period_start) }).to eq([
        { source: "day_log", minutes: 60, client_source_id: 2, period_type: "month", period_start: Date.new(2026, 11, 1) },
        { source: "day_log", minutes: 30, client_source_id: 2, period_type: "year", period_start: Date.new(2026, 1, 1) }
      ])
    end

    it "refuses a service period that isn't the first day of a month, quarter or year" do
      travel_to(guam.local(2026, 12, 7, 17, 0)) do
        submit_day_log("day-bad-period", "2026-12-07", [ alpha_bookkeeping(30), alpha_bookkeeping(30, period_type: "quarter", period_start: "2026-11-01") ])
      end

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_service_period", "line" => 2)
      expect(in_company { TimekeepingWorkLog.count }).to eq(0)
    end

    it "offers recent clients and comments from the last 90 days only, most recent first, and only active clients" do
      travel_to(guam.local(2026, 12, 5, 17, 0)) { submit_day_log("day-old", "2026-12-01", [ internal_meeting(30, description: "Team sync") ]) }
      expect(response).to have_http_status(:created)
      travel_to(guam.local(2026, 12, 6, 17, 0)) { submit_day_log("day-new", "2026-12-06", [ alpha_bookkeeping(30, description: "Payroll filing") ]) }
      expect(response).to have_http_status(:created)

      travel_to(guam.local(2026, 12, 7, 9, 0)) { get "/api/v1/employee/work_lines", headers: worker_headers }
      suggestions = response.parsed_body.fetch("suggestions")
      expect(suggestions["recent_clients"].map { |row| row["name"] }).to eq([ "Alpha Co", "Internal – Cornerstone" ])
      expect(suggestions["recent_descriptions"]).to eq([ "Payroll filing", "Team sync" ])

      travel_to(guam.local(2027, 3, 3, 9, 0)) { get "/api/v1/employee/work_lines", headers: worker_headers }
      expect(response.parsed_body.dig("suggestions", "recent_descriptions")).to eq([ "Payroll filing" ])

      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["status"] = "archived"
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        refresh_practice_choices!(company, feed)
        get "/api/v1/employee/work_lines", headers: worker_headers
      end
      expect(response.parsed_body.dig("suggestions", "recent_clients").map { |row| row["name"] }).to eq([ "Internal – Cornerstone" ])
    end

    it "is unavailable outside the practice company" do
      in_company { TimekeepingPracticeChoiceSync.where(company_id: company.id).delete_all }

      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        get "/api/v1/employee/work_lines", headers: worker_headers
        expect(response.parsed_body).to include("enabled" => false, "choices" => nil, "sessions" => [], "day_logs" => [])

        submit_day_log("day-off", "2026-12-07", [ { minutes: 30 } ])
      end
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_lines_unavailable")
    end
  end

  describe "splitting a clock session" do
    it "splits a completed session across clients and tasks, keeping the worked time" do
      shift_id = clock_session!("split", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 12, 0),
        practice_choice: { client_id: choice_id("client", 2), category_id: choice_id("category", 10) })

      travel_to(guam.local(2026, 12, 7, 12, 5)) { get "/api/v1/employee/work_lines", headers: worker_headers }
      session = response.parsed_body.fetch("sessions").sole
      expect(session).to include("shift_id" => shift_id, "worked_minutes" => 240, "splittable" => true, "work_log" => nil)
      expect(session.dig("practice_choice", "client_name")).to eq("Alpha Co")

      lines = [
        alpha_bookkeeping(150, task_id: choice_id("task", 20), period_type: "month", period_start: "2026-11-01"),
        internal_meeting(90, description: "Staff meeting")
      ]
      travel_to(guam.local(2026, 12, 7, 12, 6)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "split-1", lines: lines.first(1) }.to_json, headers: worker_headers
      end
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "split_total_mismatch", "expected_minutes" => 240, "submitted_minutes" => 150)

      travel_to(guam.local(2026, 12, 7, 12, 7)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "split-2", lines: lines }.to_json, headers: worker_headers
      end
      expect(response).to have_http_status(:created), response.body
      log = response.parsed_body.fetch("work_log")
      expect(log).to include("kind" => "shift_split", "shift_id" => shift_id, "total_minutes" => 240, "review_status" => "not_required")
      expect(in_company { TimekeepingShift.find(shift_id).worked_seconds }).to eq(4 * 3600)

      travel_to(guam.local(2026, 12, 7, 12, 8)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "split-3", lines: lines }.to_json, headers: worker_headers
      end
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("shift_already_split")
    end

    it "won't split a session that is still open" do
      shift_id = nil
      travel_to(guam.local(2026, 12, 7, 8, 0)) do
        post "/api/v1/employee/clock/in", params: { action_key: "open-in", site_id: @site_id, work_category_id: @category_id }.to_json, headers: worker_headers
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "open-split", lines: [ alpha_bookkeeping(60) ] }.to_json,
          headers: worker_headers
      end

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("shift_not_completed")
    end
  end

  describe "required details on both sides of the cutover" do
    before { set_rules!(required_from: "2026-12-07", task_required: true) }

    it "needs nothing before the required date" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("before-cutover", "2026-12-06", [ { minutes: 60, description: "Filing" } ]) }

      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("work_log", "lines", 0, "missing")).to eq([])
    end

    it "needs a client and a category from the required date, and a task when the category has active tasks" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("on-cutover-1", "2026-12-07", [ internal_meeting(30), { minutes: 60, description: "Filing" } ])
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "work_details_required", "required_from" => "2026-12-07",
                                                "lines" => [ { "line" => 2, "missing" => %w[client category] } ])

        submit_day_log("on-cutover-2", "2026-12-07", [ alpha_bookkeeping(60) ])
        expect(response.parsed_body).to include("code" => "work_details_required", "lines" => [ { "line" => 1, "missing" => [ "task" ] } ])
      end
      expect(in_company { TimekeepingWorkLog.count }).to eq(0)
    end

    it "needs no task for a category without active tasks, or when the task setting is off" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("no-task-category", "2026-12-07", [ internal_meeting(30) ]) }
      expect(response).to have_http_status(:created), response.body

      set_rules!(required_from: "2026-12-07", task_required: false)
      travel_to(guam.local(2026, 12, 7, 9, 5)) { submit_day_log("task-off", "2026-12-07", [ alpha_bookkeeping(60) ]) }
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "Unassigned and the authorized correction" do
    it "lists completed time from the required date that misses details, whatever closed it, and corrects it with the worked time intact" do
      before_shift = clock_session!("before", guam.local(2026, 12, 6, 8, 0), guam.local(2026, 12, 6, 10, 0))
      on_shift = clock_session!("on", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 11, 0))
      complete_shift = clock_session!("complete", guam.local(2026, 12, 7, 13, 0), guam.local(2026, 12, 7, 14, 0),
        practice_choice: { client_id: choice_id("client", 1), category_id: choice_id("category", 11) })

      travel_to(guam.local(2026, 12, 7, 15, 0)) do
        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["unassigned"]).to eq([])

        set_rules!(required_from: "2026-12-07", task_required: true)
        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
      end
      items = response.parsed_body.fetch("unassigned")
      expect(items.map { |item| item["shift_id"] }).to eq([ on_shift ])
      expect(items.map { |item| item["shift_id"] }).not_to include(before_shift, complete_shift)
      item = items.sole
      expect(item).to include("kind" => "shift", "worked_minutes" => 180, "version" => 0, "issues" => [ "missing_details" ], "entry_source" => "phone")
      expect(item["lines"].sole).to include("implicit" => true, "minutes" => 180, "missing" => %w[client category])

      travel_to(guam.local(2026, 12, 7, 15, 5)) do
        post "/api/v1/admin/timekeeping_work_details/shifts/#{on_shift}/lines",
          params: { action_key: "fix-1", expected_version: 0, reason: "Worker confirmed the client", lines: [ alpha_bookkeeping(180) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "work_details_required", "lines" => [ { "line" => 1, "missing" => [ "task" ] } ])

        post "/api/v1/admin/timekeeping_work_details/shifts/#{on_shift}/lines",
          params: { action_key: "fix-2", expected_version: 0, reason: "Worker confirmed the client",
                    lines: [ alpha_bookkeeping(120, task_id: choice_id("task", 20)) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "split_total_mismatch", "expected_minutes" => 180)

        post "/api/v1/admin/timekeeping_work_details/shifts/#{on_shift}/lines",
          params: { action_key: "fix-3", expected_version: 0, reason: "Worker confirmed the client",
                    lines: [ alpha_bookkeeping(120, task_id: choice_id("task", 20)), internal_meeting(60) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("work_log", "corrected")).to be(true)

        post "/api/v1/admin/timekeeping_work_details/shifts/#{on_shift}/lines",
          params: { action_key: "fix-4", expected_version: 0, reason: "Stale screen", lines: [ internal_meeting(180) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("work_log_changed")

        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        expect(response.parsed_body["unassigned"]).to eq([])
      end

      in_company do
        expect(TimekeepingShift.find(on_shift).worked_seconds).to eq(3 * 3600)
        log = TimekeepingWorkLog.find_by!(shift_id: on_shift)
        expect(log.revisions.sole).to have_attributes(author_kind: "reviewer", author_user_id: reviewer.id, reason: "Worker confirmed the client")
        audit = AuditLog.where(action: "timekeeping_work_lines_corrected").sole
        expect(audit.metadata).to include("reason" => "Worker confirmed the client", "shift_id" => on_shift.to_i)
      end
    end

    it "lists a split later caught by the rule, and keeps the reviewer to their own groups and off their own time" do
      shift_id = clock_session!("late", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 9, 0))
      travel_to(guam.local(2026, 12, 7, 9, 5)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "late-split", lines: [ alpha_bookkeeping(60) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)
        set_rules!(required_from: "2026-12-01", task_required: true)

        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        item = response.parsed_body.fetch("unassigned").sole
        expect(item).to include("shift_id" => shift_id, "version" => 1)
        expect(item["lines"].sole).to include("missing" => [ "task" ])

        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(outsider)
        expect(response.parsed_body).to include("reviewer_scope" => false, "unassigned" => [])

        post "/api/v1/admin/timekeeping_work_details/shifts/#{shift_id}/lines",
          params: { action_key: "outsider-fix", expected_version: 1, reason: "x", lines: [ alpha_bookkeeping(60, task_id: choice_id("task", 20)) ] }.to_json,
          headers: staff_headers(outsider)
        expect(response).to have_http_status(:forbidden)
      end
    end

    it "reviews a day log: approval waits until missing details are corrected, and the logged time stays the same" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("review-day", "2026-12-07", [ alpha_bookkeeping(60), { minutes: 30, description: "Misc" } ])
        expect(response).to have_http_status(:created)
      end
      log_id = response.parsed_body.dig("work_log", "id")

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        set_rules!(required_from: "2026-12-07", task_required: false)
        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        expect(response.parsed_body["pending_day_logs"].map { |row| row["work_log_id"] }).to eq([ log_id ])
        expect(response.parsed_body["unassigned"].sole).to include("kind" => "day_log", "work_log_id" => log_id, "total_minutes" => 90)

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("work_details_missing")

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "day-fix-1", expected_version: 1, reason: "Misc was internal", lines: [ alpha_bookkeeping(60), internal_meeting(45) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "day_log_total_changed", "expected_minutes" => 90)

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "day-fix-2", expected_version: 1, reason: "Misc was internal", lines: [ alpha_bookkeeping(60), internal_meeting(30) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("work_log", "version")).to eq(2)

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 2 }.to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("work_log", "review_status")).to eq("approved")
      end

      in_company do
        log = TimekeepingWorkLog.find(log_id)
        expect(log).to have_attributes(total_minutes: 90, current_revision_number: 2, reviewed_by_user_id: reviewer.id)
        expect(log.revisions.order(:revision_number).map(&:author_kind)).to eq(%w[worker reviewer])
        expect(log.revisions.find_by(revision_number: 1).lines.map(&:minutes)).to eq([ 60, 30 ])
        # Profitability reads only the lines in force: the correction, not the superseded submission.
        rows = Timekeeping::WorkLines.profitability_rows(company: company, from: Date.new(2026, 12, 7), to: Date.new(2026, 12, 7))
        expect(rows.map { |row| [ row[:minutes], row[:client_source_id], row[:internal_client] ] }).to eq([ [ 60, 2, false ], [ 30, 1, true ] ])
      end
    end

    it "refuses a settings change from a stale screen and records who changed the rule" do
      set_rules!(required_from: "2026-12-07", task_required: true)
      put "/api/v1/admin/timekeeping_work_details/settings",
        params: { required_from: nil, task_required: false, expected_version: 0 }.to_json, headers: staff_headers(reviewer)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("settings_changed")
      in_company do
        expect(TimekeepingWorkDetailSetting.sole).to have_attributes(required_from: Date.new(2026, 12, 7), task_required: true, version: 1,
                                                                      updated_by_user_id: reviewer.id)
        expect(AuditLog.where(action: "timekeeping_work_detail_settings_updated").count).to eq(1)
      end
    end
  end
end
