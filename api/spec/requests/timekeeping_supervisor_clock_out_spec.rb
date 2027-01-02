# frozen_string_literal: true

require "rails_helper"

# Phase 2, piece 1: a time supervisor clocks out a team member who forgot,
# with the time they stopped and a reason. Only in their own review groups,
# never for themselves (linked or not), never in a locked period or under a
# payroll that is approved or finished, and never from View As or Sign in as.
RSpec.describe "Time supervisor clocks out a forgotten shift", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization, name: "Tide Clock Demo Co", payroll_environment: "live", demo: true,
      subdomain_slug: "tide-clock-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tide-clock-demo" })
  end
  let!(:other_org_company) do
    create(:company,
      organization: other_organization, name: "Other Clock Demo Co", payroll_environment: "live", demo: true,
      subdomain_slug: "other-clock-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-clock-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_tco_admin")
  end
  let(:staff_reviewer) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Lee Staff", clerk_id: "user_tco_staff")
  end
  let(:other_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_org_company, name: "Otto Admin", clerk_id: "user_tco_other_admin")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.tco@demo-clock.example", clerk_id: "user_tco_supervisor")
  end
  let(:second_supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Tina Second",
      email: "tina.tco@demo-clock.example", clerk_id: "user_tco_second")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor", employment_type: "hourly") }
  # Tina also works here, with no login link: her record only carries her email.
  let(:employee_t) do
    create(:employee, company: company, department: nil, first_name: "Tina", last_name: "Second", employment_type: "hourly",
      email: "tina.tco@demo-clock.example")
  end
  let(:other_employee) { create(:employee, company: other_org_company, department: nil, first_name: "Olga", last_name: "Reyes", employment_type: "hourly") }

  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.tco@demo-clock.example", clerk_id: "user_tco_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.tco@demo-clock.example", clerk_id: "user_tco_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    saved_frontend = ENV["FRONTEND_URL"]
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben sam tina clientm clientv acct].map { |name| "#{name}.tco@demo-clock.example" }.join(",")
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    travel_to(guam.local(2026, 12, 6, 7, 30))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
    ENV["FRONTEND_URL"] = saved_frontend
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
    end
    TenantScope.with_company(other_org_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_org_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: other_org_admin, expected_id: nil)
    end

    CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: second_supervisor, company: company, granted_by: org_admin)
  end

  def headers_for(user, target_company: company, extra: {}, token: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id, **token)).merge(extra)
  end

  def worker_headers(user, link)
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def at(hour, minute = 0, day: 6)
    guam.local(2026, 12, day, hour, minute).iso8601
  end

  # North: Ana, Sam's own record and Tina's unlinked one; South: Ben. Both
  # supervisors (and Lee, as staff) review North only. Ana, Ben and Sam clock
  # in at 08:00 and forget to clock out; Tina's shift is opened by Lee.
  def setup_open_shifts!
    ids = {}
    travel_to guam.local(2026, 12, 6, 7, 0) do
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Harbor Yard", code: "HY" }.to_json, headers: headers_for(org_admin)
      ids[:site] = response.parsed_body.dig("site", "id")
      post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Kitchen", code: "KT" }.to_json, headers: headers_for(org_admin)
      ids[:category] = response.parsed_body.dig("work_category", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "North", code: "N" }.to_json, headers: headers_for(org_admin)
      ids[:north] = response.parsed_body.dig("review_group", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "South", code: "S" }.to_json, headers: headers_for(org_admin)
      ids[:south] = response.parsed_body.dig("review_group", "id")

      { employee_a => ids[:north], employee_s => ids[:north], employee_t => ids[:north], employee_b => ids[:south] }.each do |employee, group_id|
        put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
          params: { review_group_id: group_id, site_ids: [ ids[:site] ], primary_site_id: ids[:site], work_category_ids: [ ids[:category] ] }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:ok), response.body
      end
      [ supervisor, second_supervisor, staff_reviewer ].each do |reviewer|
        post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:north]}/reviewers",
          params: { user_id: reviewer.id }.to_json, headers: headers_for(org_admin)
        expect(response).to have_http_status(:created), response.body
      end
    end

    travel_to guam.local(2026, 12, 6, 8, 0) do
      { a: [ worker_a, link_a ], b: [ worker_b, link_b ], s: [ supervisor, link_s ] }.each do |key, (user, link)|
        post "/api/v1/employee/clock/in",
          params: { action_key: "tco-#{key}-in", site_id: ids[:site], work_category_id: ids[:category] }.to_json,
          headers: worker_headers(user, link)
        expect(response).to have_http_status(:created), response.body
        ids[:"shift_#{key}"] = response.parsed_body.dig("shift", "id")
      end
      post "/api/v1/admin/timekeeping_team/staff_assisted_clock_ins",
        params: { employee_id: employee_t.id, action_key: "tco-t-in", clocked_in_at: at(8), reason: "Opened the kitchen" }.to_json,
        headers: headers_for(staff_reviewer)
      expect(response).to have_http_status(:created), response.body
      ids[:shift_t] = response.parsed_body.dig("shift", "id")
    end
    ids
  end

  def clock_out(user, employee:, shift_id:, at:, key:, reason: "Forgot to clock out; left at 1", target_company: company, **header_options)
    post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_id}/clock_out",
      params: { employee_id: employee.id, action_key: key, clocked_out_at: at, reason: reason }.to_json,
      headers: headers_for(user, target_company: target_company, **header_options)
  end

  def open_shift?(shift_id)
    TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).clocked_out_at.nil? }
  end

  it "closes the shift at the time given, ends the open lunch with it, keeps the history, and shows the worker who and why" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 12, 0) do
      post "/api/v1/employee/clock/breaks/start", params: { action_key: "tco-a-lunch", break_type: "unpaid_meal" }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created), response.body
    end

    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12, 30), key: "tco-out-a")
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include("action" => "staff_assisted_clock_out", "corrected" => true, "actor_name" => "Sam Supervisor",
        "reason" => "Forgot to clock out; left at 1")
      # 08:00 to 12:30 with the lunch from 12:00 still open: it ends at the clock-out and, like the
      # worker's own clock-out, a lunch under the company's limit is unpaid at any length.
      expect(body["shift"]).to include("status" => "completed", "worked_seconds" => 4 * 3600)

      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(ids[:shift_a])
        lunch = shift.breaks.sole
        expect(lunch).to have_attributes(break_type: "unpaid_meal", status: "completed", paid: false, fully_relieved: true,
          meal_relief_source: "company_policy")
        expect(shift.shift_exceptions).to be_empty
        expect(lunch.ended_at).to eq(Time.zone.parse(at(12, 30)))
        recovery = TimekeepingRecoveryEvent.where(company_id: company.id, shift_id: shift.id).sole
        expect(recovery).to have_attributes(recovery_kind: "missed_clock_out", actor_user_id: supervisor.id, reason: "Forgot to clock out; left at 1")
        expect(recovery.changes_summary).to include("before" => { "status" => "on_break", "clocked_out_at" => nil },
          "summary" => "Supervisor clocked the worker out at a corrected time")
        # The worker's own clock-in stays as it was; the clock-out is the supervisor's.
        expect(shift.punches.order(:occurred_at).pluck(:punch_type, :actor_user_id, :capture_channel))
          .to eq([ [ "clock_in", worker_a.id, "phone" ], [ "clock_out", supervisor.id, "manual_recovery" ] ])
        expect(lunch.end_action_key).to be_present
        log = AuditLog.where(company_id: company.id, action: "timekeeping_shift#staff_assisted_clock_out").sole
        expect(log).to have_attributes(user_id: supervisor.id)
        expect(log.metadata).to include("reason" => "Forgot to clock out; left at 1", "review_group_id" => ids[:north])
      end

      get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      recoveries = response.parsed_body.fetch("recent_shifts").find { |row| row["id"] == ids[:shift_a] }.fetch("recoveries")
      expect(recoveries.sole).to include("actor_name" => "Sam Supervisor", "reason" => "Forgot to clock out; left at 1",
        "recovery_kind" => "missed_clock_out")

      # The same key replays the saved answer; nothing new is written.
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12, 30), key: "tco-out-a")
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    end
  end

  def start_break!(user, link, type, hour, minute = 0, key:)
    travel_to guam.local(2026, 12, 6, hour, minute) do
      post "/api/v1/employee/clock/breaks/start", params: { action_key: key, break_type: type }.to_json, headers: worker_headers(user, link)
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "a break left open (lunches unpaid at any length, short breaks paid)" do
    it "keeps a lunch over the company's limit paid until reviewed, and flags the shift for the reviewer" do
      ids = setup_open_shifts!
      start_break!(worker_a, link_a, "unpaid_meal", 9, key: "tco-a-long-lunch")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12), key: "tco-out-long")
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(4 * 3600)
      end
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(ids[:shift_a])
        expect(shift.breaks.sole).to have_attributes(paid: true, fully_relieved: nil, meal_relief_source: nil, duration_seconds: 3 * 3600)
        # History names the reviewer's channel for the break's end, not the phone that started it.
        expect(shift.breaks.sole.end_capture_channel).to eq("manual_recovery")
        review = shift.shift_exceptions.sole
        expect(review).to have_attributes(exception_type: "long_break_review", capture_channel: "manual_recovery", actor_user_id: supervisor.id)
        expect(review.metadata).to include("break_id" => shift.breaks.sole.id.to_s, "threshold_seconds" => 90 * 60)
      end
      # Review shifts shows it as a shift with something to settle, so it isn't approved in one click.
      travel_to guam.local(2026, 12, 6, 17, 5) do
        get "/api/v1/supervisor/timekeeping_reviews", params: { status: "all" }, headers: headers_for(supervisor)
        expect(response).to have_http_status(:ok), response.body
        row = response.parsed_body["shifts"].find { |item| item["id"] == ids[:shift_a].to_s }
        expect(row["has_exceptions"]).to be(true)
        expect(row["exceptions"].pluck("exception_type")).to include("long_break_review")
      end
    end

    it "writes one review when the same clock-out is sent again" do
      ids = setup_open_shifts!
      start_break!(worker_a, link_a, "unpaid_meal", 9, key: "tco-a-replay-lunch")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        2.times do
          clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12), key: "tco-out-replay")
          expect(response).to have_http_status(:ok), response.body
        end
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftException.where(company_id: company.id, shift_id: ids[:shift_a], exception_type: "long_break_review").count).to eq(1)
      end
    end

    it "closes a lunch of exactly the limit unpaid, with nothing to review" do
      ids = setup_open_shifts!
      start_break!(worker_a, link_a, "unpaid_meal", 9, key: "tco-a-exact-lunch")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(10, 30), key: "tco-out-exact")
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(3600)
      end
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(ids[:shift_a])
        expect(shift.breaks.sole).to have_attributes(paid: false, fully_relieved: true, duration_seconds: 90 * 60)
        expect(shift.shift_exceptions).to be_empty
      end
    end

    it "keeps an unanswered lunch paid where the company asks the lunch question, as at the worker's own clock-out" do
      ids = setup_open_shifts!
      BreakPolicyHelpers.policy_settings!(company, meal_relief_question: true)
      start_break!(worker_a, link_a, "unpaid_meal", 12, key: "tco-a-asked-lunch")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12, 30), key: "tco-out-asked")
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq((4 * 3600) + (30 * 60))
      end
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(ids[:shift_a])
        expect(shift.breaks.sole).to have_attributes(paid: true, fully_relieved: nil, meal_relief_source: nil)
        expect(shift.shift_exceptions).to be_empty
      end
    end

    it "tells the page the company's break limits, so the clock-out can say how an open break is paid" do
      setup_open_shifts!
      travel_to guam.local(2026, 12, 6, 12, 0) do
        get "/api/v1/supervisor/whos_working", headers: headers_for(supervisor)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include(
          "long_break_limits" => { "paid_rest" => 30 * 60, "unpaid_meal" => 90 * 60, "on_duty_meal" => 90 * 60 },
          "meal_relief_question" => false
        )
      end
    end

    it "keeps a short break paid" do
      ids = setup_open_shifts!
      TenantScope.with_company(company.id) do
        TimekeepingKioskSetting.find_or_initialize_by(company: company).update!(break_types: TimekeepingBreak::BREAK_TYPES)
      end
      start_break!(worker_a, link_a, "paid_rest", 12, key: "tco-a-rest")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12, 10), key: "tco-out-rest")
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq((4 * 3600) + 600)
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.find(ids[:shift_a]).breaks.sole).to have_attributes(paid: true, duration_seconds: 600)
      end
    end

    it "applies the same rule when staff clock someone out" do
      ids = setup_open_shifts!
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:south]}/reviewers",
        params: { user_id: staff_reviewer.id }.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      start_break!(worker_a, link_a, "unpaid_meal", 12, key: "tco-a-staff-lunch")
      start_break!(worker_b, link_b, "unpaid_meal", 9, key: "tco-b-staff-lunch")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: { employee_id: employee_a.id, shift_id: ids[:shift_a], action_key: "tco-staff-out-a", clocked_out_at: at(12, 45), reason: "Left at 12:45" }.to_json,
          headers: headers_for(staff_reviewer)
        expect(response).to have_http_status(:ok), response.body
        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: { employee_id: employee_b.id, shift_id: ids[:shift_b], action_key: "tco-staff-out-b", clocked_out_at: at(12), reason: "Left at noon" }.to_json,
          headers: headers_for(staff_reviewer)
        expect(response).to have_http_status(:ok), response.body
      end
      TenantScope.with_company(company.id) do
        under = TimekeepingShift.find(ids[:shift_a])
        expect(under.breaks.sole).to have_attributes(paid: false, fully_relieved: true, duration_seconds: 45 * 60)
        expect(under.worked_seconds).to eq(4 * 3600)
        recovery = TimekeepingRecoveryEvent.where(company_id: company.id, shift_id: under.id).sole
        expect(recovery.changes_summary["summary"]).to eq("Staff clocked the worker out at a corrected time")

        over = TimekeepingShift.find(ids[:shift_b])
        expect(over.breaks.sole).to have_attributes(paid: true, fully_relieved: nil)
        expect(over.shift_exceptions.sole).to have_attributes(exception_type: "long_break_review", actor_user_id: staff_reviewer.id)
      end
    end
  end

  it "lets one of two supervisors win and tells the other the shift is already closed" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-race-1")
      expect(response).to have_http_status(:ok), response.body
      clock_out(second_supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(14), key: "tco-race-2")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "shift_not_active", "error" => "This shift was already clocked out. Refresh to see it.")
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.find(ids[:shift_a]).clocked_out_at).to eq(Time.zone.parse(at(13)))
      end
    end
  end

  it "refuses a worker outside the supervisor's review groups and another company" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_b, shift_id: ids[:shift_b], at: at(13), key: "tco-south")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "review_group_unauthorized",
        "error" => "You are not assigned to this worker's review group for that time.")
      expect(open_shift?(ids[:shift_b])).to be(true)

      # Another company, named in the header: refused before anything is read there.
      clock_out(supervisor, employee: other_employee, shift_id: ids[:shift_a], at: at(13), key: "tco-other", target_company: other_org_company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("company_context_unavailable")

      # Another company's worker sent under this company: no such worker here.
      clock_out(supervisor, employee: other_employee, shift_id: ids[:shift_a], at: at(13), key: "tco-other-2")
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("employee_not_found")

      # A shift that isn't this worker's is never closed through them.
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_b], at: at(13), key: "tco-wrong-shift")
      expect(response).to have_http_status(:not_found)
      expect(open_shift?(ids[:shift_b])).to be(true)

      # A worker, client manager, client viewer or other firm login can't use the supervisor route at all.
      post "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_b]}/clock_out",
        params: { employee_id: employee_b.id, action_key: "tco-self-worker", clocked_out_at: at(13), reason: "Me" }.to_json,
        headers: headers_for(worker_b)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("time_supervisor_required")
      client_manager = create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
        email: "clientm.tco@demo-clock.example", clerk_id: "user_tco_client_mgr")
      client_viewer = create(:user, role: :client, client_access_level: "viewer", organization: organization, company: company,
        email: "clientv.tco@demo-clock.example", clerk_id: "user_tco_client_view")
      accountant = create(:user, role: :accountant, organization: organization, company: company,
        email: "acct.tco@demo-clock.example", clerk_id: "user_tco_accountant")
      [ client_manager, client_viewer, accountant ].each do |user|
        CompanyAssignment.create!(user: user, company: company, granted_by: org_admin)
        clock_out(user, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-not-supervisor-#{user.id}")
        expect(response).to have_http_status(:forbidden), "#{user.role}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("time_supervisor_required")
      end
      expect(open_shift?(ids[:shift_a])).to be(true)
      expect(open_shift?(ids[:shift_b])).to be(true)
    end
  end

  it "refuses a supervisor taken out of the review group or off the company" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 16, 0) do
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:north]}/reviewers/#{supervisor.id}/revoke", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-removed-group")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "reviewer_scope_required",
        "error" => "You are not assigned to any timekeeping review group for this company.")

      CompanyAssignment.where(user: second_supervisor, company: company).destroy_all
      clock_out(second_supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-removed-company")
      expect(response).to have_http_status(:forbidden)
      expect(open_shift?(ids[:shift_a])).to be(true)
    end
  end

  it "refuses plainly, without an error page, when it can't confirm the record isn't the supervisor's own" do
    ids = setup_open_shifts!
    allow(EmployeeProfileIdentity).to receive(:strong_own_record_for_client_managed?).and_raise(EmployeeProfileIdentity::LinkCheckUnavailable)
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-identity-down")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "identity_check_unavailable",
        "error" => "We couldn't confirm this isn't your own record. Try again in a moment.")
      expect(open_shift?(ids[:shift_a])).to be(true)
    end
  end

  it "never lets a supervisor clock themselves out, linked or not" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_s, shift_id: ids[:shift_s], at: at(13), key: "tco-self-linked")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "self_review_forbidden",
        "error" => "You can't clock yourself out or change your own time here. Ask a manager to do it.")
      expect(open_shift?(ids[:shift_s])).to be(true)

      # Tina has no login link to her record, only the same email on it.
      clock_out(second_supervisor, employee: employee_t, shift_id: ids[:shift_t], at: at(13), key: "tco-self-unlinked")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("self_review_forbidden")
      expect(open_shift?(ids[:shift_t])).to be(true)

      # Each one's shift can still be closed by the other supervisor.
      clock_out(second_supervisor, employee: employee_s, shift_id: ids[:shift_s], at: at(13), key: "tco-other-closes-s")
      expect(response).to have_http_status(:ok), response.body
      clock_out(supervisor, employee: employee_t, shift_id: ids[:shift_t], at: at(13), key: "tco-other-closes-t")
      expect(response).to have_http_status(:ok), response.body
    end
  end

  it "refuses a time before or at the clock-in, inside a finished break, in the future, and a missing reason" do
    ids = setup_open_shifts!
    start_break!(worker_a, link_a, "unpaid_meal", 12, key: "tco-a-done-lunch")
    travel_to guam.local(2026, 12, 6, 12, 30) do
      post "/api/v1/employee/clock/breaks/end", params: { action_key: "tco-a-done-lunch-end" }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
    end
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(7, 30), key: "tco-early")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(8), key: "tco-at-clock-in")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(12, 15), key: "tco-inside-break")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(18), key: "tco-future")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "future_clock_time", "error" => "A clock-out can't be in the future.")

      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-no-reason", reason: " ")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(open_shift?(ids[:shift_a])).to be(true)
    end
  end

  it "refuses a locked period" do
    ids = setup_open_shifts!
    TenantScope.with_company(company.id) do
      TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 6), ends_on: Date.new(2026, 12, 6), status: "locked",
        lock_reason: "Reviewed", locked_by_user: org_admin, locked_at: Time.current, action_key: "tco-lock", request_fingerprint: "d" * 64)
    end
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-locked")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_locked")
      expect(open_shift?(ids[:shift_a])).to be(true)
    end
  end

  describe "a payroll that already covers the shift" do
    def payroll!(status, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), **attributes)
      TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: start_date, end_date: end_date,
          pay_date: end_date + 5, status: status, **attributes)
      end
    end

    def paycheck!(run, employee, reversed: false)
      TenantScope.with_company(company.id) do
        item = create(:payroll_item, pay_period: run, employee: employee)
        item.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: org_admin.id, payroll_reversal_reason: "Paid in error") if reversed
        item
      end
    end

    %w[approved committed].each do |status|
      it "refuses a supervisor when the payroll is #{status}, in plain words" do
        ids = setup_open_shifts!
        payroll!(status, **(status == "committed" ? { committed_at: Time.current } : {}))
        travel_to guam.local(2026, 12, 6, 17, 0) do
          clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-paid-#{status}")
          expect(response).to have_http_status(:conflict)
          state = status == "approved" ? "is approved" : "is finished"
          expect(response.parsed_body).to include(
            "code" => "payroll_finished",
            "error" => "The payroll for Nov 29 to Dec 12, 2026 #{state}, so this shift can't be clocked out here. Ask whoever runs your payroll to fix this time."
          )
          expect(open_shift?(ids[:shift_a])).to be(true)
        end
      end
    end

    it "protects staff too, and tells them what to do" do
      ids = setup_open_shifts!
      payroll!("approved")
      travel_to guam.local(2026, 12, 6, 17, 0) do
        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: { employee_id: employee_a.id, shift_id: ids[:shift_a], action_key: "tco-staff-paid", clocked_out_at: at(13), reason: "Left at 1" }.to_json,
          headers: headers_for(staff_reviewer)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "payroll_finished")
        expect(response.parsed_body["error"]).to end_with("Unapprove that payroll first, or fix the time with a payroll correction.")
        expect(open_shift?(ids[:shift_a])).to be(true)
      end
    end

    it "refuses a final paycheck only for the worker it paid, and never for the rest of the team" do
      ids = setup_open_shifts!
      final = payroll!("approved", run_purpose: "final")
      paycheck!(final, employee_a)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-final-paid")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("payroll_finished")
        expect(open_shift?(ids[:shift_a])).to be(true)

        # Tina wasn't paid on Ana's last paycheck: her clock-out goes through.
        clock_out(supervisor, employee: employee_t, shift_id: ids[:shift_t], at: at(13), key: "tco-final-other")
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "refuses a worker on both a final paycheck and a regular payroll, and the rest of the team by the regular one" do
      ids = setup_open_shifts!
      final = payroll!("approved", start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 12), run_purpose: "final")
      paycheck!(final, employee_a)
      payroll!("committed", committed_at: Time.current)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-both-a")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("payroll_finished")
        clock_out(supervisor, employee: employee_t, shift_id: ids[:shift_t], at: at(13), key: "tco-both-t")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to start_with("The payroll for Nov 29 to Dec 12, 2026 is finished")
      end
      expect(open_shift?(ids[:shift_a])).to be(true)
      expect(open_shift?(ids[:shift_t])).to be(true)
    end

    it "lets a final paycheck that was reversed stop nobody" do
      ids = setup_open_shifts!
      paycheck!(payroll!("committed", committed_at: Time.current, run_purpose: "final"), employee_a, reversed: true)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-final-reversed")
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "treats the redo of a voided final paycheck like the paycheck itself" do
      ids = setup_open_shifts!
      original = payroll!("committed", committed_at: 2.days.ago, run_purpose: "final", correction_status: "voided", voided_at: 1.day.ago)
      redo_run = payroll!("committed", committed_at: Time.current, run_purpose: "correction", correction_status: "correction", source_pay_period: original)
      paycheck!(redo_run, employee_a)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-final-redo")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("payroll_finished")
        clock_out(supervisor, employee: employee_t, shift_id: ids[:shift_t], at: at(13), key: "tco-final-redo-other")
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "refuses an overnight shift whose clock-out falls in a finished payroll" do
      ids = setup_open_shifts!
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-day-out")
        expect(response).to have_http_status(:ok), response.body
      end
      night_id = nil
      travel_to guam.local(2026, 12, 6, 22, 0) do
        post "/api/v1/employee/clock/in", params: { action_key: "tco-a-night-in", site_id: ids[:site], work_category_id: ids[:category] }.to_json,
          headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:created), response.body
        night_id = response.parsed_body.dig("shift", "id")
      end
      payroll!("committed", committed_at: Time.current, start_date: Date.new(2026, 12, 7), end_date: Date.new(2026, 12, 20))
      travel_to guam.local(2026, 12, 7, 3, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: night_id, at: at(2, day: 7), key: "tco-night-out")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to start_with("The payroll for Dec 7 to Dec 20, 2026 is finished")
        expect(open_shift?(night_id)).to be(true)
      end
    end

    it "refuses the redo that replaced a voided regular payroll" do
      ids = setup_open_shifts!
      original = payroll!("committed", committed_at: 2.days.ago, correction_status: "voided", voided_at: 1.day.ago)
      payroll!("committed", committed_at: Time.current, run_purpose: "correction", correction_status: "correction",
        source_pay_period: original)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-redo")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("payroll_finished")
        expect(open_shift?(ids[:shift_a])).to be(true)
      end
    end

    it "still allows a draft or calculated payroll, a voided one and a comparison run" do
      ids = setup_open_shifts!
      payroll!("calculated")
      payroll!("committed", committed_at: 1.day.ago, correction_status: "voided", voided_at: Time.current)
      payroll!("approved", voided_at: Time.current)
      payroll!("approved", parallel_run: true)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-draft-ok")
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "still allows a bonus, an off-cycle tips run and a supplemental paycheck" do
      ids = setup_open_shifts!
      regular = payroll!("draft")
      payroll!("approved", run_purpose: "bonus")
      payroll!("committed", committed_at: Time.current, run_purpose: "off_cycle_tips", includes_base_salary: false)
      payroll!("committed", committed_at: Time.current, cycle: "supplemental", run_purpose: "correction",
        corrects_pay_period: regular)
      travel_to guam.local(2026, 12, 6, 17, 0) do
        clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-offcycle-ok")
        expect(response).to have_http_status(:ok), response.body
      end
    end
  end

  it "refuses View As and Sign in as sessions" do
    ids = setup_open_shifts!
    travel_to guam.local(2026, 12, 6, 17, 0) do
      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-view-as", extra: { ViewAsGrant::HEADER => "grant-token" })
      expect(response.status).to be_in([ 403, 404 ])
      expect(open_shift?(ids[:shift_a])).to be(true)

      clock_out(supervisor, employee: employee_a, shift_id: ids[:shift_a], at: at(13), key: "tco-sign-in-as", token: { act: { sub: "user_tco_admin" } })
      expect(response).to have_http_status(:forbidden)
      expect(open_shift?(ids[:shift_a])).to be(true)
    end
  end

  it "says who supervisors can clock out in the Roles & access guide" do
    get "/api/v1/supervisor/roles_access", headers: headers_for(supervisor)
    expect(response).to have_http_status(:ok)
    role = response.parsed_body["roles"].find { |row| row["key"] == "time_supervisor" }
    expect(role["can"].join(" ")).to include("Clock out someone whose time they approve, if they forgot, at the time they stopped and with a reason")
  end
end
