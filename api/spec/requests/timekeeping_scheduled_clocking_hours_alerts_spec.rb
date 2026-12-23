# frozen_string_literal: true

require "rails_helper"

# p3.02 (#875): a company's scheduled clocking rules (early window, required
# schedule), mid-shift work category switches, daily and weekly hours alerts,
# and a 12-hour automatic close a supervisor corrects in review. Every rule is
# off until a demo company with Phone clock saves it.
RSpec.describe "Scheduled clocking rules, category switches and hours alerts", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:home_company) { create(:company, organization: organization, name: "Live Home Co", payroll_environment: "live") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Rules Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-rules-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-rules-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p302_admin")
  end
  let(:reviewer) do
    create(:user, role: :manager, organization: organization, company: company, name: "Rita Reviewer", clerk_id: "user_p302_reviewer",
      email: "rita@p302-demo.example")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam@p302-demo.example", clerk_id: "user_p302_supervisor")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor", employment_type: "hourly") }
  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana@p302-demo.example", clerk_id: "user_p302_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben@p302-demo.example", clerk_id: "user_p302_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben sam rita].map { |name| "#{name}@p302-demo.example" }.join(",")
    travel_to(guam.local(2026, 12, 6, 7, 0))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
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
    CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: reviewer, company: company, granted_by: org_admin)
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def headers_for(user, target_company: company, extra: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id)).merge(extra)
  end

  def impersonated_headers(user)
    headers_for(user).merge(bearer(user.clerk_id, act: { "sub" => "user_support" }))
  end

  def worker_headers(user, link)
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def at(day, hour, minute = 0, second = 0, &block)
    travel_to(guam.local(2026, 12, day, hour, minute, second), &block)
  end

  # North: Ana and the supervisor's own employee record, reviewed by the
  # supervisor and Rita. South: Ben, reviewed by Rita. Everyone may work in
  # Kitchen or Prep; Bar exists but is assigned to nobody.
  def setup_team!(flexible_ben: false)
    ids = {}
    at(6, 7, 0) do
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Harbor Yard", code: "HY" }.to_json, headers: headers_for(org_admin)
      ids[:site] = response.parsed_body.dig("site", "id")
      { kitchen: "Kitchen", prep: "Prep", bar: "Bar" }.each do |key, name|
        post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: name, code: name[0, 2].upcase }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:created), response.body
        ids[key] = response.parsed_body.dig("work_category", "id")
      end
      %w[North South].each do |name|
        post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: name, code: name[0] }.to_json, headers: headers_for(org_admin)
        ids[name.downcase.to_sym] = response.parsed_body.dig("review_group", "id")
      end

      { employee_a => [ ids[:north], false ], employee_s => [ ids[:north], false ], employee_b => [ ids[:south], flexible_ben ] }
        .each do |employee, (group_id, flexible)|
          put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
            params: {
              review_group_id: group_id, site_ids: [ ids[:site] ], primary_site_id: ids[:site],
              work_category_ids: [ ids[:kitchen], ids[:prep] ], flexible_hours: flexible
            }.to_json,
            headers: headers_for(org_admin)
          expect(response).to have_http_status(:ok), response.body
        end

      [ [ ids[:north], supervisor ], [ ids[:north], reviewer ], [ ids[:south], reviewer ] ].each do |group_id, user|
        post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers", params: { user_id: user.id }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:created), response.body
      end
    end
    ids
  end

  def save_rules!(user: org_admin, **body)
    get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    put "/api/v1/admin/timekeeping_clock_rules",
      params: {
        early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
        expected_lock_version: response.parsed_body["lock_version"]
      }.merge(body).to_json,
      headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def clock_in(user, link, key, ids, category: :kitchen)
    post "/api/v1/employee/clock/in",
      params: { action_key: key, site_id: ids[:site], work_category_id: ids[category] }.to_json,
      headers: worker_headers(user, link)
  end

  def clock_out(user, link, key)
    post "/api/v1/employee/clock/out", params: { action_key: key }.to_json, headers: worker_headers(user, link)
  end

  def switch_category(user, link, key, category_id)
    post "/api/v1/employee/clock/category_switches", params: { action_key: key, work_category_id: category_id }.to_json,
      headers: worker_headers(user, link)
  end

  def review_detail(shift_id, user: reviewer, base: "admin")
    get "/api/v1/#{base}/timekeeping_reviews/shifts/#{shift_id}", headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body["shift"]
  end

  def schedule!(employee, date, start_minutes, end_minutes, early: 5)
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee.id ], work_dates: [ date ], start_time_minutes: start_minutes, end_time_minutes: end_minutes,
                early_clock_in_minutes: early }.to_json,
      headers: headers_for(org_admin)
    expect(response).to have_http_status(:created), response.body
  end

  describe "clock rules settings" do
    it "starts off, saves all four rules with an audit record, and refuses stale, invalid and impersonated saves" do
      setup_team!

      get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body).to include(
        "early_clock_in_minutes" => nil, "schedule_required" => false, "daily_alert_minutes" => nil,
        "weekly_alert_minutes" => nil, "lock_version" => 0, "saved" => false
      )

      get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["clock_rules"]).to eq("early_clock_in_minutes" => nil, "schedule_required" => false)
      expect(response.parsed_body["hours_alerts"]).to be_nil
      expect(response.parsed_body.dig("schedule_window", "state")).to eq("unscheduled")

      [
        [ { early_clock_in_minutes: 121 }, "invalid_early_clock_in_minutes" ],
        [ { early_clock_in_minutes: "-1" }, "invalid_early_clock_in_minutes" ],
        [ { daily_alert_minutes: 0 }, "invalid_daily_alert_minutes" ],
        [ { weekly_alert_minutes: 10_081 }, "invalid_weekly_alert_minutes" ],
        [ { schedule_required: "yes" }, "invalid_schedule_required" ]
      ].each do |overrides, code|
        put "/api/v1/admin/timekeeping_clock_rules",
          params: { early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                    expected_lock_version: 0 }.merge(overrides).to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:unprocessable_entity), overrides.inspect
        expect(response.parsed_body["code"]).to eq(code)
      end

      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: 15, schedule_required: true, daily_alert_minutes: 480, weekly_alert_minutes: 2400,
                  expected_lock_version: 0 }.to_json,
        headers: impersonated_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      saved = save_rules!(early_clock_in_minutes: 15, schedule_required: true, daily_alert_minutes: 480, weekly_alert_minutes: 2400)
      expect(saved).to include("early_clock_in_minutes" => 15, "schedule_required" => true, "daily_alert_minutes" => 480,
        "weekly_alert_minutes" => 2400, "lock_version" => 1, "saved" => true, "updated_by_name" => "Rosa Admin")

      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: 10, schedule_required: true, daily_alert_minutes: 480, weekly_alert_minutes: 2400,
                  expected_lock_version: 0 }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clock_rules_changed", "current_lock_version" => 1)

      audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").sole }
      expect(audit.user_id).to eq(org_admin.id)
      expect(audit.metadata["before"]).to include("early_clock_in_minutes" => nil, "schedule_required" => false)
      expect(audit.metadata["after"]).to include("early_clock_in_minutes" => 15, "schedule_required" => true)

      # Saving the same values again changes nothing and records nothing.
      expect(save_rules!(early_clock_in_minutes: 15, schedule_required: true, daily_alert_minutes: 480, weekly_alert_minutes: 2400)["lock_version"]).to eq(1)
      expect(TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").count }).to eq(1)

      # The rules row is retained; it can't be deleted.
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          TenantScope.with_company(company.id) { TimekeepingClockRule.where(company_id: company.id).delete_all }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /retained/)
    end

    it "saves nothing, and keeps no empty row, when a company that never saved rules saves the defaults" do
      get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(org_admin)
      expect(response.parsed_body["lock_version"]).to eq(0)

      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                  expected_lock_version: 0 }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("saved" => false, "lock_version" => 0, "schedule_required" => false)
      expect(TimekeepingClockRule.unscoped.where(company_id: company.id).count).to eq(0)
      expect(TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").count }).to eq(0)

      # A real change still creates the row.
      expect(save_rules!(schedule_required: true)).to include("saved" => true, "lock_version" => 1)
      expect(TimekeepingClockRule.unscoped.where(company_id: company.id).count).to eq(1)
    end

    it "re-checks write access on the locked company and saves nothing once it was revoked mid-request" do
      get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(reviewer)
      expect(response).to have_http_status(:ok), response.body

      allow(Timekeeping::TimeOnly).to receive(:lock_company!).and_wrap_original do |original, *args|
        original.call(*args).tap { CompanyAssignment.where(user: reviewer, company: company).delete_all }
      end
      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: 10, schedule_required: true, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                  expected_lock_version: 0 }.to_json,
        headers: headers_for(reviewer)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("company_context_unavailable")
      TenantScope.with_company(company.id) do
        expect(TimekeepingClockRule.where(company_id: company.id)).to be_empty
        expect(AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update")).to be_empty
      end
    end

    it "is unavailable to supervisors, other roles and every company without Phone clock" do
      get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(org_admin, target_company: home_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/admin/timekeeping_clock_rules", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)

      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: 0, schedule_required: true, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                  expected_lock_version: 0 }.to_json,
        headers: headers_for(org_admin, target_company: home_company)
      expect(response).to have_http_status(:not_found)
      expect(TimekeepingClockRule.unscoped.where(company_id: home_company.id)).to be_empty

      get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
      expect(response.parsed_body["clock_rules"]).to eq("early_clock_in_minutes" => nil, "schedule_required" => false)
    end
  end

  describe "scheduled clocking rules" do
    it "uses the company early window for opening clock-in and on-time grace, and keeps each shift's own window without one" do
      ids = setup_team!
      at(6, 7, 5) { schedule!(employee_a, "2026-12-07", 540, 1020, early: 5) }

      at(7, 8, 50) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response.parsed_body.dig("schedule_window", "state")).to eq("too_early")
        expect(response.parsed_body.dig("schedule_window", "next_shift", "early_clock_in_minutes")).to eq(5)
      end

      at(7, 8, 40) { save_rules!(early_clock_in_minutes: 15) }

      at(7, 8, 44) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        window = response.parsed_body["schedule_window"]
        expect(window["state"]).to eq("too_early")
        expect(window["message"]).to eq("Your shift starts at 9:00 AM. You can clock in from 8:45 AM.")
        expect(window.dig("next_shift", "early_clock_in_minutes")).to eq(15)
        expect(window.dig("next_shift", "earliest_clock_in_at")).to eq("2026-12-07T08:45:00+10:00")

        clock_in(worker_a, link_a, "p302-early-refused", ids)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "clock_in_too_early", "earliest_clock_in_at" => "2026-12-07T08:45:00+10:00",
          "minutes_until_clock_in" => 1)
      end

      at(7, 8, 50) do
        clock_in(worker_a, link_a, "p302-early-ok", ids)
        expect(response).to have_http_status(:created), response.body
      end
      attendance = TenantScope.with_company(company.id) { TimekeepingShiftAttendance.where(company_id: company.id).sole }
      expect(attendance).to have_attributes(attendance_status: "early", early_clock_in_minutes: 15, unscheduled_review_required: false)
    end

    it "shows the company early window on the worker's own schedule" do
      setup_team!
      at(6, 7, 5) { schedule!(employee_a, "2026-12-07", 540, 1020, early: 5) }

      at(6, 7, 10) do
        get "/api/v1/employee/schedule", headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["upcoming_shifts"].sole).to include("early_clock_in_minutes" => 5, "earliest_clock_in_at" => "2026-12-07T08:55:00+10:00")
      end

      at(6, 7, 15) { save_rules!(early_clock_in_minutes: 20) }

      at(6, 7, 20) do
        get "/api/v1/employee/schedule", headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["upcoming_shifts"].sole).to include("early_clock_in_minutes" => 20, "earliest_clock_in_at" => "2026-12-07T08:40:00+10:00")
        week_shifts = response.parsed_body.dig("my_schedule", "days").flat_map { |day| day["shifts"] }
        expect(week_shifts.sole).to include("early_clock_in_minutes" => 20)
      end
    end

    it "refuses an unscheduled clock-in when a schedule is required, except Flexible hours, and lets a reviewer clock the worker in" do
      ids = setup_team!
      at(7, 9, 0) { save_rules!(schedule_required: true) }

      at(7, 10, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_b, link_b)
        window = response.parsed_body["schedule_window"]
        expect(window).to include("state" => "schedule_required", "schedule_required" => true)
        expect(window["message"]).to include("Ask your manager to clock you in")

        clock_in(worker_b, link_b, "p302-unscheduled", ids)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("schedule_required")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }).to eq(0)

        # Team lists the refusal so a reviewer can recover the time.
        get "/api/v1/admin/timekeeping_team/activity", headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.body).to include("schedule_required")

        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_ins",
          params: { employee_id: employee_b.id, action_key: "p302-staff-in", clocked_in_at: "2026-12-07T10:00:00+10:00",
                    reason: "Covering an unscheduled delivery" }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("attendance", "status")).to eq("unscheduled")
        expect(response.parsed_body.dig("attendance", "unscheduled_review_required")).to be(true)
      end

      at(7, 11, 0) do
        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: { employee_id: employee_b.id, shift_id: TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).sole.id },
                    action_key: "p302-staff-out-2", clocked_out_at: "2026-12-07T11:00:00+10:00", reason: "Delivery done" }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body

        put "/api/v1/admin/timekeeping_assignments/workers/#{employee_b.id}",
          params: { review_group_id: ids[:south], site_ids: [ ids[:site] ], primary_site_id: ids[:site],
                    work_category_ids: [ ids[:kitchen], ids[:prep] ], flexible_hours: true }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:ok), response.body
      end

      at(7, 11, 30) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_b, link_b)
        expect(response.parsed_body.dig("schedule_window", "state")).to eq("unscheduled")
        clock_in(worker_b, link_b, "p302-flexible", ids)
        expect(response).to have_http_status(:created), response.body
      end
      flexible = TenantScope.with_company(company.id) { TimekeepingShiftAttendance.where(company_id: company.id, capture_channel: "phone").sole }
      expect(flexible).to have_attributes(attendance_status: "unscheduled", flexible_hours: true, unscheduled_review_required: false)
    end
  end

  describe "mid-shift work category switches" do
    it "records the worker's switches on one shift, keeps totals whole, and shows each segment in review" do
      ids = setup_team!
      shift_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-cat-in", ids)
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")
      end

      at(7, 8, 0, 30) do
        switch_category(worker_a, link_a, "p302-switch-soon", ids[:prep])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("segment_too_short")
      end

      at(7, 10, 0) do
        switch_category(worker_a, link_a, "p302-switch-1", ids[:prep])
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("switch")).to include("from_work_category_name" => "Kitchen", "to_work_category_name" => "Prep",
          "capture_channel" => "phone", "actor_name" => nil)
        expect(response.parsed_body.dig("work_category", "current_work_category", "name")).to eq("Prep")

        switch_category(worker_a, link_a, "p302-switch-1", ids[:prep])
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        switch_category(worker_a, link_a, "p302-switch-1", ids[:kitchen])
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      end

      at(7, 10, 30) do
        switch_category(worker_a, link_a, "p302-switch-same", ids[:prep])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("same_work_category")

        switch_category(worker_a, link_a, "p302-switch-bar", ids[:bar])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("work_category_not_assigned")

        post "/api/v1/employee/clock/breaks/start", params: { action_key: "p302-rest", break_type: "paid_rest", shift_id: shift_id }.to_json,
          headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:created), response.body
      end

      at(7, 10, 35) do
        switch_category(worker_a, link_a, "p302-switch-on-break", ids[:kitchen])
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("on_break")

        post "/api/v1/employee/clock/breaks/end", params: { action_key: "p302-rest-end", shift_id: shift_id }.to_json,
          headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:ok), response.body
      end

      at(7, 11, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        work = response.parsed_body["work_category"]
        expect(work["segments"].map { |row| [ row["work_category_name"], row["ended_at"] ] })
          .to eq([ [ "Kitchen", "2026-12-07T10:00:00+10:00" ], [ "Prep", nil ] ])
        expect(work["segments"].sum { |row| row["worked_seconds"] }).to eq(3 * 3600)
      end

      at(7, 12, 0) do
        clock_out(worker_a, link_a, "p302-cat-out")
        expect(response).to have_http_status(:ok), response.body
        switch_category(worker_a, link_a, "p302-switch-after", ids[:kitchen])
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("not_clocked_in")
      end

      shift = TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).sole }
      expect(shift.worked_seconds).to eq(4 * 3600)

      detail = review_detail(shift_id)
      expect(detail.dig("work_category", "by_category")).to contain_exactly(
        { "work_category_id" => ids[:kitchen].to_s, "work_category_name" => "Kitchen", "worked_seconds" => 2 * 3600 },
        { "work_category_id" => ids[:prep].to_s, "work_category_name" => "Prep", "worked_seconds" => 2 * 3600 }
      )
      expect(detail["history"].map { |event| event["kind"] }).to include("work_category_switch")
      expect(detail["history"].find { |event| event["kind"] == "work_category_switch" }["summary"]).to eq("Switched work from Kitchen to Prep")

      # The worker's switches are append-only.
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          TenantScope.with_company(company.id) { TimekeepingWorkCategorySwitch.where(company_id: company.id).update_all(to_work_category_name: "X") }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_shift#switch_work_category").sole }
      expect(audit.metadata).to include("shift_id" => shift.id, "capture_channel" => "phone")
    end

    it "lists every switch on the worker's own Recent shifts, in order, with names and times only (PR-D #7)" do
      ids = setup_team!
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "prd-in", ids)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "work_category_switches")).to eq([])
      end
      at(7, 10, 0) { switch_category(worker_a, link_a, "prd-switch-1", ids[:prep]) }
      at(7, 11, 30) { switch_category(worker_a, link_a, "prd-switch-2", ids[:kitchen]) }
      at(7, 12, 0) do
        clock_out(worker_a, link_a, "prd-out")
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "work_category_switches").size).to eq(2)
      end

      at(7, 12, 5) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:ok), response.body
        recent = response.parsed_body.fetch("recent_shifts").first
        expect(recent.dig("work_choice", "work_category_name")).to eq("Kitchen")
        switches = recent.fetch("work_category_switches")
        expect(switches.map { |row| row.except("id") }).to eq([
          { "sequence_number" => 1, "from_work_category_name" => "Kitchen", "to_work_category_id" => ids[:prep].to_s,
            "to_work_category_name" => "Prep", "switched_at" => "2026-12-07T10:00:00+10:00", "capture_channel" => "phone" },
          { "sequence_number" => 2, "from_work_category_name" => "Prep", "to_work_category_id" => ids[:kitchen].to_s,
            "to_work_category_name" => "Kitchen", "switched_at" => "2026-12-07T11:30:00+10:00", "capture_channel" => "phone" }
        ])
        # Who recorded a switch stays on the staff screens.
        expect(switches.flat_map(&:keys)).not_to include("actor_name", "reason")
      end
    end

    it "refuses a switch after midnight when the date the overnight shift started is period locked" do
      ids = setup_team!
      at(7, 22, 0) do
        clock_in(worker_a, link_a, "p302-night-in", ids)
        expect(response).to have_http_status(:created), response.body
      end

      TenantScope.with_company(company.id) do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 7), ends_on: Date.new(2026, 12, 7), status: "locked",
          lock_reason: "Reviewed", locked_by_user: org_admin, locked_at: Time.current, action_key: "p302-lock-dec-7", request_fingerprint: "d" * 64)
      end

      at(8, 1, 0) do
        switch_category(worker_a, link_a, "p302-night-switch", ids[:prep])
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")
        expect(TenantScope.with_company(company.id) { TimekeepingWorkCategorySwitch.where(company_id: company.id).count }).to eq(0)
      end
    end

    it "lets a reviewer in the worker's group record a missed switch with a reason, never as Sign in as or for an outside group" do
      ids = setup_team!
      shift_id = nil
      at(7, 8, 0) do
        clock_in(worker_b, link_b, "p302-ben-in", ids)
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")
      end

      body = { employee_id: employee_b.id, shift_id: shift_id, action_key: "p302-staff-switch", work_category_id: ids[:prep],
               switched_at: "2026-12-07T09:30:00+10:00", reason: "Ben moved to prep and forgot to switch" }
      at(7, 10, 0) do
        post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches", params: body.to_json, headers: impersonated_headers(reviewer)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

        post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches", params: body.merge(reason: " ").to_json, headers: headers_for(reviewer)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_reason")

        post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches",
          params: body.merge(switched_at: "2026-12-07T10:30:00+10:00", action_key: "p302-staff-future").to_json, headers: headers_for(reviewer)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("future_switch_time")

        # The supervisor reviews North only; Ben is in South.
        post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches", params: body.to_json, headers: headers_for(supervisor)
        expect(response).to have_http_status(:forbidden)

        post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches", params: body.to_json, headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["switch"]).to include("capture_channel" => "manual_recovery", "actor_name" => "Rita Reviewer",
          "reason" => "Ben moved to prep and forgot to switch", "switched_at" => "2026-12-07T09:30:00+10:00")

        # Who's working shows the current category and what the worker may switch to.
        get "/api/v1/admin/timekeeping_team/whos_working", headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body
        ben_row = response.parsed_body["working"].find { |row| row["employee_id"] == employee_b.id }
        expect(ben_row).to include("work_category_id" => ids[:prep].to_s, "work_category_name" => "Prep")
        expect(ben_row["allowed_work_categories"].map { |row| row["name"] }).to eq(%w[Kitchen Prep])
      end

      at(7, 11, 0) { clock_out(worker_b, link_b, "p302-ben-out") }
      detail = review_detail(shift_id)
      expect(detail.dig("work_category", "segments").map { |row| [ row["work_category_name"], row["worked_seconds"] ] })
        .to eq([ [ "Kitchen", 5400 ], [ "Prep", 5400 ] ])
      staff_event = detail["history"].find { |event| event["kind"] == "work_category_switch" }
      expect(staff_event).to include("actor" => "Rita Reviewer", "channel" => "staff_assisted", "reason" => "Ben moved to prep and forgot to switch")
    end
  end

  describe "closing a shift that has a recorded category switch" do
    def segments_of(detail)
      detail.dig("work_category", "segments").map { |row| [ row["work_category_name"], row["worked_seconds"] ] }
    end

    it "refuses a staff-assisted or worker-recovered clock-out before the switch and accepts one after it" do
      ids = setup_team!
      shift_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-close-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 10, 0) do
        switch_category(worker_a, link_a, "p302-close-switch", ids[:prep])
        expect(response).to have_http_status(:created), response.body
      end

      at(7, 12, 0) do
        out = { employee_id: employee_a.id, shift_id: shift_id, reason: "Left early per the gate log" }
        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: out.merge(action_key: "p302-close-early", clocked_out_at: "2026-12-07T09:45:00+10:00").to_json, headers: headers_for(reviewer)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

        post "/api/v1/employee/clock/recoveries",
          params: { action_key: "p302-recover-early", recovery_kind: "missed_clock_out", recovery_source: "missed_punch", shift_id: shift_id,
                    clocked_out_at: "2026-12-07T09:45:00+10:00", reason: "Forgot to clock out" }.to_json,
          headers: worker_headers(worker_a, link_a)
        expect(response.status).to be >= 400
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).status }).to eq("working")

        post "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
          params: out.merge(action_key: "p302-close-late", clocked_out_at: "2026-12-07T11:00:00+10:00").to_json, headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body
      end

      detail = review_detail(shift_id)
      expect(segments_of(detail)).to eq([ [ "Kitchen", 2 * 3600 ], [ "Prep", 3600 ] ])
    end

    it "closes a 12-hour shift no earlier than a switch recorded after the 12-hour mark" do
      ids = setup_team!
      shift_id = nil
      at(7, 6, 0) do
        clock_in(worker_a, link_a, "p302-stuck-switch-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 18, 10) do
        switch_category(worker_a, link_a, "p302-stuck-switch", ids[:prep])
        expect(response).to have_http_status(:created), response.body
      end
      at(7, 18, 30) { expect(Timekeeping::StuckShifts.new.sweep!).to eq(1) }

      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        switch = TimekeepingWorkCategorySwitch.find_by!(company_id: company.id, shift_id: shift.id)
        expect(shift.clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 10))
        expect(switch.switched_at).to be <= shift.clocked_out_at
      end
      at(7, 19, 0) do
        detail = review_detail(shift_id, user: supervisor, base: "supervisor")
        expect(detail.dig("auto_closure", "closed_at")).to eq("2026-12-07T18:10:00+10:00")
        expect(segments_of(detail).sum(&:last)).to eq(detail.dig("compensable_time", "known_compensable_worked_seconds"))
      end
    end

    it "skips a 12-hour close whose sweep started before a switch committed, and closes it on the next sweep" do
      ids = setup_team!
      shift_id = nil
      at(7, 6, 0) do
        clock_in(worker_a, link_a, "p302-race-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 18, 40) do
        switch_category(worker_a, link_a, "p302-race-switch", ids[:prep])
        expect(response).to have_http_status(:created), response.body
      end

      # A sweep that read the clock at 18:30, before the 18:40 switch took the shift lock.
      at(7, 18, 41) do
        closed = TenantScope.with_company(company.id) do
          Timekeeping::StuckShifts.new.close_overdue!(company: company, shift_id: shift_id, now: guam.local(2026, 12, 7, 18, 30))
        end
        expect(closed).to be_nil
        TenantScope.with_company(company.id) do
          expect(TimekeepingShift.find(shift_id)).to have_attributes(status: "working", clocked_out_at: nil)
          expect(TimekeepingShiftAutoClosure.where(company_id: company.id, shift_id: shift_id)).to be_empty
        end
      end

      at(7, 18, 50) { expect(Timekeeping::StuckShifts.new.sweep!).to eq(1) }
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        expect(shift.clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 40))
        expect(TimekeepingWorkCategorySwitch.find_by!(company_id: company.id, shift_id: shift.id).switched_at).to be <= shift.clocked_out_at
      end
    end

    it "keeps segments whole when a reviewer's correction moves the clock-out before a switch or the clock-in after it" do
      ids = setup_team!
      shift_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-corr-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 10, 0) { switch_category(worker_a, link_a, "p302-corr-switch", ids[:prep]) }
      at(7, 12, 0) { clock_out(worker_a, link_a, "p302-corr-out") }

      at(7, 13, 0) do
        detail = review_detail(shift_id)
        correct = lambda do |key, from, to, current|
          post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
            params: { action_key: key, corrected_clocked_in_at: from, corrected_clocked_out_at: to, reason: "Per the gate log",
                      expected_correction_revision: current.dig("source_revision", "correction_revision"),
                      expected_decision_number: current.dig("source_revision", "decision_number"),
                      expected_revision_token: current.dig("source_revision", "revision_token") }.to_json,
            headers: headers_for(reviewer)
          expect(response).to have_http_status(:created), response.body
          response.parsed_body["shift"]
        end

        # The reviewer's corrected interval is the record: a switch after it drops out.
        early = correct.call("p302-corr-early", "2026-12-07T08:00:00+10:00", "2026-12-07T09:30:00+10:00", detail)
        expect(segments_of(early)).to eq([ [ "Kitchen", 90 * 60 ] ])

        # A switch at or before the corrected clock-in sets the starting category.
        late = correct.call("p302-corr-late", "2026-12-07T10:30:00+10:00", "2026-12-07T12:00:00+10:00", early)
        expect(segments_of(late)).to eq([ [ "Prep", 90 * 60 ] ])
      end
    end
  end

  describe "daily and weekly hours alerts" do
    it "alerts the worker and reviewers in their own groups on the Guam work date and workweek, with hours only" do
      ids = setup_team!
      at(6, 7, 30) { save_rules!(daily_alert_minutes: 240, weekly_alert_minutes: 360) }

      at(7, 8, 0) { clock_in(worker_a, link_a, "p302-mon-in", ids) }
      at(7, 11, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        alerts = response.parsed_body["hours_alerts"]
        expect(alerts).to include("work_date" => "2026-12-07", "workweek_started_on" => "2026-12-06", "workweek_ends_on" => "2026-12-12",
          "triggered" => false)
        expect(alerts["daily"]).to eq("threshold_minutes" => 240, "worked_seconds" => 3 * 3600, "exceeded" => false)
      end
      at(7, 12, 30) do
        clock_out(worker_a, link_a, "p302-mon-out")
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        alerts = response.parsed_body["hours_alerts"]
        expect(alerts.dig("daily", "exceeded")).to be(true)
        expect(alerts.dig("weekly", "exceeded")).to be(false)
      end

      tuesday_id = nil
      at(8, 8, 0) do
        clock_in(worker_a, link_a, "p302-tue-in", ids)
        tuesday_id = response.parsed_body.dig("shift", "id")
        clock_in(worker_b, link_b, "p302-ben-tue-in", ids)
      end
      at(8, 10, 0) do
        clock_out(worker_a, link_a, "p302-tue-out")
        clock_out(worker_b, link_b, "p302-ben-tue-out")
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        alerts = response.parsed_body["hours_alerts"]
        expect(alerts["daily"]).to include("worked_seconds" => 2 * 3600, "exceeded" => false)
        expect(alerts["weekly"]).to include("worked_seconds" => (4.5 * 3600).to_i + 2 * 3600, "exceeded" => true)
        expect(alerts["triggered"]).to be(true)

        get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["shifts"]
        # Each row shows its own work date and the total for its whole workweek.
        expect(rows.map { |row| row.dig("employee", "full_name") }.uniq).to eq([ "Ana Cruz" ])
        expect(rows.map { |row| [ row.dig("hours_alert", "work_date"), row.dig("hours_alert", "daily", "exceeded"), row.dig("hours_alert", "weekly", "exceeded") ] })
          .to contain_exactly([ "2026-12-07", true, true ], [ "2026-12-08", false, true ])
        expect(response.parsed_body.dig("summary", "hours_alert_count")).to eq(2)
        expect(response.body).not_to match(/pay_rate|hourly_rate|gross|net_pay|wage|pay_basis|standard_weekly_hours/i)

        get "/api/v1/admin/timekeeping_reviews", params: { flag: "hours_alert" }, headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["shifts"].map { |row| row.dig("employee", "full_name") }.uniq).to eq([ "Ana Cruz" ])
        expect(response.parsed_body.dig("filters", "flag")).to eq("hours_alert")

        get "/api/v1/admin/timekeeping_reviews", params: { flag: "nope" }, headers: headers_for(reviewer)
        expect(response).to have_http_status(:unprocessable_entity)

        # A denied shift no longer counts, as in AIRE.
        token = review_detail(tuesday_id).dig("source_revision", "revision_token")
        post "/api/v1/admin/timekeeping_reviews/shifts/#{tuesday_id}/decisions",
          params: { action_key: "p302-deny", review_status: "denied", reason: "Not worked", expected_correction_revision: 0,
                    expected_decision_number: 0, expected_revision_token: token }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response.parsed_body.dig("hours_alerts", "weekly", "exceeded")).to be(false)
      end

      # A new Sunday workweek starts at zero.
      at(13, 9, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        alerts = response.parsed_body["hours_alerts"]
        expect(alerts).to include("workweek_started_on" => "2026-12-13", "triggered" => false)
        expect(alerts.dig("weekly", "worked_seconds")).to eq(0)
      end
    end
  end

  describe "hours alerts across review groups and corrections" do
    def reassign_worker!(employee, group_id, ids)
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: group_id, site_ids: [ ids[:site] ], primary_site_id: ids[:site],
                  work_category_ids: [ ids[:kitchen], ids[:prep] ], flexible_hours: false }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end

    it "judges the alert on all of a worker's time but shows a restricted reviewer only their own groups' hours, on reads and writes" do
      ids = setup_team!
      at(6, 7, 30) { save_rules!(daily_alert_minutes: 480, weekly_alert_minutes: 2400) }

      north_id = south_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-north-in", ids)
        north_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 12, 0) do
        clock_out(worker_a, link_a, "p302-north-out")
        reassign_worker!(employee_a, ids[:south], ids)
      end
      at(7, 13, 0) do
        clock_in(worker_a, link_a, "p302-south-in", ids)
        south_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 18, 0) { clock_out(worker_a, link_a, "p302-south-out") }

      at(7, 19, 0) do
        # Group North's supervisor: the alert fired (4 h + 5 h passes 8 h), but only North's 4 h is shown.
        get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor)
        expect(response).to have_http_status(:ok), response.body
        row = response.parsed_body["shifts"].sole
        expect(row["id"].to_s).to eq(north_id.to_s)
        expect(row["hours_alert"]).to include("triggered" => true)
        expect(row.dig("hours_alert", "daily")).to eq(
          "threshold_minutes" => 480, "worked_seconds" => 14_400, "exceeded" => true, "scope" => "review_group_scoped"
        )
        expect(row.dig("hours_alert", "weekly")).to eq(
          "threshold_minutes" => 2400, "worked_seconds" => 14_400, "exceeded" => false, "scope" => "review_group_scoped"
        )
        expect(response.parsed_body.dig("summary", "hours_alert_count")).to eq(1)
        expect(response.body).not_to include("32400")

        detail = review_detail(north_id, user: supervisor, base: "supervisor")
        expect(detail.dig("hours_alert", "daily")).to include("worked_seconds" => 14_400, "exceeded" => true, "scope" => "review_group_scoped")
        expect(detail.dig("hours_alert", "weekly", "worked_seconds")).to eq(14_400)

        # A reviewer of both groups sees the whole day.
        get "/api/v1/admin/timekeeping_reviews", headers: headers_for(reviewer)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["shifts"].index_by { |shift| shift["id"].to_s }
        expect(rows.keys).to contain_exactly(north_id.to_s, south_id.to_s)
        expect(rows[north_id.to_s]["hours_alert"]["daily"]).to include("worked_seconds" => 32_400, "exceeded" => true, "scope" => "complete")

        # A decision's response carries the same group-scoped alert.
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{north_id}/decisions",
          params: { action_key: "p302-north-approve", review_status: "approved", reason: "Hours look right", expected_correction_revision: 0,
                    expected_decision_number: 0,
                    expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "hours_alert", "daily")).to include("worked_seconds" => 14_400, "exceeded" => true, "scope" => "review_group_scoped")
        expect(response.parsed_body.dig("shift", "hours_alert", "weekly", "worked_seconds")).to eq(14_400)
        expect(response.body).not_to include("32400")

        # So does a correction's, from the corrected time (3.5 h here, 5 h outside the group).
        detail = review_detail(north_id, user: supervisor, base: "supervisor")
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{north_id}/corrections",
          params: { action_key: "p302-north-correct", corrected_clocked_in_at: "2026-12-07T08:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-07T11:30:00+10:00", reason: "Left at 11:30 per the gate log",
                    expected_correction_revision: 0, expected_decision_number: 1,
                    expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "hours_alert", "daily")).to include("worked_seconds" => 12_600, "exceeded" => true, "scope" => "review_group_scoped")
        expect(response.parsed_body.dig("shift", "hours_alert", "weekly", "worked_seconds")).to eq(12_600)
      end
    end

    it "counts a denied shift again once a later correction supersedes the denial, and keeps an unrevised denial out" do
      ids = setup_team!
      at(6, 7, 30) { save_rules!(weekly_alert_minutes: 360) }

      monday_id = tuesday_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-mon-in", ids)
        monday_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 12, 30) { clock_out(worker_a, link_a, "p302-mon-out") }
      at(8, 8, 0) do
        clock_in(worker_a, link_a, "p302-tue-in", ids)
        tuesday_id = response.parsed_body.dig("shift", "id")
      end
      at(8, 10, 0) { clock_out(worker_a, link_a, "p302-tue-out") }

      at(8, 11, 0) do
        # 4.5 h + 2 h passes the 6 h weekly alert.
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response.parsed_body.dig("hours_alerts", "weekly")).to include("worked_seconds" => 6.5 * 3600, "exceeded" => true)

        token = review_detail(tuesday_id).dig("source_revision", "revision_token")
        post "/api/v1/admin/timekeeping_reviews/shifts/#{tuesday_id}/decisions",
          params: { action_key: "p302-deny-tue", review_status: "denied", reason: "Not worked", expected_correction_revision: 0,
                    expected_decision_number: 0, expected_revision_token: token }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body

        # The denial stands: the worker and the reviewer's rows leave Tuesday out.
        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response.parsed_body.dig("hours_alerts", "weekly")).to include("worked_seconds" => 4.5 * 3600, "exceeded" => false)
        expect(review_detail(monday_id).dig("hours_alert", "weekly")).to include("worked_seconds" => 4.5 * 3600, "exceeded" => false)

        # A correction supersedes the denial and sends the shift back to pending.
        detail = review_detail(tuesday_id)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{tuesday_id}/corrections",
          params: { action_key: "p302-correct-tue", corrected_clocked_in_at: "2026-12-08T08:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-08T10:30:00+10:00", reason: "Worked after all",
                    expected_correction_revision: 0, expected_decision_number: 1,
                    expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "current_review_status")).to eq("pending")
        expect(response.parsed_body.dig("shift", "hours_alert", "weekly")).to include("worked_seconds" => 7 * 3600, "exceeded" => true)

        get "/api/v1/employee/clock", headers: worker_headers(worker_a, link_a)
        expect(response.parsed_body.dig("hours_alerts", "weekly")).to include("worked_seconds" => 7 * 3600, "exceeded" => true)
        expect(review_detail(monday_id).dig("hours_alert", "weekly")).to include("worked_seconds" => 7 * 3600, "exceeded" => true)
      end
    end
  end

  describe "hours alert totals by effective date and workweek" do
    def worker_totals(now)
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        Timekeeping::HoursAlerts.worker_payload(company: company, clock_subject: subject, now: now)
      end
    end

    it "counts a shift a reviewer corrected from an earlier week into this one" do
      ids = setup_team!
      at(6, 7, 30) { save_rules!(daily_alert_minutes: 60, weekly_alert_minutes: 120) }
      shift_id = nil
      at(7, 8, 0) do
        clock_in(worker_a, link_a, "p302-move-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 16, 0) { clock_out(worker_a, link_a, "p302-move-out") }

      at(15, 9, 0) do
        detail = review_detail(shift_id)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: { action_key: "p302-move-correct", corrected_clocked_in_at: "2026-12-14T08:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-14T16:00:00+10:00", reason: "Entered on the wrong week",
                    expected_correction_revision: 0, expected_decision_number: 0,
                    expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "hours_alert")).to include("work_date" => "2026-12-14", "workweek_started_on" => "2026-12-13")
        expect(response.parsed_body.dig("shift", "hours_alert", "weekly")).to include("worked_seconds" => 8 * 3600, "exceeded" => true)
      end

      totals = worker_totals(guam.local(2026, 12, 15, 9, 0))
      expect(totals).to include("workweek_started_on" => "2026-12-13")
      expect(totals.dig("weekly", "worked_seconds")).to eq(8 * 3600)
      # The week it moved out of no longer counts it.
      expect(worker_totals(guam.local(2026, 12, 7, 17, 0)).dig("weekly", "worked_seconds")).to eq(0)
    end

    it "buckets a shift by the workweek rule in effect for its date after the workweek start changes" do
      ids = setup_team!
      at(6, 7, 30) { save_rules!(weekly_alert_minutes: 120) }
      at(7, 8, 0) { clock_in(worker_a, link_a, "p302-week-in", ids) }
      at(7, 12, 0) { clock_out(worker_a, link_a, "p302-week-out") }
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.where(company_id: company.id).sole.workweek_started_on).to eq(Date.new(2026, 12, 6))
        # The workweek moves to Monday, starting Monday Dec 7, after the shift was recorded.
        CompanyWorkweek.find_by!(company_id: company.id, ends_on: nil).update!(ends_on: Date.new(2026, 12, 6))
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 12, 7), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Monday Guam workweek"
        )
      end

      totals = worker_totals(guam.local(2026, 12, 8, 9, 0))
      expect(totals).to include("workweek_started_on" => "2026-12-07")
      expect(totals.dig("weekly", "worked_seconds")).to eq(4 * 3600)
      expect(totals.dig("weekly", "exceeded")).to be(true)
    end
  end

  describe "12-hour open shift closed into review" do
    it "keeps the system close and the original clock-in beside a supervisor's correction, refusing self-review and Sign in as" do
      ids = setup_team!
      shift_ids = {}
      at(7, 6, 0) do
        [ [ :a, worker_a, link_a ], [ :s, supervisor, link_s ] ].each do |key, user, link|
          clock_in(user, link, "p302-stuck-#{key}", ids)
          expect(response).to have_http_status(:created), response.body
          shift_ids[key] = response.parsed_body.dig("shift", "id")
        end
      end

      at(7, 18, 30) { expect(Timekeeping::StuckShifts.new.sweep!).to eq(2) }

      at(7, 19, 0) do
        detail = review_detail(shift_ids[:a], user: supervisor, base: "supervisor")
        expect(detail["auto_closure"]).to include(
          "author" => "system", "original_clocked_in_at" => "2026-12-07T06:00:00+10:00",
          "closed_at" => "2026-12-07T18:00:00+10:00"
        )
        expect(detail.dig("auto_closure", "review_outcome")).to include("corrected" => false, "review_status" => "pending")

        correction = {
          action_key: "p302-correct-a", corrected_clocked_in_at: "2026-12-07T06:00:00+10:00", corrected_clocked_out_at: "2026-12-07T14:00:00+10:00",
          reason: "Left at 2 PM per the gate log", expected_correction_revision: 0, expected_decision_number: 0,
          expected_revision_token: detail.dig("source_revision", "revision_token")
        }
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_ids[:a]}/corrections", params: correction.to_json,
          headers: impersonated_headers(supervisor)
        expect(response).to have_http_status(:forbidden)
        # The supervisor workspace refuses Sign in as sessions before any write.
        expect(response.parsed_body["code"]).to eq("view_as_forbidden")

        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_ids[:a]}/corrections", params: correction.to_json,
          headers: headers_for(supervisor, extra: { ViewAsGrant::HEADER => "1" })
        expect(response).to have_http_status(:forbidden)

        own = review_detail(shift_ids[:s], user: reviewer)
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_ids[:s]}/corrections",
          params: correction.merge(action_key: "p302-correct-own", expected_revision_token: own.dig("source_revision", "revision_token")).to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")

        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_ids[:a]}/corrections", params: correction.to_json, headers: headers_for(supervisor)
        expect(response).to have_http_status(:created), response.body

        detail = review_detail(shift_ids[:a], user: supervisor, base: "supervisor")
        expect(detail.dig("auto_closure", "original_clocked_in_at")).to eq("2026-12-07T06:00:00+10:00")
        expect(detail.dig("auto_closure", "closed_at")).to eq("2026-12-07T18:00:00+10:00")
        expect(detail.dig("auto_closure", "review_outcome")).to include(
          "corrected" => true, "corrected_clocked_out_at" => "2026-12-07T14:00:00+10:00",
          "corrected_worked_seconds" => 8 * 3600, "corrected_by" => "Sam Supervisor"
        )
        expect(detail["history"].map { |event| event["kind"] }).to include("clock_in", "auto_close", "correction")
        expect(response.body).not_to match(/pay_rate|hourly_rate|gross|net_pay|pay_basis|standard_weekly_hours/i)
      end

      TenantScope.with_company(company.id) do
        closure = TimekeepingShiftAutoClosure.find_by!(company_id: company.id, shift_id: shift_ids[:a])
        expect(closure.original_clocked_in_at).to eq(guam.local(2026, 12, 7, 6, 0))
        expect(closure.closed_at).to eq(guam.local(2026, 12, 7, 18, 0))
        expect do
          ApplicationRecord.transaction(requires_new: true) { closure.update_columns(closed_at: guam.local(2026, 12, 7, 14, 0)) }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        correction = TimekeepingShiftCorrection.find_by!(company_id: company.id, shift_id: shift_ids[:a])
        expect(correction.actor_user_id).to eq(supervisor.id)
        expect do
          ApplicationRecord.transaction(requires_new: true) { correction.update_columns(reason: "edited") }
        end.to raise_error(ActiveRecord::StatementInvalid)
      end
    end

    it "returns the auto-closed shift's reviewed outcome to pending once a correction follows a send back" do
      ids = setup_team!
      shift_id = nil
      at(7, 6, 0) do
        clock_in(worker_a, link_a, "p302-sendback-in", ids)
        shift_id = response.parsed_body.dig("shift", "id")
      end
      at(7, 18, 30) { expect(Timekeeping::StuckShifts.new.sweep!).to eq(1) }

      at(7, 19, 0) do
        detail = review_detail(shift_id, user: supervisor, base: "supervisor")
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_id}/decisions",
          params: { action_key: "p302-send-back", review_status: "needs_correction", reason: "Check the gate log", expected_correction_revision: 0,
                    expected_decision_number: 0, expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "auto_closure", "review_outcome", "review_status")).to eq("needs_correction")

        detail = review_detail(shift_id, user: supervisor, base: "supervisor")
        expect(detail.dig("auto_closure", "review_outcome", "review_status")).to eq("needs_correction")
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: { action_key: "p302-after-send-back", corrected_clocked_in_at: "2026-12-07T06:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-07T14:00:00+10:00", reason: "Left at 2 PM per the gate log",
                    expected_correction_revision: 0, expected_decision_number: 1,
                    expected_revision_token: detail.dig("source_revision", "revision_token") }.to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "current_review_status")).to eq("pending")
        expect(response.parsed_body.dig("shift", "auto_closure", "review_outcome")).to include("corrected" => true, "review_status" => "pending")

        detail = review_detail(shift_id, user: supervisor, base: "supervisor")
        expect(detail["current_review_status"]).to eq("pending")
        expect(detail.dig("auto_closure", "review_outcome", "review_status")).to eq("pending")
      end
    end
  end
end
