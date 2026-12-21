# frozen_string_literal: true

require "rails_helper"

# AP-4: Supervisor live break start/end (admin staff & client portal managers).
RSpec.describe "Supervisor live break start/end (AP-4)", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "AP4 Live Break Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "ap4-live-breaks",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "ap4-live-breaks" }
    )
  end

  let!(:grantor) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Gina Grantor",
      email: "gina.ap4@demo-clock.example", clerk_id: "user_ap4_grantor")
  end
  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
      email: "rosa.ap4@demo-clock.example", clerk_id: "user_ap4_admin")
  end
  let!(:reviewer) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Rita Reviewer",
      email: "rita.ap4@demo-clock.example", clerk_id: "user_ap4_reviewer")
  end
  let!(:client_manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      name: "Clara Manager", email: "clara.ap4@demo-clock.example", clerk_id: "user_ap4_client_mgr")
  end
  let!(:client_viewer) do
    create(:user, role: :client, client_access_level: "viewer", organization: organization, company: company,
      name: "Victor Viewer", email: "victor.ap4@demo-clock.example", clerk_id: "user_ap4_client_viewer")
  end

  let!(:ana) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", pay_rate: 26.50) }
  let!(:ben) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", pay_rate: 31.25) }
  let!(:rita_emp) { create(:employee, company: company, department: nil, first_name: "Rita", last_name: "Reviewer", pay_rate: 29.00) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[gina rosa rita clara victor].map { |n| "#{n}.ap4@demo-clock.example" }.join(",")
    travel_to(guam.local(2026, 12, 1, 8, 0, 0))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      CompanyAssignment.create!(user: reviewer, company: company, granted_by: org_admin, client_management: true)
      CompanyAssignment.create!(user: client_manager, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: client_viewer, company: company, granted_by: org_admin)

      auth = ->(_locked) { org_admin }
      assignments = Timekeeping::Assignments.new
      @north = assignments.create_review_group!(company: company, params: { name: "North", code: "N" }, authorize: auth)[:id]
      @south = assignments.create_review_group!(company: company, params: { name: "South", code: "S" }, authorize: auth)[:id]
      @site = assignments.create_site!(company: company, params: { name: "Hangar", code: "H1" }, authorize: auth)[:id]
      @cat = assignments.create_work_category!(company: company, params: { name: "Dispatch", code: "DP" }, authorize: auth)[:id]

      grant_auth = ->(_locked) { grantor }
      assignments.assign_reviewer!(company: company, review_group_id: @north, user_id: reviewer.id, authorize: auth)
      [ @north, @south ].each do |gid|
        assignments.assign_reviewer!(company: company, review_group_id: gid, user_id: org_admin.id, authorize: grant_auth)
      end

      assignments.assign_worker!(company: company, employee_id: ana.id,
        params: { site_ids: [ @site ], work_category_ids: [ @cat ], review_group_id: @north }, authorize: auth)
      assignments.assign_worker!(company: company, employee_id: rita_emp.id,
        params: { site_ids: [ @site ], work_category_ids: [ @cat ], review_group_id: @north }, authorize: auth)
      assignments.assign_worker!(company: company, employee_id: ben.id,
        params: { site_ids: [ @site ], work_category_ids: [ @cat ], review_group_id: @south }, authorize: auth)

      EmployeeAccountLink.create!(company: company, employee: rita_emp, user: reviewer, status: "active", activated_at: 5.days.ago)
    end
    travel_to(guam.local(2026, 12, 7, 10, 0, 0))
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def staff_headers(user, **claims)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims).merge(
      "X-Company-Id" => company.id.to_s,
      "X-Organization-Id" => company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def client_headers(user = client_manager, **claims)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims).merge(
      "X-Company-Id" => company.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def iso(hour, min = 0)
    guam.local(2026, 12, 7, hour, min, 0).iso8601
  end

  def open_shift!(employee:, actor: org_admin, at: iso(8, 0))
    post "/api/v1/admin/timekeeping_team/staff_assisted_clock_ins",
      params: { employee_id: employee.id, action_key: "in-#{employee.id}-#{SecureRandom.hex(4)}", clocked_in_at: at, reason: "Spec setup" }.to_json,
      headers: staff_headers(actor)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  it "lets an authorized staff reviewer start and end paid rest and lunch breaks with idempotency, audit evidence, and zero pay leaks" do
    shift_id = open_shift!(employee: ana, actor: reviewer)

    # Start paid rest break
    start_body = {
      employee_id: ana.id, shift_id: shift_id, action_key: "brk-start-rest-1",
      break_type: "paid_rest", started_at: iso(9, 30), reason: "Forgot phone at desk"
    }
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts", params: start_body.to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created), response.body
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.parsed_body).to include("action" => "staff_assisted_break_start", "saved" => true, "actor_name" => "Rita Reviewer")
    expect(response.parsed_body["shift"]).to include("status" => "on_break")
    expect(response.parsed_body["break"]).to include("break_type" => "paid_rest", "status" => "active", "paid" => true)
    expect(response.body).not_to include("26.50", "pay_rate")

    # Idempotent replay returns exact same response with X-Idempotent-Replay header
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts", params: start_body.to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")

    # Same action_key with different payload raises 409 action_key_conflict
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: start_body.merge(reason: "Different reason").to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("action_key_conflict")

    # Starting a second break while already on break -> 409 already_on_break
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: start_body.merge(action_key: "brk-start-rest-2").to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("already_on_break")

    # End paid rest break at 9:45 AM
    end_body = {
      employee_id: ana.id, shift_id: shift_id, action_key: "brk-end-rest-1",
      ended_at: iso(9, 45), reason: "Back at dispatch desk"
    }
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends", params: end_body.to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("action" => "staff_assisted_break_end", "saved" => true)
    expect(response.parsed_body["shift"]).to include("status" => "working")
    expect(response.parsed_body["break"]).to include("status" => "completed", "duration_seconds" => 900, "paid" => true, "qualifying_unpaid_meal" => false)

    # Replay end_break is idempotent
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends", params: end_body.to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")

    # Ending when not on break -> 409 not_on_break
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends",
      params: end_body.merge(action_key: "brk-end-rest-2").to_json, headers: staff_headers(reviewer)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("not_on_break")

    # Start and end qualifying unpaid lunch (>= 30m + fully_relieved: true)
    travel_to(guam.local(2026, 12, 7, 13, 0, 0))
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "lunch-start-1", break_type: "unpaid_meal", started_at: iso(12, 0), reason: "Lunch break" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "lunch-end-1", ended_at: iso(12, 35), fully_relieved: true, reason: "Uninterrupted lunch" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["break"]).to include("break_type" => "unpaid_meal", "duration_seconds" => 2100, "fully_relieved" => true, "paid" => false, "qualifying_unpaid_meal" => true)

    # Verify audit trail + shift break totals
    TenantScope.with_company(company.id) do
      shift = TimekeepingShift.find(shift_id)
      expect(shift).to have_attributes(status: "working", paid_break_seconds: 900, unpaid_break_seconds: 2100)
      actions = AuditLog.where(company_id: company.id, record_id: shift.id).pluck(:action)
      expect(actions).to include("timekeeping_shift#staff_assisted_break_start", "timekeeping_shift#staff_assisted_break_end")
    end
  end

  it "keeps interrupted or long lunch breaks paid (recording long_break_review) and enforces validation bounds" do
    shift_id = open_shift!(employee: ana, actor: reviewer)

    # Blank reason rejected
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "bad-reason", break_type: "unpaid_meal", started_at: iso(9, 0), reason: "   " }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_reason")

    # Future break start rejected
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "future-start", break_type: "unpaid_meal", started_at: iso(11, 0), reason: "Too early" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("future_break_time")

    # Interrupted lunch (fully_relieved: false) stays paid even at 35m
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "int-lunch-start", break_type: "unpaid_meal", started_at: iso(9, 0), reason: "Lunch" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "int-lunch-end", ended_at: iso(9, 35), fully_relieved: false, reason: "Answered dispatch radio" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["break"]).to include("fully_relieved" => false, "paid" => true, "qualifying_unpaid_meal" => false)

    # Long lunch (> 90m default limit) stays paid and records a long_break_review exception
    travel_to(guam.local(2026, 12, 7, 14, 0, 0))
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "long-lunch-start", break_type: "unpaid_meal", started_at: iso(11, 0), reason: "Second meal" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "long-lunch-end", ended_at: iso(12, 45), fully_relieved: true, reason: "Long meal" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["break"]).to include("paid" => true, "qualifying_unpaid_meal" => false, "fully_relieved" => nil)
    expect(response.parsed_body["review_exceptions"]).to include(include("exception_type" => "long_break_review"))
  end

  it "enforces review-group scoping, self-review exclusion, and forbids impersonated writes on both admin and client routes" do
    ben_shift_id = open_shift!(employee: ben, actor: org_admin)
    rita_shift_id = open_shift!(employee: rita_emp, actor: org_admin)
    ana_shift_id = open_shift!(employee: ana, actor: reviewer)

    # Reviewer (North only) cannot start break for Ben (South) -> 403 review_group_unauthorized
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ben.id, shift_id: ben_shift_id, action_key: "xgroup-1", break_type: "paid_rest", started_at: iso(9, 0), reason: "Out of group" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    # Reviewer cannot start break for herself (rita_emp) -> 403 self_review_forbidden
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: rita_emp.id, shift_id: rita_shift_id, action_key: "self-1", break_type: "paid_rest", started_at: iso(9, 0), reason: "Own break" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_review_forbidden")

    # Clerk "Sign in as" impersonation forbidden on admin break routes
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: ana_shift_id, action_key: "imp-1", break_type: "paid_rest", started_at: iso(9, 0), reason: "Impersonated" }.to_json,
      headers: staff_headers(reviewer, act: { "sub" => "user_support" })
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

    # Client portal manager (audience: :client) CAN start and end breaks via /api/v1/client/...
    post "/api/v1/client/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ben.id, shift_id: ben_shift_id, action_key: "client-brk-1", break_type: "unpaid_meal", started_at: iso(9, 0), reason: "Client manager started lunch" }.to_json,
      headers: client_headers(client_manager)
    expect(response).to have_http_status(:created), response.body
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.parsed_body["shift"]).to include("status" => "on_break")
    expect(response.body).not_to include("31.25", "pay_rate")

    post "/api/v1/client/timekeeping_team/staff_assisted_break_ends",
      params: { employee_id: ben.id, shift_id: ben_shift_id, action_key: "client-brk-end-1", ended_at: iso(9, 35), fully_relieved: true, reason: "Client manager ended lunch" }.to_json,
      headers: client_headers(client_manager)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["shift"]).to include("status" => "working")
    expect(response.parsed_body["break"]).to include("paid" => false, "qualifying_unpaid_meal" => true)

    # Client portal viewer forbidden
    post "/api/v1/client/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ben.id, shift_id: ben_shift_id, action_key: "viewer-brk-1", break_type: "paid_rest", started_at: iso(9, 45), reason: "Viewer try" }.to_json,
      headers: client_headers(client_viewer)
    expect(response).to have_http_status(:forbidden)

    # Client portal self-review exclusion
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: ben, user: client_manager, status: "active", activated_at: 2.days.ago)
    end
    post "/api/v1/client/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ben.id, shift_id: ben_shift_id, action_key: "client-self-1", break_type: "paid_rest", started_at: iso(9, 45), reason: "Self break" }.to_json,
      headers: client_headers(client_manager)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_review_forbidden")

    # Client portal impersonated write forbidden
    post "/api/v1/client/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: ana_shift_id, action_key: "client-imp-1", break_type: "paid_rest", started_at: iso(9, 45), reason: "Impersonated" }.to_json,
      headers: client_headers(client_manager, act: { "sub" => "user_support" })
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
  end

  it "attributes break_end to the ending reviewer in ActivityHistory display and actor filtering when reviewer B ends reviewer A's break" do
    shift_id = open_shift!(employee: ana, actor: reviewer)

    # Reviewer A (Rita Reviewer) starts Ana's break
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_starts",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "handoff-start-1", break_type: "paid_rest", started_at: iso(9, 10), reason: "Rita started rest break" }.to_json,
      headers: staff_headers(reviewer)
    expect(response).to have_http_status(:created), response.body

    # Reviewer B (Rosa Admin) ends Ana's break
    post "/api/v1/admin/timekeeping_team/staff_assisted_break_ends",
      params: { employee_id: ana.id, shift_id: shift_id, action_key: "handoff-end-1", ended_at: iso(9, 25), reason: "Rosa ended rest break" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body

    range_params = { from_date: "2026-12-07", to_date: "2026-12-07", category: "break" }
    get "/api/v1/admin/timekeeping_activity_history", params: range_params, headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    events = response.parsed_body.fetch("events")
    started = events.find { |e| e["action"] == "break_started" }
    ended = events.find { |e| e["action"] == "break_ended" }
    expect(started["actor"]).to eq("id" => reviewer.id, "name" => "Rita Reviewer")
    expect(ended["actor"]).to eq("id" => org_admin.id, "name" => "Rosa Admin")
    expect(response.parsed_body.dig("filters", "actors")).to include(
      { "id" => reviewer.id, "name" => "Rita Reviewer" },
      { "id" => org_admin.id, "name" => "Rosa Admin" }
    )

    # Actor filter for Reviewer B returns ONLY break_ended (not break_started)
    get "/api/v1/admin/timekeeping_activity_history", params: range_params.merge(actor_user_id: org_admin.id), headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("events").map { |e| e["action"] }).to eq([ "break_ended" ])

    # Actor filter for Reviewer A returns ONLY break_started (not break_ended)
    get "/api/v1/admin/timekeeping_activity_history", params: range_params.merge(actor_user_id: reviewer.id), headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("events").map { |e| e["action"] }).to eq([ "break_started" ])
  end
end
