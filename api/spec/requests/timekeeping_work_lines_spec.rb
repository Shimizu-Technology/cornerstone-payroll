# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping work lines: Log my day, split sessions and required details", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include PeriodOwnershipFenceHelpers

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
    ENV[DemoOutbound::ENV_KEY] = "ana@demo-lines.example,ben@demo-lines.example"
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
      log_id = response.parsed_body.dig("work_log", "id").to_i
      expect(rows).to all(include(work_log_id: log_id, shift_id: nil, revision_number: 1, review_status: "pending"))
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

  describe "reviewer writes under the period ownership fence (p3.16)" do
    # A native_active fence from Dec 16 leaves Dec 7 with the external writer.
    def fence_from_dec16!
      force_fence!(company, org_admin, state: "native_active", effective_on: Date.new(2026, 12, 16))
    end

    it "refuses a reviewer's shift correction on a date the native writer doesn't own" do
      shift_id = clock_session!("fenced", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 11, 0))
      travel_to(guam.local(2026, 12, 7, 15, 0)) do
        set_rules!(required_from: "2026-12-07", task_required: true)
        fence_from_dec16!
        post "/api/v1/admin/timekeeping_work_details/shifts/#{shift_id}/lines",
          params: { action_key: "fenced-fix", expected_version: 0, reason: "Worker confirmed the client",
                    lines: [ alpha_bookkeeping(120, task_id: choice_id("task", 20)), internal_meeting(60) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end
      in_company { expect(TimekeepingWorkLog.where(shift_id: shift_id)).to be_empty }
    end

    it "refuses a reviewer's day-log correction and approval on a date the native writer doesn't own" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("fenced-day", "2026-12-07", [ alpha_bookkeeping(60), internal_meeting(30) ])
        expect(response).to have_http_status(:created), response.body
      end
      log_id = response.parsed_body.dig("work_log", "id")

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        fence_from_dec16!
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "fenced-day-fix", expected_version: 1, reason: "Swap", lines: [ internal_meeting(60), alpha_bookkeeping(30) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end
      in_company { expect(TimekeepingWorkLog.find(log_id)).to have_attributes(current_revision_number: 1, reviewed_by_user_id: nil) }
    end
  end

  describe "who reviews a day log" do
    before { set_rules!(required_from: "2026-12-01", task_required: false) }

    it "lets a worker assigned later back-fill a recent day, and a reviewer approves and corrects it" do
      # The assignment began on 2026-12-05, after the work date.
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("backfill", "2026-12-01", [ alpha_bookkeeping(60), internal_meeting(30) ]) }
      expect(response).to have_http_status(:created), response.body
      log_id = response.parsed_body.dig("work_log", "id")

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        expect(response.parsed_body["pending_day_logs"].map { |row| row["work_log_id"] }).to eq([ log_id ])

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "backfill-fix", expected_version: 1, reason: "Moved the meeting", lines: [ alpha_bookkeeping(45), internal_meeting(45) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:created), response.body

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 2 }.to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "refuses a day log from a worker with no review group, then or now, so none can be left unreviewable" do
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: nil, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body

      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("no-group", "2026-12-07", [ alpha_bookkeeping(60) ]) }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "review_group_required")
      expect(response.parsed_body["error"]).to match(/review group/i)
      expect(in_company { TimekeepingWorkLog.count }).to eq(0)
    end

    it "still replays a submission whose work date has since left the 31-day window" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("late-retry", "2026-11-10", [ alpha_bookkeeping(60) ]) }
      expect(response).to have_http_status(:created), response.body
      log_id = response.parsed_body.dig("work_log", "id")

      travel_to(guam.local(2026, 12, 12, 9, 0)) { submit_day_log("late-retry", "2026-11-10", [ alpha_bookkeeping(60) ]) }
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("work_log", "id")).to eq(log_id)

      travel_to(guam.local(2026, 12, 12, 9, 1)) { submit_day_log("late-new", "2026-11-10", [ alpha_bookkeeping(60) ]) }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_work_date")
    end

    it "answers a reviewer outside every group with 403 whether or not the day log exists" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("enumerate", "2026-12-07", [ alpha_bookkeeping(60) ]) }
      real_id = response.parsed_body.dig("work_log", "id")

      [ real_id, "999999999", "not-an-id" ].each do |id|
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(outsider)
        expect(response).to have_http_status(:forbidden), "approve #{id}: #{response.body}"
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{id}/lines",
          params: { action_key: "enum-#{id}", expected_version: 1, reason: "x", lines: [ alpha_bookkeeping(60) ] }.to_json, headers: staff_headers(outsider)
        expect(response).to have_http_status(:forbidden), "correct #{id}: #{response.body}"
      end

      post "/api/v1/admin/timekeeping_work_details/day_logs/999999999/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:not_found)
    end

    it "won't approve while work lines are unavailable, as a correction won't either" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("unavailable", "2026-12-07", [ alpha_bookkeeping(60) ]) }
      log_id = response.parsed_body.dig("work_log", "id")
      in_company { TimekeepingPracticeChoiceSync.where(company_id: company.id).delete_all }

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
      end
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_lines_unavailable")
      expect(in_company { TimekeepingWorkLog.find(log_id).review_status }).to eq("pending")
    end

    it "marks a dual-role reviewer's own items as blocked, and refuses to act on them" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("own", "2026-12-07", [ alpha_bookkeeping(60) ]) }
      log_id = response.parsed_body.dig("work_log", "id")
      in_company { link.update_columns(user_id: reviewer.id) }

      travel_to(guam.local(2026, 12, 7, 10, 0)) { get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer) }
      expect(response.parsed_body["pending_day_logs"].sole).to include("work_log_id" => log_id, "self_review_blocked" => true)

      post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("self_review_forbidden")
    end
  end

  describe "telling a company why it has no work details" do
    it "flags an unset practice company only for a live, non-demo company, never for a demo company or a client company" do
      review = Timekeeping::WorkLines::Review.new
      other_org = create(:organization)
      live = create(:company, organization: other_org, name: "Live Co", payroll_environment: "live", demo: false)
      expect(live.live_payroll?).to be(true)
      expect(review.send(:practice_company_unset?, live)).to be(true)

      # A demo company in the same unset organization is not told to pick a practice company.
      demo = create(:company, organization: other_org, name: "Demo Co", payroll_environment: "live", demo: true,
        subdomain_slug: "unset-demo-#{SecureRandom.hex(3)}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "unset-demo" })
      expect(review.send(:practice_company_unset?, demo)).to be(false)

      # Once the organization has a practice company, the others are just client companies.
      ClientProfitabilitySetting.create!(organization: other_org, practice_company: live)
      client = create(:company, organization: other_org, name: "Client Co", payroll_environment: "live", demo: false)
      expect(review.send(:practice_company_unset?, live)).to be(false)
      expect(review.send(:practice_company_unset?, client)).to be(false)
    end
  end

  describe "the review window and what it can drop" do
    def work_details(as: reviewer, **params)
      get "/api/v1/admin/timekeeping_work_details", params: params, headers: staff_headers(as)
      response.parsed_body
    end

    it "starts at the required date (at most a year back), else the last 62 days, and honors from and to" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        expect(work_details["window"]).to eq("from" => "2026-10-06", "to" => "2026-12-07")
        set_rules!(required_from: "2026-11-20", task_required: false)
        expect(work_details["window"]).to eq("from" => "2026-11-20", "to" => "2026-12-07")
        expect(work_details["unassigned_truncated"]).to be(false)
        set_rules!(required_from: "2024-01-01", task_required: false)
        expect(work_details["window"]).to eq("from" => "2025-12-07", "to" => "2026-12-07")
        expect(work_details["unassigned_truncated"]).to be(true)
        expect(work_details(from: "2026-12-01", to: "2026-12-05")["window"]).to eq("from" => "2026-12-01", "to" => "2026-12-05")
        set_rules!(required_from: "2027-03-01", task_required: false)
        expect(work_details["window"]).to eq("from" => "2026-12-07", "to" => "2026-12-07")
        expect(work_details(from: "2026-12-07", to: "2026-12-01")).to include("code" => "invalid_window")
      end
    end

    it "lists the oldest overdue time first, and says when the item limit cut the list" do
      stub_const("Timekeeping::WorkLines::Review::ITEM_LIMIT", 2)
      set_rules!(required_from: "2026-12-05", task_required: false)
      oldest = clock_session!("old", guam.local(2026, 12, 5, 8, 0), guam.local(2026, 12, 5, 9, 0))
      middle = clock_session!("mid", guam.local(2026, 12, 6, 8, 0), guam.local(2026, 12, 6, 9, 0))
      clock_session!("new", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 9, 0))

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        body = work_details
        expect(body["unassigned"].map { |item| item["shift_id"] }).to eq([ oldest, middle ])
        expect(body["unassigned_truncated"]).to be(true)

        narrow = work_details(from: "2026-12-07", to: "2026-12-07")
        expect(narrow["unassigned"].size).to eq(1)
        expect(narrow["unassigned_truncated"]).to be(true), "required from 12-05 predates the window"
      end
    end

    it "reads only the reviewer's own groups before any limit, so another group's time never crowds theirs out" do
      stub_const("Timekeeping::WorkLines::Review::SHIFT_SCAN_LIMIT", 1)
      set_rules!(required_from: "2026-12-05", task_required: false)
      other = in_company { create(:employee, company: company, first_name: "Omar", last_name: "Other") }
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Other Team", code: "OTH" }.to_json, headers: staff_headers(org_admin)
      other_group_id = response.parsed_body.dig("review_group", "id")
      put "/api/v1/admin/timekeeping_assignments/workers/#{other.id}",
        params: { review_group_id: other_group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      in_company do
        subject_row = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: other.id)
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        TimekeepingShift.create!(
          company: company, clock_subject: subject_row, module_switch: activation, status: "completed", entry_source: "phone",
          clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5), workweek_started_on: Date.new(2026, 11, 29),
          clocked_in_at: guam.local(2026, 12, 5, 7, 30).utc, clocked_out_at: guam.local(2026, 12, 5, 8, 30).utc, timezone: "Pacific/Guam",
          worked_seconds: 3600, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
      end
      mine = clock_session!("mine", guam.local(2026, 12, 6, 8, 0), guam.local(2026, 12, 6, 9, 0))

      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        body = work_details
        expect(body["unassigned"].map { |item| item["shift_id"] }).to eq([ mine ])
        expect(body["unassigned_truncated"]).to be(false)
      end
    end

    it "keeps a split whose session time changed listed with no required date, or one after the work date" do
      shift_id = clock_session!("changed", guam.local(2026, 12, 5, 8, 0), guam.local(2026, 12, 5, 10, 0))
      travel_to(guam.local(2026, 12, 5, 10, 5)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "changed-split", lines: [ alpha_bookkeeping(120) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body
      end
      in_company do
        shift = TimekeepingShift.find(shift_id)
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: shift.clock_subject, employee: employee, shift: shift, module_switch: activation,
          review_group_id: @group_id, actor_user: reviewer, revision_number: 1,
          corrected_clocked_in_at: shift.clocked_in_at, corrected_clocked_out_at: shift.clocked_in_at + 90.minutes,
          corrected_clock_in_work_date: shift.clock_in_work_date, corrected_clock_out_work_date: shift.clock_in_work_date,
          corrected_workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam", corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 5400, reason: "Left early", action_key: "left-early",
          request_fingerprint: "d" * 64, recorded_at: Time.current
        )
      end

      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        expect(work_details["rules"]["required_from"]).to be_nil
        item = work_details["unassigned"].sole
        expect(item).to include("shift_id" => shift_id, "issues" => [ "split_total_changed" ], "worked_minutes" => 90, "total_minutes" => 90)

        set_rules!(required_from: "2026-12-06", task_required: false)
        expect(work_details(from: "2026-12-01")["unassigned"].sole).to include("shift_id" => shift_id, "issues" => [ "split_total_changed" ])
      end
    end
  end

  describe "retired choices on a correction" do
    it "lets a reviewer keep an archived choice already on the work while fixing another line" do
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("retired", "2026-12-07", [ alpha_bookkeeping(60), { minutes: 30, description: "No details yet" } ])
        expect(response).to have_http_status(:created), response.body
      end
      log_id = response.parsed_body.dig("work_log", "id")
      set_rules!(required_from: "2026-12-01", task_required: false)

      feed = work_choices_feed(revision: "rev-retired")
      feed["clients"].find { |row| row["id"] == 2 }["status"] = "archived"
      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        refresh_practice_choices!(company, feed)
        get "/api/v1/admin/timekeeping_work_details", headers: staff_headers(reviewer)
        expect(response.parsed_body["unassigned"].sole["lines"].first.dig("client", "status")).to eq("archived")

        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "retired-fix", expected_version: 1, reason: "Fix line 2", lines: [ alpha_bookkeeping(60), internal_meeting(30) ] }.to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("work_log", "lines").map { |line| line.dig("client", "name") }).to eq([ "Alpha Co", "Internal – Cornerstone" ])
      end
    end

    it "refuses a retired client picked fresh on a correction" do
      set_rules!(required_from: "2026-12-01", task_required: false)
      travel_to(guam.local(2026, 12, 7, 9, 0)) { submit_day_log("fresh", "2026-12-07", [ internal_meeting(60) ]) }
      log_id = response.parsed_body.dig("work_log", "id")
      feed = work_choices_feed(revision: "rev-fresh")
      feed["clients"].find { |row| row["id"] == 2 }["status"] = "archived"

      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        refresh_practice_choices!(company, feed)
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: "fresh-1", expected_version: 1, reason: "Wrong client", lines: [ alpha_bookkeeping(60) ] }.to_json,
          headers: staff_headers(reviewer)
      end
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_choice_retired")
    end
  end

  describe "reviewer action keys" do
    let!(:second_employee) { in_company { create(:employee, company: company, first_name: "Ben", last_name: "Reyes", email: "ben@demo-lines.example") } }
    let!(:second_worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_wl_worker_2", email: "ben@demo-lines.example") }
    let!(:second_link) do
      in_company { EmployeeAccountLink.create!(company: company, employee: second_employee, user: second_worker, status: "active", activated_at: 2.days.ago) }
    end

    before do
      put "/api/v1/admin/timekeeping_assignments/workers/#{second_employee.id}",
        params: { review_group_id: @group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end

    def second_worker_headers
      bearer(second_worker.clerk_id, azp: origin, fva: [ 0, 0 ], two_factor_enabled: true)
        .merge("X-Employee-Link-Id" => second_link.id.to_s, "Origin" => origin, "CONTENT_TYPE" => "application/json")
    end

    def log_ids
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("first-worker", "2026-12-07", [ alpha_bookkeeping(60) ])
        first = response.parsed_body.dig("work_log", "id")
        post "/api/v1/employee/work_lines/day_logs", params: { action_key: "second-worker", work_date: "2026-12-07", lines: [ alpha_bookkeeping(60) ] }.to_json,
          headers: second_worker_headers
        expect(response).to have_http_status(:created), response.body
        [ first, response.parsed_body.dig("work_log", "id") ]
      end
    end

    def correct(log_id, key)
      travel_to(guam.local(2026, 12, 7, 10, 0)) do
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{log_id}/lines",
          params: { action_key: key, expected_version: 1, reason: "Re-checked", lines: [ internal_meeting(60) ] }.to_json, headers: staff_headers(reviewer)
      end
    end

    it "refuses a key the reviewer already used for another worker's time" do
      first, second = log_ids
      correct(first, "shared-key")
      expect(response).to have_http_status(:created), response.body

      correct(second, "shared-key")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_log_key_reused")
    end

    it "answers the unique-index race on that key with the same conflict, not a 500" do
      first, second = log_ids
      correct(first, "raced-key")
      expect(response).to have_http_status(:created), response.body
      # The second request doesn't see the first's revision (as when both start together), so the database index decides.
      allow_any_instance_of(Timekeeping::WorkLines::Review).to receive(:replay).and_return(nil) # rubocop:disable RSpec/AnyInstance

      correct(second, "raced-key")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_log_key_reused")
      expect(in_company { TimekeepingWorkLog.find(second).current_revision_number }).to eq(1)
    end
  end

  describe "profitability rows" do
    it "tell approved from pending day logs and carry the log, shift and revision" do
      set_rules!(required_from: "2026-12-01", task_required: false)
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        submit_day_log("prof-a", "2026-12-06", [ internal_meeting(60) ])
        @approved_id = response.parsed_body.dig("work_log", "id")
        submit_day_log("prof-b", "2026-12-07", [ internal_meeting(30) ])
        @pending_id = response.parsed_body.dig("work_log", "id")
        post "/api/v1/admin/timekeeping_work_details/day_logs/#{@approved_id}/approve", params: { expected_version: 1 }.to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
      end
      shift_id = clock_session!("prof-shift", guam.local(2026, 12, 7, 12, 0), guam.local(2026, 12, 7, 13, 0))
      travel_to(guam.local(2026, 12, 7, 13, 5)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: shift_id, action_key: "prof-split", lines: [ alpha_bookkeeping(60) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body
      end
      split_id = response.parsed_body.dig("work_log", "id")

      rows = in_company { Timekeeping::WorkLines.profitability_rows(company: company, from: Date.new(2026, 12, 1), to: Date.new(2026, 12, 31)) }
      by_log = rows.index_by { |row| row[:work_log_id] }
      expect(by_log[@approved_id.to_i]).to include(source: "day_log", review_status: "approved", shift_id: nil, revision_number: 1)
      expect(by_log[@pending_id.to_i]).to include(source: "day_log", review_status: "pending", shift_id: nil, revision_number: 1)
      expect(by_log[split_id.to_i]).to include(source: "shift_split", review_status: "pending", shift_id: shift_id.to_i, revision_number: 1)
    end
  end

  describe "with the Tax Practice timekeeping master on (p4.05)" do
    include NativeClockMasterHelpers

    before { RlsDatabase.reset_isolated_runtime_cache! }
    after { RlsDatabase.reset_isolated_runtime_cache! }

    let!(:native) do
      as_tax_staff(organization) do
        internal, = TaxClient.find_or_create_internal(organization)
        client = TaxClient.create!(organization: organization, client_type: "business", business_name: "Native Harbor Co")
        type = PracticeServiceType.create!(organization: organization, name: "Monthly books")
        task = type.tasks.create!(organization: organization, name: "Close the month")
        { internal: internal, client: client, type: type, task: task }
      end
    end

    def native_choice_id(kind, record)
      in_company do
        TimekeepingPracticeChoice.find_by!(company_id: company.id, source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE, kind: kind,
          source_id: record.id).id.to_s
      end
    end

    def stored_native_ids
      in_company do
        TimekeepingWorkLine.order(:work_log_id, :position).pluck(:client_source_id, :native_tax_client_id, :native_category_id, :native_task_id)
      end
    end

    it "offers only Tax Practice choices and records their native IDs on each new line when it is inserted" do
      native_clock_master_on!(organization)
      TimekeepingNativePracticeChoicesSyncJob.perform_now(organization.id)

      travel_to(guam.local(2026, 12, 7, 9, 0)) { get "/api/v1/employee/work_lines", headers: worker_headers }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("choices", "clients").pluck("name")).to contain_exactly(native[:internal].display_name, "Native Harbor Co")
      expect(response.parsed_body.dig("choices", "categories").pluck("name", "has_active_tasks")).to eq([ [ "Monthly books", true ] ])

      lines = [
        { minutes: 60, client_id: native_choice_id("client", native[:client]), category_id: native_choice_id("category", native[:type]),
          task_id: native_choice_id("task", native[:task]) },
        # Tax Practice has no internal categories, so any of its categories fits the internal client.
        { minutes: 30, client_id: native_choice_id("client", native[:internal]), category_id: native_choice_id("category", native[:type]) }
      ]
      travel_to(guam.local(2026, 12, 7, 17, 0)) { submit_day_log("native-1", "2026-12-07", lines) }
      expect(response).to have_http_status(:created), response.body
      expect(stored_native_ids).to eq([
        [ native[:client].id, native[:client].id, native[:type].id, native[:task].id ],
        [ native[:internal].id, native[:internal].id, native[:type].id, nil ]
      ])

      # A Cornerstone Tax choice is no longer accepted for new time.
      travel_to(guam.local(2026, 12, 7, 17, 5)) { submit_day_log("legacy-after", "2026-12-06", [ alpha_bookkeeping(30) ]) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("work_choice_retired")
      expect(in_company { TimekeepingWorkLine.count }).to eq(2)
    end

    it "keeps recording Cornerstone Tax choices, without native IDs, while the switch is off" do
      TimekeepingNativePracticeChoicesSyncJob.perform_now(organization.id)
      travel_to(guam.local(2026, 12, 7, 17, 0)) { submit_day_log("legacy-off", "2026-12-07", [ alpha_bookkeeping(30) ]) }

      expect(response).to have_http_status(:created), response.body
      expect(stored_native_ids).to eq([ [ 2, nil, nil, nil ] ])
      expect(in_company { TimekeepingPracticeChoice.where(source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE).count }).to eq(0)
    end
  end
end
