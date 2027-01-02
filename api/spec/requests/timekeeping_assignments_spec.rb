# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping schedules and allowed work categories", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  let!(:organization) { create(:organization) }
  let!(:demo_company) do
    create(
      :company,
      organization: organization,
      name: "Harbor Demo Works",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-demo" }
    )
  end
  let!(:other_demo_company) do
    create(
      :company,
      organization: organization,
      name: "Lagoon Demo Works",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lagoon-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lagoon-demo" }
    )
  end
  let!(:real_company) do
    create(:company, organization: organization, name: "Real Client Co", demo: false)
  end

  let!(:manager) do
    create(:user, role: :manager, organization: organization, company: demo_company, clerk_id: "user_tk_assign_mgr", email: "mgr@demo-assign.example")
  end
  let!(:accountant) do
    create(:user, role: :accountant, organization: organization, company: demo_company, clerk_id: "user_tk_assign_acct", email: "acct@demo-assign.example")
  end
  let!(:delegated_accountant) do
    create(:user, role: :accountant, organization: organization, company: demo_company, clerk_id: "user_tk_assign_deleg_acct", email: "deleg-acct@demo-assign.example")
  end
  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: demo_company, clerk_id: "user_tk_assign_admin", email: "admin@demo-assign.example")
  end

  let!(:employee_a) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, first_name: "Alex", last_name: "Rivera", email: "alex.rivera@demo-assign.example")
    end
  end
  let!(:employee_b) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, first_name: "Morgan", last_name: "Santos", email: "morgan.santos@demo-assign.example")
    end
  end
  let!(:worker_user_a) do
    create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: "user_tk_assign_worker_a", email: "alex.rivera@demo-assign.example")
  end
  let!(:worker_user_b) do
    create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: "user_tk_assign_worker_b", email: "morgan.santos@demo-assign.example")
  end
  let!(:link_a) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee_a, user: worker_user_a, status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:link_b) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee_b, user: worker_user_b, status: "active", activated_at: 2.days.ago)
    end
  end

  let(:demo_origin) { "https://#{demo_company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  def staff_headers(user, company = demo_company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Company-Id" => company.id.to_s
    )
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "Origin" => demo_origin
    )
  end

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |k| ENV[k] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "alex.rivera@demo-assign.example,morgan.santos@demo-assign.example"
    example.run
  ensure
    saved.each do |k, v|
      if v.nil?
        ENV.delete(k)
      else
        ENV[k] = v
      end
    end
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    [ demo_company, other_demo_company ].each do |co|
      enable_employee_app!(co, subdomain: true)
      TenantScope.with_company(co.id) do
        ModuleSwitch.turn_on_for_demo!(co, Timekeeping::Assignments::SWITCH_KEY, actor: org_admin, expected_id: nil)
      end
    end
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    CompanyAssignment.create!(user: manager, company: demo_company)
    CompanyAssignment.create!(user: accountant, company: demo_company)
    CompanyAssignment.create!(user: delegated_accountant, company: demo_company, client_management: true, granted_by: org_admin)
    CompanyAssignment.create!(user: delegated_accountant, company: other_demo_company, client_management: false)
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(demo_company)
  end

  describe "Flexible hours for a new worker" do
    def workers_path(employee) = "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}"

    def save_worker!(employee, **params)
      put workers_path(employee), params: { review_group_id: @group_id }.merge(params), as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.dig("assignment", "flexible_hours")
    end

    def default_offered
      get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(manager)
      response.parsed_body.fetch("flexible_hours_default")
    end

    def schedule_shift!(work_date)
      TenantScope.with_company(demo_company.id) do
        Timekeeping::ScheduleBoard.new.create_shifts!(company: demo_company, params: { employee_ids: [ employee_b.id ],
          work_dates: [ work_date.iso8601 ], start_time_minutes: 540, end_time_minutes: 1020 }, authorize: ->(_locked) { manager })
      end
    end

    before do
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Field Crew" }, as: :json, headers: staff_headers(manager)
      @group_id = response.parsed_body.dig("review_group", "id")
    end

    it "is on where the company runs without schedules, and can be turned off for a person" do
      expect(default_offered).to be(true)
      expect(save_worker!(employee_a)).to be(true)
      expect(save_worker!(employee_b, flexible_hours: false)).to be(false)
    end

    it "never changes a worker who is already set up" do
      expect(save_worker!(employee_a, flexible_hours: false)).to be(false)
      expect(save_worker!(employee_a)).to be(false)
    end

    it "stays off where a scheduled shift is required" do
      TenantScope.with_company(demo_company.id) { TimekeepingClockRule.create!(company: demo_company, schedule_required: true, updated_by_user: org_admin) }
      expect(default_offered).to be(false)
      expect(save_worker!(employee_a)).to be(false)
    end

    it "stays off where the company has a work schedule, whether or not the worker is on it" do
      post "/api/v1/admin/timekeeping_assignments/schedules", params: { name: "Weekdays", workdays: [ 1, 2, 3, 4, 5 ],
        start_time_minutes: 480, end_time_minutes: 1020, early_clock_in_minutes: 5 }, as: :json, headers: staff_headers(manager)
      schedule_id = response.parsed_body.dig("schedule", "id")
      expect(default_offered).to be(false)
      expect(save_worker!(employee_a)).to be(false)
      expect(save_worker!(employee_b, schedule_id: schedule_id)).to be(false)
    end

    it "stays off where shifts are on the schedule board, but not for a board left alone for over four weeks" do
      schedule_shift!(PayrollBusinessClock.today - 29)
      expect(default_offered).to be(true)
      schedule_shift!(PayrollBusinessClock.today + 2)
      expect(default_offered).to be(false)
      expect(save_worker!(employee_a)).to be(false)
    end
  end

  it "integrates work choices into real clock-in, binds immutable shift/punch evidence, handles replays and open shift clock-out, and rejects invalid/archived/stale choices" do
    # 1. Operator creates representative catalog entries.
    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "North Yard", code: "NY" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    north_site_id = response.parsed_body.dig("site", "id")

    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "South Depot", code: "SD" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    south_site_id = response.parsed_body.dig("site", "id")

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "Field Crew A" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    group_a_id = response.parsed_body.dig("review_group", "id")

    post "/api/v1/admin/timekeeping_assignments/work_categories",
      params: { name: "Installation", code: "INST" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    install_cat_id = response.parsed_body.dig("work_category", "id")

    post "/api/v1/admin/timekeeping_assignments/work_categories",
      params: { name: "Inspection", code: "INSP" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    inspect_cat_id = response.parsed_body.dig("work_category", "id")

    post "/api/v1/admin/timekeeping_assignments/schedules",
      params: {
        name: "Weekday Day Shift",
        workdays: [ 1, 2, 3, 4, 5 ],
        start_time_minutes: 480,
        end_time_minutes: 1020,
        early_clock_in_minutes: 5
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    day_schedule_id = response.parsed_body.dig("schedule", "id")

    # 2. Operator assigns worker A (North Yard + Installation only).
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: {
        schedule_id: day_schedule_id,
        review_group_id: group_a_id,
        site_ids: [ north_site_id ],
        primary_site_id: north_site_id,
        work_category_ids: [ install_cat_id ]
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("assignment", "version")).to eq(1)

    # 3. Malformed assignment list shapes are rejected without wiping the existing assignment.
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { site_ids: north_site_id.to_s, work_category_ids: [ install_cat_id ] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("invalid_site")

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}?site_ids=#{north_site_id}",
      params: { work_category_ids: [ install_cat_id ] }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("invalid_site")

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { site_ids: [ { id: north_site_id } ], work_category_ids: [ install_cat_id ] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("invalid_site")

    get "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("current_assignment", "version")).to eq(1)
    expect(response.parsed_body.dig("current_assignment", "sites").map { |s| s["id"] }).to eq([ north_site_id ])

    # 4. Worker A sees assigned choices in both /schedule and /clock.
    get "/api/v1/employee/clock", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("work_choices", "assignment_version")).to eq(1)
    expect(response.parsed_body.dig("work_choices", "allowed_sites").map { |s| s["id"] }).to eq([ north_site_id.to_s ])
    expect(response.parsed_body.dig("work_choices", "allowed_work_categories").map { |c| c["id"] }).to eq([ install_cat_id.to_s ])

    # 5. Unassigned Worker B cannot submit Worker A's choices, but CAN still clock in unclassified.
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-b-denied-1", site_id: north_site_id, work_category_id: install_cat_id },
      as: :json, headers: worker_headers(worker_user_b, link_b)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("no_active_assignment")

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-b-unclassified-1" },
      as: :json, headers: worker_headers(worker_user_b, link_b)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("shift", "work_choice")).to be_nil

    # 6. Worker A cannot clock in with unassigned site, unassigned category, or incomplete choice.
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-bad-site", site_id: south_site_id, work_category_id: install_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_not_assigned")

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-bad-cat", site_id: north_site_id, work_category_id: inspect_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("work_category_not_assigned")

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-partial", site_id: north_site_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("incomplete_work_choice")

    # 7. Worker A clocks in with valid assigned site, work category, and assignment_version.
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-valid-1", site_id: north_site_id, work_category_id: install_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:created)
    shift_id = response.parsed_body.dig("shift", "id")
    punch_id = response.parsed_body.dig("punch", "id")
    work_choice = response.parsed_body.dig("shift", "work_choice")
    expect(work_choice).to include(
      "shift_id" => shift_id,
      "punch_id" => punch_id,
      "assignment_version" => 1,
      "site_id" => north_site_id.to_s,
      "site_name" => "North Yard",
      "work_category_id" => install_cat_id.to_s,
      "work_category_name" => "Installation",
      "schedule_name" => "Weekday Day Shift",
      "review_group_name" => "Field Crew A",
      "timezone" => PayrollBusinessClock::TIME_ZONE,
      "work_date" => response.parsed_body.dig("punch", "work_date")
    )
    evidence_id = work_choice["id"].to_i

    # 8. Replay with CHANGED inputs on same action_key returns 409 clock_action_key_reused.
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-valid-1", site_id: south_site_id, work_category_id: install_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("clock_action_key_reused")

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-valid-1" },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("clock_action_key_reused")

    # 9. Operator archives North Yard and Installation, then reassigns Worker A to South Depot + Inspection (v2).
    post "/api/v1/admin/timekeeping_assignments/sites/#{north_site_id}/archive",
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)

    post "/api/v1/admin/timekeeping_assignments/work_categories/#{install_cat_id}/archive",
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: {
        schedule_id: day_schedule_id,
        review_group_id: group_a_id,
        site_ids: [ south_site_id ],
        primary_site_id: south_site_id,
        work_category_ids: [ inspect_cat_id ]
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("assignment", "version")).to eq(2)

    # 10. Retry of previously accepted clock-in with matching payload still succeeds after archival & reassignment!
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-valid-1", site_id: north_site_id, work_category_id: install_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:created)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    expect(response.parsed_body.dig("shift", "id")).to eq(shift_id)
    expect(response.parsed_body.dig("shift", "work_choice", "id")).to eq(evidence_id.to_s)

    # 11. A break and clock-out keep the original work choice after reassignment.
    break_started_at = 1.minute.from_now.change(usec: 0)
    break_id = nil
    travel_to(break_started_at) do
      post "/api/v1/employee/clock/breaks/start",
        params: { action_key: "ck-a-rest-start", shift_id: shift_id, break_type: "paid_rest" },
        as: :json, headers: worker_headers(worker_user_a, link_a)
      expect(response).to have_http_status(:created)
      break_id = response.parsed_body.dig("break", "id")

      get "/api/v1/employee/clock", headers: worker_headers(worker_user_a, link_a)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["status"]).to eq("on_break")
      expect(response.parsed_body.dig("active_shift", "active_break", "id")).to eq(break_id)
      expect(response.parsed_body.dig("active_shift", "work_choice", "id")).to eq(evidence_id.to_s)
      expect(response.parsed_body.dig("work_choices", "assignment_version")).to eq(2)
    end

    travel_to(break_started_at + 15.minutes) do
      post "/api/v1/employee/clock/breaks/end",
        params: { action_key: "ck-a-rest-end", shift_id: shift_id, break_id: break_id },
        as: :json, headers: worker_headers(worker_user_a, link_a)
      expect(response).to have_http_status(:ok)

      post "/api/v1/employee/clock/out",
        params: { action_key: "ck-a-out-1", shift_id: shift_id },
        as: :json, headers: worker_headers(worker_user_a, link_a)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "status")).to eq("completed")
      expect(response.parsed_body.dig("shift", "work_choice", "site_name")).to eq("North Yard")
      expect(response.parsed_body.dig("shift", "break_totals", "paid_rest_seconds")).to eq(900)
    end

    # 12. Fresh clock-in with stale version 1 is rejected with 409 assignment_changed.
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-stale-v1", site_id: south_site_id, work_category_id: inspect_cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("assignment_changed")
    expect(response.parsed_body["current_assignment_version"]).to eq(2)

    # 13. Fresh clock-in with archived site is rejected with 422 (never saved or remapped).
    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-a-archived-site", site_id: north_site_id, work_category_id: inspect_cat_id, assignment_version: 2 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_not_assigned")

    # 14. Both /schedule and admin worker detail retain historical evidence with archived statuses.
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["recorded_choices"].map { |c| c["id"] }).to eq([ evidence_id ])
    expect(response.parsed_body["recorded_choices"].first["site_status"]).to eq("archived")
    expect(response.parsed_body["recorded_choices"].first["work_category_status"]).to eq("archived")
    expect(response.parsed_body["recorded_choices_pagination"]).to include("page" => 1, "total_count" => 1, "total_pages" => 1, "has_more" => false)

    get "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["assignment_history"].map { |a| [ a["version"], a["status"] ] }).to eq([ [ 2, "active" ], [ 1, "superseded" ] ])
    expect(response.parsed_body["work_choice_evidence"].map { |e| e["id"] }).to eq([ evidence_id ])
    expect(response.parsed_body["work_choice_evidence_pagination"]).to include("page" => 1, "total_count" => 1, "total_pages" => 1, "has_more" => false)

    # 15. Explicit empty [] clears worker assignment choices cleanly.
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { schedule_id: nil, review_group_id: nil, site_ids: [], work_category_ids: [] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("assignment", "version")).to eq(3)
    expect(response.parsed_body.dig("assignment", "sites")).to eq([])
    expect(response.parsed_body.dig("assignment", "work_categories")).to eq([])
  end

  it "paginates retained work choice evidence beyond 50 records in both worker and operator endpoints" do
    TenantScope.with_company(demo_company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: demo_company.id, key: Timekeeping::Assignments::SWITCH_KEY)
      site = TimekeepingSite.create!(company: demo_company, name: "Harbor Pier", created_by_user: org_admin)
      category = TimekeepingWorkCategory.create!(company: demo_company, name: "Loading", created_by_user: org_admin)
      subject = TimekeepingClockSubject.create!(company: demo_company, employee: employee_a, subject_kind: "employee")
      base_time = Time.zone.parse("2026-11-01 08:00:00 +10:00")
      assignment = TimekeepingWorkerAssignment.create!(
        company: demo_company,
        clock_subject: subject,
        employee: employee_a,
        status: "active",
        version: 1,
        assigned_by_user: org_admin,
        assigned_at: base_time - 1.day
      )
      TimekeepingWorkerAssignmentSite.create!(
        company: demo_company, worker_assignment: assignment, site: site, is_primary: true,
        created_at: assignment.assigned_at
      )
      TimekeepingWorkerAssignmentCategory.create!(
        company: demo_company, worker_assignment: assignment, work_category: category,
        created_at: assignment.assigned_at
      )

      53.times do |i|
        started = base_time + i.hours
        ended = started + 30.minutes
        work_date = PayrollBusinessClock.date_for(started)
        shift = TimekeepingShift.create!(
          company: demo_company,
          clock_subject: subject,
          module_switch: activation,
          status: "completed",
          timezone: PayrollBusinessClock::TIME_ZONE,
          clocked_in_at: started,
          clocked_out_at: ended,
          clock_in_work_date: work_date,
          clock_out_work_date: work_date,
          workweek_started_on: work_date - work_date.wday.days,
          worked_seconds: 1800
        )
        punch = TimekeepingPunch.create!(
          company: demo_company,
          clock_subject: subject,
          employee: employee_a,
          shift: shift,
          module_switch: activation,
          actor_user: worker_user_a,
          employee_account_link: link_a,
          punch_type: "clock_in",
          capture_channel: "phone",
          occurred_at: started,
          work_date: work_date,
          workweek_started_on: shift.workweek_started_on,
          timezone: PayrollBusinessClock::TIME_ZONE,
          client_action_key: "paginated-in-#{i}",
          metadata: {}
        )
        TimekeepingWorkChoiceRecord.create!(
          company: demo_company,
          clock_subject: subject,
          employee: employee_a,
          shift: shift,
          punch: punch,
          punch_type: "clock_in",
          capture_channel: "phone",
          client_action_key: punch.client_action_key,
          worker_assignment: assignment,
          assignment_version: 1,
          module_switch: activation,
          site: site,
          work_category: category,
          actor_user: worker_user_a,
          employee_account_link: link_a,
          site_name_snapshot: site.name,
          work_category_name_snapshot: category.name,
          recorded_at: started,
          work_date: work_date,
          timezone: PayrollBusinessClock::TIME_ZONE,
          created_at: started
        )
      end
    end

    # Page 1 returns 50, page 2 returns remaining 3 for worker /schedule.
    get "/api/v1/employee/schedule", params: { page: 1, per_page: 50 }, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["recorded_choices"].length).to eq(50)
    expect(response.parsed_body["recorded_choices_pagination"]).to include(
      "page" => 1, "per_page" => 50, "total_count" => 53, "total_pages" => 2, "has_more" => true, "next_page" => 2, "prev_page" => nil
    )

    get "/api/v1/employee/schedule", params: { page: 2, per_page: 50 }, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["recorded_choices"].length).to eq(3)
    expect(response.parsed_body["recorded_choices_pagination"]).to include(
      "page" => 2, "per_page" => 50, "total_count" => 53, "total_pages" => 2, "has_more" => false, "next_page" => nil, "prev_page" => 1
    )

    # Operator endpoint paginates identically and clamps per_page to max 50.
    get "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { evidence_page: 2, evidence_per_page: 100 },
      headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["work_choice_evidence"].length).to eq(3)
    expect(response.parsed_body["work_choice_evidence_pagination"]).to include(
      "page" => 2, "per_page" => 50, "total_count" => 53, "total_pages" => 2, "has_more" => false
    )
    get "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { evidence_page: 3 }, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("work_choice_evidence_pagination", "page")).to eq(2)
    expect(response.parsed_body["work_choice_evidence"].length).to eq(3)
  end

  it "does not persist catalog writes from unprivileged or cross-organization staff" do
    external_company = create(:company, organization: create(:organization), demo: true, name: "Unrelated Demo")

    [ [ accountant, demo_company ], [ delegated_accountant, external_company ] ].each do |actor, company|
      expect do
        post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Denied Site" },
          as: :json, headers: staff_headers(actor, company)
      end.not_to change { TenantScope.with_company(company.id) { TimekeepingSite.count } }
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "enforces delegated accountant scoping, switch-off, former-worker, and cross-tenant boundaries" do
    # Accountant without delegation is denied.
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(accountant)
    expect(response).to have_http_status(:forbidden)

    # Delegated accountant with manage_client_administration on demo_company is allowed.
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(delegated_accountant, demo_company)
    expect(response).to have_http_status(:ok)

    # Same delegated accountant on another demo company WITHOUT delegation is denied.
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(delegated_accountant, other_demo_company)
    expect(response).to have_http_status(:forbidden)

    # Real (non-demo) company is always switched off.
    CompanyAssignment.create!(user: manager, company: real_company)
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(manager, real_company)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")

    # Cross-company catalog item cannot be assigned across tenants.
    other_site_id = nil
    TenantScope.with_company(other_demo_company.id) do
      other_site = TimekeepingSite.create!(company: other_demo_company, name: "Other Co Yard", created_by_user: org_admin)
      other_site_id = other_site.id
    end

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { site_ids: [ other_site_id ] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_not_found")

    # Former worker within former_access_until can read schedule/history, but cannot clock in.
    TenantScope.with_company(demo_company.id) do
      link_a.update!(status: "former", former_access_until: 2.days.from_now)
    end
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["can_select_work"]).to eq(false)

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-former-denied" },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:not_found)
  end

  it "serializes operator site archival ahead of worker clock-in via Company FOR UPDATE vs FOR SHARE lock boundary" do
    site_id = nil
    cat_id = nil
    TenantScope.with_company(demo_company.id) do
      svc = Timekeeping::Assignments.new
      auth = ->(_co) { manager }
      site_id = svc.create_site!(company: demo_company, params: { name: "Race Yard" }, authorize: auth)[:id]
      cat_id = svc.create_work_category!(company: demo_company, params: { name: "Race Work" }, authorize: auth)[:id]
      svc.assign_worker!(
        company: demo_company,
        employee_id: employee_a.id,
        params: { site_ids: [ site_id ], primary_site_id: site_id, work_category_ids: [ cat_id ] },
        authorize: auth
      )
    end

    # Verify operator archive_site! acquires Company FOR UPDATE (which blocks PhoneClock's Company FOR SHARE)
    # and once committed, a subsequent clock-in sees the archived site uncached and rejects it.
    locked_sql = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      locked_sql << payload[:sql] if payload[:sql].include?("FOR UPDATE") || payload[:sql].include?("FOR SHARE")
    end

    begin
      post "/api/v1/admin/timekeeping_assignments/sites/#{site_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    org_idx = locked_sql.index { |sql| sql.include?('"organizations"') && sql.include?("FOR SHARE") }
    co_idx = locked_sql.index { |sql| sql.include?('"companies"') && sql.include?("FOR UPDATE") }
    switch_idx = locked_sql.index { |sql| sql.include?('"company_module_switches"') && sql.include?("FOR SHARE") }
    user_idx = locked_sql.rindex { |sql| sql.include?('"users"') && sql.include?("FOR UPDATE") }
    site_idx = locked_sql.rindex { |sql| sql.include?('"timekeeping_sites"') && sql.include?("FOR UPDATE") }
    expect(org_idx).not_to be_nil
    expect(co_idx).not_to be_nil
    expect(switch_idx).not_to be_nil
    expect(user_idx).not_to be_nil
    expect(site_idx).not_to be_nil
    expect(org_idx).to be < co_idx
    expect(co_idx).to be < switch_idx
    expect(switch_idx).to be < user_idx
    expect(user_idx).to be < site_idx

    post "/api/v1/employee/clock/in",
      params: { action_key: "ck-after-archive", site_id: site_id, work_category_id: cat_id, assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_archived")
  end

  describe "configurable sites (rename, unarchive, and active-kiosk archive guard)" do
    it "renames an active site with code update, audits before/after metadata, and enforces uniqueness and archive guards" do
      post "/api/v1/admin/timekeeping_assignments/sites",
        params: { name: "Tamuning Clinic", code: "TAM" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:created)
      site_a_id = response.parsed_body.dig("site", "id")

      post "/api/v1/admin/timekeeping_assignments/sites",
        params: { name: "Hagatna Annex", code: "HAG" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:created)
      site_b_id = response.parsed_body.dig("site", "id")

      # Rename and update code on active site.
      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}",
        params: { name: "Tamuning Main Clinic", code: "TMC" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["site"]).to include("id" => site_a_id, "name" => "Tamuning Main Clinic", "code" => "TMC", "status" => "active")

      TenantScope.with_company(demo_company.id) do
        audit = AuditLog.where(company_id: demo_company.id, action: "timekeeping_site#update", record_id: site_a_id).order(:id).last
        expect(audit).to be_present
        expect(audit.metadata["before"]).to include("name" => "Tamuning Clinic", "code" => "TAM")
        expect(audit.metadata["after"]).to include("name" => "Tamuning Main Clinic", "code" => "TMC")
      end

      # Blank name rejected (422).
      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}",
        params: { name: "   " }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_site")

      # Duplicate active name or code rejected (409).
      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}",
        params: { name: "Hagatna Annex" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("duplicate_site")

      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}",
        params: { name: "Tamuning Main Clinic", code: "HAG" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("duplicate_site")

      # Non-writer accountant cannot rename sites.
      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}",
        params: { name: "Unauthorized Rename" }, as: :json, headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      # Cross-company site cannot be renamed (404).
      other_site_id = nil
      TenantScope.with_company(other_demo_company.id) do
        other_site_id = Timekeeping::Assignments.new.create_site!(
          company: other_demo_company, params: { name: "Other Co Site" }, authorize: ->(_co) { org_admin }
        )[:id]
      end
      patch "/api/v1/admin/timekeeping_assignments/sites/#{other_site_id}",
        params: { name: "Cross Tenant" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:not_found)

      # Archive site B, then verify renaming an archived site is rejected with 422.
      post "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("site", "status")).to eq("archived")

      patch "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}",
        params: { name: "Renamed Archived" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("site_archived")

      # Unarchive site B restores it cleanly and writes an audit event.
      post "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}/unarchive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["site"]).to include("id" => site_b_id, "status" => "active", "archived_at" => nil)

      TenantScope.with_company(demo_company.id) do
        site_b = TimekeepingSite.find(site_b_id)
        expect(site_b).to have_attributes(status: "active", archived_at: nil, archived_by_user_id: nil)
        audit = AuditLog.where(company_id: demo_company.id, action: "timekeeping_site#unarchive", record_id: site_b_id).last
        expect(audit).to be_present
      end

      # Unarchiving when another active site now shares the same name is rejected (409).
      post "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/timekeeping_assignments/sites",
        params: { name: "Hagatna Annex", code: "HAG2" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:created)

      post "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}/unarchive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("duplicate_site")
    end

    it "blocks archiving a site that has active pending or paired kiosks until they are moved or revoked" do
      post "/api/v1/admin/timekeeping_assignments/sites",
        params: { name: "North Yard", code: "NY" }, as: :json, headers: staff_headers(manager)
      site_a_id = response.parsed_body.dig("site", "id")

      post "/api/v1/admin/timekeeping_assignments/sites",
        params: { name: "South Depot", code: "SD" }, as: :json, headers: staff_headers(manager)
      site_b_id = response.parsed_body.dig("site", "id")

      # Create a pending kiosk at site A.
      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: site_a_id, name: "Yard Tablet" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:created)
      device_id = response.parsed_body.dig("device", "id")

      # Archiving site A is blocked while pending kiosk exists.
      post "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("site_has_active_kiosks")
      expect(response.parsed_body["error"]).to eq("Move or revoke the kiosks at this site before archiving it.")

      # Move kiosk to site B, then site A can be archived cleanly.
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{device_id}/site",
        params: { site_id: site_b_id }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/timekeeping_assignments/sites/#{site_a_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("site", "status")).to eq("archived")

      # Site B now has the active kiosk, so archiving site B is blocked until revoked.
      moved_device_id = response.parsed_body.dig("site", "id")
      expect(moved_device_id).to eq(site_a_id)

      post "/api/v1/admin/timekeeping_assignments/sites/#{site_b_id}/archive",
        as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("site_has_active_kiosks")
    end
  end
end
