# frozen_string_literal: true

require "rails_helper"

# p2.08 (Phase 2 J5): weekly schedule board, presets, bulk scheduling, clear
# week, My Schedule / My Upcoming Shifts, the clock-in window with
# early/on-time/late attendance, after-shift refusal, the Flexible hours
# exemption for unscheduled review, audited staff-assisted recovery, and the
# reviewer-scoped Who's Working and Team Activity views.
#
# Demo requests carry the demo subdomain's real Origin and azp; the demo
# origin checks are not stubbed.
RSpec.describe "Timekeeping schedule, attendance and team views", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }

  let!(:organization) { create(:organization) }
  let!(:demo_company) do
    create(:company,
      organization: organization,
      name: "Reef Demo Services",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "reef-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "reef-demo" })
  end
  let!(:other_demo_company) do
    create(:company,
      organization: organization,
      name: "Tide Demo Services",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tide-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tide-demo" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Client Co", demo: false) }

  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: demo_company, clerk_id: "user_p208_admin", email: "admin@p208-demo.example")
  end
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: demo_company, clerk_id: "user_p208_reviewer", email: "reviewer@p208-demo.example")
  end
  let!(:ungrouped_manager) do
    create(:user, role: :manager, organization: organization, company: demo_company, clerk_id: "user_p208_ungrouped", email: "ungrouped@p208-demo.example")
  end
  let!(:accountant) do
    create(:user, role: :accountant, organization: organization, company: demo_company, clerk_id: "user_p208_acct", email: "acct@p208-demo.example")
  end

  def make_employee(first, last)
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, department: nil, first_name: first, last_name: last, email: "#{first.downcase}@p208-demo.example")
    end
  end

  let!(:ana) { make_employee("Ana", "Cruz") }
  let!(:ben) { make_employee("Ben", "Santos") }
  let!(:cora) { make_employee("Cora", "Lim") }
  let!(:dev) { make_employee("Dev", "Ramos") }

  def make_worker(employee, clerk_id)
    user = create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: clerk_id, email: employee.email)
    link = TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee, user: user, status: "active", activated_at: 2.days.ago)
    end
    [ user, link ]
  end

  let(:demo_origin) { "https://#{demo_company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  def staff_headers(user, company = demo_company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "Origin" => demo_origin
    )
  end

  def at(day, hour, minute = 0, &block)
    travel_to(guam.local(2026, 12, day, hour, minute, 0), &block)
  end

  def json_post(path, body, headers)
    post path, params: body.to_json, headers: headers.merge("CONTENT_TYPE" => "application/json")
  end

  def clock_in(user, link, key)
    json_post("/api/v1/employee/clock/in", { action_key: key }, worker_headers(user, link))
  end

  def clock_out(user, link, key)
    json_post("/api/v1/employee/clock/out", { action_key: key }, worker_headers(user, link))
  end

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |key| ENV[key] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben cora dev].map { |name| "#{name}@p208-demo.example" }.join(",")
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 6, 0, 0))
    example.run
  ensure
    travel_back
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    [ demo_company, other_demo_company ].each do |company|
      enable_employee_app!(company, subdomain: true)
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      end
    end
    TenantSubdomainRegistry.invalidate!
    CompanyAssignment.create!(user: reviewer, company: demo_company)
    CompanyAssignment.create!(user: ungrouped_manager, company: demo_company)
    CompanyAssignment.create!(user: accountant, company: demo_company)
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(demo_company)
  end

  # Two review groups: Front (Ana, Cora, Dev) reviewed by `reviewer`, Back
  # (Ben, with Flexible hours) reviewed by nobody in these examples.
  def set_up_groups!
    json_post("/api/v1/admin/timekeeping_assignments/review_groups", { name: "Front" }, staff_headers(org_admin))
    expect(response).to have_http_status(:created), response.body
    front = response.parsed_body.dig("review_group", "id")
    json_post("/api/v1/admin/timekeeping_assignments/review_groups", { name: "Back" }, staff_headers(org_admin))
    back = response.parsed_body.dig("review_group", "id")
    json_post("/api/v1/admin/timekeeping_assignments/review_groups/#{front}/reviewers", { user_id: reviewer.id }, staff_headers(org_admin))
    expect(response).to have_http_status(:created), response.body

    { ana => [ front, false ], ben => [ back, true ], cora => [ front, false ], dev => [ front, false ] }.each do |employee, (group, flexible)|
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: group, flexible_hours: flexible }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("assignment", "flexible_hours")).to eq(flexible)
    end
    { front: front, back: back }
  end

  def create_day_preset!
    json_post("/api/v1/admin/timekeeping_schedule_board/presets",
      { name: "Day shift", start_time_minutes: 540, end_time_minutes: 1020, early_clock_in_minutes: 5 },
      staff_headers(org_admin))
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("preset", "id")
  end

  def bulk_schedule!(preset_id, employees, dates)
    json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
      { preset_id: preset_id, employee_ids: employees.map(&:id), work_dates: dates },
      staff_headers(org_admin))
  end

  describe "weekly board, presets, bulk scheduling and clear week" do
    it "bulk-creates shifts from a preset all or nothing, shows the Guam week board, and keeps worked shifts when clearing a test week" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      set_up_groups!
      preset_id = create_day_preset!

      json_post("/api/v1/admin/timekeeping_schedule_board/presets",
        { name: "day shift", start_time_minutes: 600, end_time_minutes: 660 }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("duplicate_preset")

      bulk_schedule!(preset_id, [ ana, ben, cora, dev ], %w[2026-12-07 2026-12-08])
      expect(response).to have_http_status(:created), response.body
      created = response.parsed_body.fetch("scheduled_shifts")
      expect(created.length).to eq(8)
      expect(created.first).to include("starts_at" => "2026-12-07T09:00:00+10:00", "ends_at" => "2026-12-07T17:00:00+10:00",
        "early_clock_in_minutes" => 5, "preset_name" => "Day shift", "worked" => false)

      audit = TenantScope.with_company(demo_company.id) { AuditLog.where(company_id: demo_company.id).where(action: "timekeeping_scheduled_shift#bulk_create").last }
      expect(audit.metadata["scheduled_shift_ids"].length).to eq(8)
      expect(audit.user_id).to eq(org_admin.id)

      # Overlap with any existing shift rejects the whole batch.
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id, ben.id ], work_dates: %w[2026-12-07 2026-12-09], start_time_minutes: 960, end_time_minutes: 1200 },
        staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("scheduled_shift_overlap")
      expect(response.parsed_body["conflicts"].map { |row| [ row["employee_id"], row["work_date"] ] })
        .to contain_exactly([ ana.id, "2026-12-07" ], [ ben.id, "2026-12-07" ])
      expect(TenantScope.with_company(demo_company.id) { TimekeepingScheduledShift.where(company_id: demo_company.id).count }).to eq(8)

      [
        [ { employee_ids: [], work_dates: [ "2026-12-07" ], preset_id: preset_id }, "invalid_employee" ],
        [ { employee_ids: [ ana.id ], work_dates: [ "12/07/2026" ], preset_id: preset_id }, "invalid_work_date" ],
        [ { employee_ids: [ ana.id ], work_dates: [ "2028-12-07" ], preset_id: preset_id }, "invalid_work_date" ],
        [ { employee_ids: [ ana.id ], work_dates: [ "2026-12-10" ], start_time_minutes: 600, end_time_minutes: 540 }, "invalid_shift_times" ]
      ].each do |body, code|
        json_post("/api/v1/admin/timekeeping_schedule_board/shifts", body, staff_headers(org_admin))
        expect(response).to have_http_status(:unprocessable_entity), body.inspect
        expect(response.parsed_body["code"]).to eq(code)
      end

      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-09" }, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      board = response.parsed_body
      expect(board["week_start"]).to eq("2026-12-06")
      expect(board["days"]).to eq((6..12).map { |d| format("2026-12-%02d", d) })
      expect(board["summary"]).to include("scheduled_count" => 8, "scheduled_seconds" => 8 * 8 * 3600)
      ana_row = board["workers"].find { |row| row["employee_id"] == ana.id }
      expect(ana_row["shifts"].map { |row| row["work_date"] }).to eq(%w[2026-12-07 2026-12-08])
      expect(board["workers"].find { |row| row["employee_id"] == ben.id }["flexible_hours"]).to be(true)

      # Ana works her Monday shift, so it can never be cleared.
      at(7, 8, 58) do
        clock_in(ana_user, ana_link, "p208-board-in")
        expect(response).to have_http_status(:created), response.body
      end
      ana_monday = TenantScope.with_company(demo_company.id) { TimekeepingScheduledShift.where(company_id: demo_company.id).find_by!(employee_id: ana.id, work_date: Date.new(2026, 12, 7)) }

      json_post("/api/v1/admin/timekeeping_schedule_board/shifts/#{ana_monday.id}/clear", { reason: "Mistake" }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("scheduled_shift_has_work")

      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      clearable_ids = response.parsed_body.dig("summary", "clearable_shift_ids")
      expect(clearable_ids.length).to eq(7)
      expect(clearable_ids).not_to include(ana_monday.id)

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "Test week", expected_count: 8, expected_clearable_shift_ids: (clearable_ids + [ ana_monday.id ]).sort }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clear_week_changed", "clearable_count" => 7, "clearable_shift_ids" => clearable_ids, "kept_worked_count" => 1)
      expect(TenantScope.with_company(demo_company.id) { TimekeepingScheduledShift.where(company_id: demo_company.id).scheduled.count }).to eq(8)

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-07", reason: "Test week", expected_count: 7, expected_clearable_shift_ids: clearable_ids }, staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_week_start")

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "", expected_count: 7, expected_clearable_shift_ids: clearable_ids }, staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "Test week", expected_count: 7, expected_clearable_shift_ids: clearable_ids }, staff_headers(org_admin))
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("cleared_count" => 7, "kept_worked_count" => 1)
      expect(response.parsed_body["kept_worked_shifts"].map { |row| row["id"] }).to eq([ ana_monday.id ])

      TenantScope.with_company(demo_company.id) do
        expect(ana_monday.reload).to be_scheduled
        expect(TimekeepingScheduledShift.where(company_id: demo_company.id).where(status: "cleared").count).to eq(7)
        expect(TimekeepingScheduledShift.where(company_id: demo_company.id).where(status: "cleared").pluck(:cleared_by_user_id).uniq).to eq([ org_admin.id ])
        clear_audit = AuditLog.where(company_id: demo_company.id).where(action: "timekeeping_scheduled_shift#clear_week").last
        expect(clear_audit.metadata).to include("reason" => "Test week", "kept_worked_scheduled_shift_ids" => [ ana_monday.id ])
        expect(clear_audit.metadata["cleared_scheduled_shift_ids"].length).to eq(7)
        # The worked shift's attendance evidence is untouched.
        expect(TimekeepingShiftAttendance.where(company_id: demo_company.id).where(scheduled_shift_id: ana_monday.id).count).to eq(1)

        # The database refuses to clear a worked shift even outside the service.
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ana_monday.update!(status: "cleared", cleared_at: Time.current, cleared_by_user: org_admin, clear_reason: "Bypass")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /recorded work cannot be cleared/)
      end

      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: staff_headers(org_admin)
      expect(response.parsed_body["summary"]).to include("scheduled_count" => 1, "worked_count" => 1)

      json_post("/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}/archive", {}, staff_headers(org_admin))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("preset", "status")).to eq("archived")
      bulk_schedule!(preset_id, [ ben ], %w[2026-12-10])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("preset_archived")
    end

    it "limits the board to client administrators, blocks View As writes, and stays off for real clients" do
      get "/api/v1/admin/timekeeping_schedule_board", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      json_post("/api/v1/admin/timekeeping_schedule_board/presets", { name: "Night", start_time_minutes: 1320, end_time_minutes: 360, crosses_midnight: true }, staff_headers(accountant))
      expect(response).to have_http_status(:forbidden)
      expect(TenantScope.with_company(demo_company.id) { TimekeepingSchedulePreset.where(company_id: demo_company.id).count }).to eq(0)

      json_post("/api/v1/admin/timekeeping_schedule_board/presets",
        { name: "Night", start_time_minutes: 1320, end_time_minutes: 360, crosses_midnight: true },
        staff_headers(org_admin).merge(ViewAsGrant::HEADER => "not-a-real-grant"))
      expect(response).to have_http_status(:forbidden)
      expect(TenantScope.with_company(demo_company.id) { TimekeepingSchedulePreset.where(company_id: demo_company.id).count }).to eq(0)

      super_admin = create(:user, role: :super_admin, organization: organization, company: real_company, clerk_id: "user_p208_super")
      get "/api/v1/admin/timekeeping_schedule_board", headers: staff_headers(super_admin, real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      expect(CompanyModuleSwitch.unscoped.where(company_id: real_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)).to be_empty
    end
  end

  describe "My Schedule and My Upcoming Shifts" do
    it "shows a worker only their own week and upcoming shifts with private, no-store caching" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      ben_user, ben_link = make_worker(ben, "user_p208_ben")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana ], %w[2026-12-07 2026-12-08 2026-12-14])
      bulk_schedule!(preset_id, [ ben ], %w[2026-12-09])

      get "/api/v1/employee/schedule", headers: worker_headers(ana_user, ana_link)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      body = response.parsed_body
      week = body.fetch("my_schedule")
      expect(week).to include("week_start" => "2026-12-06", "week_end" => "2026-12-12", "next_week_start" => "2026-12-13")
      expect(week["days"].flat_map { |day| day["shifts"].map { |row| row["work_date"] } }).to eq(%w[2026-12-07 2026-12-08])
      expect(body["upcoming_shifts"].map { |row| row["work_date"] }).to eq(%w[2026-12-07 2026-12-08 2026-12-14])
      expect(body["upcoming_shifts"].first).to include("starts_at" => "2026-12-07T09:00:00+10:00", "earliest_clock_in_at" => "2026-12-07T08:55:00+10:00",
        "state" => "upcoming")
      expect(response.body).not_to include(ben.full_name)

      get "/api/v1/employee/schedule", params: { week_start: "2026-12-13" }, headers: worker_headers(ana_user, ana_link)
      expect(response.parsed_body.dig("my_schedule", "days").flat_map { |day| day["shifts"] }.map { |row| row["work_date"] }).to eq(%w[2026-12-14])

      get "/api/v1/employee/schedule", params: { week_start: "next week" }, headers: worker_headers(ana_user, ana_link)
      expect(response).to have_http_status(:unprocessable_entity)

      get "/api/v1/employee/schedule", headers: worker_headers(ben_user, ben_link)
      expect(response.parsed_body["upcoming_shifts"].map { |row| row["work_date"] }).to eq(%w[2026-12-09])
      expect(response.body).not_to include("2026-12-07T09:00")

      # A worker cannot read through another worker's link.
      get "/api/v1/employee/schedule", headers: worker_headers(ben_user, ana_link)
      expect(response).not_to have_http_status(:ok)
    end
  end

  describe "clock-in window, attendance and Flexible hours" do
    it "refuses early and after-shift clock-ins, classifies early, on-time and late, and flags unscheduled work unless Flexible hours applies" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      ben_user, ben_link = make_worker(ben, "user_p208_ben")
      cora_user, cora_link = make_worker(cora, "user_p208_cora")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana, ben, cora ], %w[2026-12-07])

      at(7, 8, 50) do
        get "/api/v1/employee/clock", headers: worker_headers(ana_user, ana_link)
        expect(response.parsed_body["schedule_window"]).to include("state" => "too_early", "flexible_hours" => false)
        expect(response.parsed_body.dig("schedule_window", "next_shift", "starts_at")).to eq("2026-12-07T09:00:00+10:00")

        clock_in(ana_user, ana_link, "p208-early-refused")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include(
          "code" => "clock_in_too_early",
          "error" => "Your shift starts at 9:00 AM. You can clock in from 8:55 AM.",
          "minutes_until_clock_in" => 5
        )
        expect(TenantScope.with_company(demo_company.id) { TimekeepingShift.where(company_id: demo_company.id).count }).to eq(0)

        # The refusal is replay-safe.
        clock_in(ana_user, ana_link, "p208-early-refused")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_in_too_early")
      end

      at(7, 8, 56) do
        clock_in(ana_user, ana_link, "p208-ana-in")
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "attendance")).to include(
          "status" => "early", "capture_channel" => "phone", "minutes_from_scheduled_start" => -4,
          "scheduled_starts_at" => "2026-12-07T09:00:00+10:00", "unscheduled_review_required" => false
        )
      end

      at(7, 9, 5) do
        clock_in(ben_user, ben_link, "p208-ben-in")
        expect(response.parsed_body.dig("shift", "attendance")).to include("status" => "on_time", "minutes_from_scheduled_start" => 5)
      end

      at(7, 9, 20) do
        clock_in(cora_user, cora_link, "p208-cora-in")
        expect(response.parsed_body.dig("shift", "attendance")).to include("status" => "late", "minutes_from_scheduled_start" => 20)
      end

      at(7, 12, 0) { clock_out(cora_user, cora_link, "p208-cora-out") }
      at(7, 17, 0) do
        clock_out(ana_user, ana_link, "p208-ana-out")
        clock_out(ben_user, ben_link, "p208-ben-out")
      end

      at(7, 17, 30) do
        get "/api/v1/employee/clock", headers: worker_headers(cora_user, cora_link)
        expect(response.parsed_body.dig("schedule_window", "state")).to eq("shift_ended")

        clock_in(cora_user, cora_link, "p208-cora-after")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include(
          "code" => "scheduled_shift_ended",
          "error" => "Your shift ended at 5:00 PM. Ask your manager to record any time you worked after it."
        )
      end

      # Wednesday has no schedule: Ana's unscheduled work needs review, Ben's
      # Flexible hours exempts his. Both shifts are recorded.
      at(9, 10, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(ana_user, ana_link)
        expect(response.parsed_body.dig("schedule_window", "state")).to eq("unscheduled")

        clock_in(ana_user, ana_link, "p208-ana-unscheduled")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "attendance")).to include(
          "status" => "unscheduled", "flexible_hours" => false, "unscheduled_review_required" => true, "scheduled_shift_id" => nil
        )

        clock_in(ben_user, ben_link, "p208-ben-unscheduled")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "attendance")).to include(
          "status" => "unscheduled", "flexible_hours" => true, "unscheduled_review_required" => false
        )
      end

      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingShiftAttendance.where(company_id: demo_company.id).pluck(:attendance_status)).to contain_exactly("early", "on_time", "late", "unscheduled", "unscheduled")
        refusals = TimekeepingClockAction.where(company_id: demo_company.id).where(outcome_kind: "rejected").pluck(Arel.sql("outcome_payload ->> 'code'"))
        expect(refusals).to contain_exactly("clock_in_too_early", "scheduled_shift_ended")
        expect(TimekeepingShiftAttendance.where(company_id: demo_company.id).where(unscheduled_review_required: true).count).to eq(1)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            TimekeepingShiftAttendance.where(company_id: demo_company.id).connection.execute("UPDATE timekeeping_shift_attendances SET unscheduled_review_required = false")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        assignment = TimekeepingWorkerAssignment.where(company_id: demo_company.id).active.find_by!(employee_id: ben.id)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { assignment.update_columns(flexible_hours: false) }
        end.to raise_error(ActiveRecord::StatementInvalid, /create a new revision/)
      end
    end

    it "honors a preset's custom early window and keeps Flexible hours when an assignment update omits it" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      groups = set_up_groups!

      put "/api/v1/admin/timekeeping_assignments/workers/#{ana.id}",
        params: { review_group_id: groups[:front], flexible_hours: true }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      put "/api/v1/admin/timekeeping_assignments/workers/#{ana.id}",
        params: { review_group_id: groups[:front] }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response.parsed_body.dig("assignment", "flexible_hours")).to be(true)
      put "/api/v1/admin/timekeeping_assignments/workers/#{ana.id}",
        params: { review_group_id: groups[:front], flexible_hours: "maybe" }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_flexible_hours")

      json_post("/api/v1/admin/timekeeping_schedule_board/presets",
        { name: "Opening", start_time_minutes: 420, end_time_minutes: 900, early_clock_in_minutes: 15 }, staff_headers(org_admin))
      bulk_schedule!(response.parsed_body.dig("preset", "id"), [ ana ], %w[2026-12-08])

      at(8, 6, 40) do
        clock_in(ana_user, ana_link, "p208-opening-too-early")
        expect(response.parsed_body["error"]).to eq("Your shift starts at 7:00 AM. You can clock in from 6:45 AM.")
      end
      at(8, 6, 45) do
        clock_in(ana_user, ana_link, "p208-opening-in")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "attendance")).to include("status" => "early", "early_clock_in_minutes" => 15, "flexible_hours" => true)
      end
    end
  end

  describe "audited staff-assisted recovery" do
    it "lets a group reviewer record refused work with a reason, replays safely, and refuses self, other groups, overlaps and future time" do
      cora_user, cora_link = make_worker(cora, "user_p208_cora")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ cora ], %w[2026-12-07])

      at(7, 17, 30) { clock_in(cora_user, cora_link, "p208-cora-after") }
      refused_id = TenantScope.with_company(demo_company.id) { TimekeepingClockAction.where(company_id: demo_company.id).where(outcome_kind: "rejected").last.id }

      entry = {
        employee_id: cora.id,
        action_key: "staff-entry-1",
        clocked_in_at: "2026-12-07T17:30:00+10:00",
        clocked_out_at: "2026-12-07T19:00:00+10:00",
        reason: "Closed the register after her shift; clock refused",
        recovery_source: "missed_punch",
        refused_clock_action_id: refused_id
      }

      at(7, 19, 30) do
        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry, staff_headers(reviewer))
        expect(response).to have_http_status(:created), response.body
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
        body = response.parsed_body
        expect(body.dig("shift", "worked_seconds")).to eq(5400)
        expect(body.dig("shift", "entry_source")).to eq("manual_recovery")
        expect(body["recovery"]).to include("recovery_source" => "missed_punch", "refused_clock_action_id" => refused_id.to_s)
        expect(body["attendance"]).to include("status" => "unscheduled", "capture_channel" => "staff_assisted", "unscheduled_review_required" => true)

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry, staff_headers(reviewer))
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry.merge(reason: "Different"), staff_headers(reviewer))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("action_key_conflict")

        # The same refusal cannot be recorded twice, even at another time.
        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          entry.merge(action_key: "staff-entry-2a", clocked_in_at: "2026-12-07T17:05:00+10:00", clocked_out_at: "2026-12-07T17:20:00+10:00"),
          staff_headers(reviewer))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("refused_clock_action_already_recorded")

        # An overlap the reviewer can see names the conflicting shift.
        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          entry.merge(action_key: "staff-entry-2", clocked_in_at: "2026-12-07T18:00:00+10:00", refused_clock_action_id: nil), staff_headers(reviewer))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
        expect(response.parsed_body["conflicting_shift_id"]).to be_present

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          entry.merge(action_key: "staff-entry-3", clocked_in_at: "2026-12-07T19:20:00+10:00", clocked_out_at: "2026-12-07T20:00:00+10:00"),
          staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("future_recovery_time")

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry.merge(action_key: "staff-entry-4", reason: " "), staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_reason")

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          entry.merge(action_key: "staff-entry-5", employee_id: ben.id, refused_clock_action_id: nil), staff_headers(reviewer))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry.merge(action_key: "staff-entry-6"), staff_headers(ungrouped_manager))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry.merge(action_key: "staff-entry-7"),
          staff_headers(reviewer).merge(ViewAsGrant::HEADER => "not-a-real-grant"))
        expect(response).to have_http_status(:forbidden)

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries", entry.merge(action_key: "staff-entry-8"), staff_headers(reviewer, other_demo_company))
        expect(response).to have_http_status(:forbidden)
      end

      TenantScope.with_company(demo_company.id) do
        shift = TimekeepingShift.where(company_id: demo_company.id).find_by!(entry_source: "manual_recovery")
        expect(shift.punches.pluck(:capture_channel, :actor_user_id, :employee_account_link_id).uniq).to eq([ [ "manual_recovery", reviewer.id, nil ] ])
        expect(shift.punches.pluck(:client_action_key)).to all(start_with("staff-assisted/"))
        recovery = shift.recovery_events.sole
        expect(recovery).to have_attributes(actor_user_id: reviewer.id, recovery_kind: "outage_shift", reason: entry[:reason])
        expect(recovery.changes_summary).to include("staff_assisted" => true, "refused_clock_action_id" => refused_id.to_s)
        audit = AuditLog.where(company_id: demo_company.id).find_by!(action: "timekeeping_shift#staff_assisted_entry", record_id: shift.id)
        expect(audit.metadata).to include("reason" => entry[:reason], "refused_clock_action_id" => refused_id)
        expect(audit.user_id).to eq(reviewer.id)
        expect(TimekeepingShift.where(company_id: demo_company.id).count).to eq(1)
      end

      # The review queue carries the unscheduled-work flag for the reviewer.
      at(7, 19, 40) do
        get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        row = response.parsed_body["shifts"].find { |item| item["entry_source"] == "manual_recovery" }
        expect(row["attendance"]).to include("status" => "unscheduled", "capture_channel" => "staff_assisted", "unscheduled_review_required" => true)
        expect(row["current_review_status"]).to eq("pending")
      end

      # The worker sees the recorded shift, authored by the reviewer.
      at(7, 19, 45) do
        get "/api/v1/employee/clock", headers: worker_headers(cora_user, cora_link)
        recovered = response.parsed_body["recent_shifts"].find { |row| row["entry_source"] == "manual_recovery" }
        expect(recovered.dig("recoveries", 0, "actor_name")).to eq(reviewer.name)
        expect(recovered.dig("attendance", "capture_channel")).to eq("staff_assisted")
      end
    end

    it "refuses a reviewer recording their own time" do
      set_up_groups!
      TenantScope.with_company(demo_company.id) do
        EmployeeAccountLink.create!(company: demo_company, employee: dev, user: reviewer, status: "active", activated_at: 2.days.ago)
      end

      at(7, 12, 0) do
        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          { employee_id: dev.id, action_key: "self-entry", clocked_in_at: "2026-12-07T08:00:00+10:00",
            clocked_out_at: "2026-12-07T10:00:00+10:00", reason: "Own time", recovery_source: "outage" },
          staff_headers(reviewer))
      end
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("self_review_forbidden")
      expect(TenantScope.with_company(demo_company.id) { TimekeepingShift.where(company_id: demo_company.id).count }).to eq(0)
    end
  end

  describe "Who's Working and Team Activity" do
    it "shows a reviewer only their groups' live shifts, breaks and scheduled attendance, and refuses everyone else" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      ben_user, ben_link = make_worker(ben, "user_p208_ben")
      cora_user, cora_link = make_worker(cora, "user_p208_cora")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana, ben, cora, dev ], %w[2026-12-07])

      at(7, 8, 50) { clock_in(ana_user, ana_link, "p208-ww-refused") }
      at(7, 8, 56) { clock_in(ana_user, ana_link, "p208-ww-ana") }
      at(7, 9, 2) { clock_in(ben_user, ben_link, "p208-ww-ben") }
      at(7, 9, 30) { clock_in(cora_user, cora_link, "p208-ww-cora") }
      at(7, 10, 0) do
        json_post("/api/v1/employee/clock/breaks/start", { action_key: "p208-ww-break", break_type: "paid_rest" }, worker_headers(cora_user, cora_link))
        expect(response).to have_http_status(:created), response.body
      end

      at(7, 10, 5) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
        body = response.parsed_body
        expect(body["working"].map { |row| [ row["full_name"], row["status"] ] })
          .to contain_exactly([ ana.full_name, "working" ], [ cora.full_name, "on_break" ])
        cora_row = body["working"].find { |row| row["employee_id"] == cora.id }
        expect(cora_row).to include("break_type" => "paid_rest", "on_break_since" => "2026-12-07T10:00:00+10:00")
        expect(cora_row.dig("attendance", "status")).to eq("late")
        expect(body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"] ] }).to eq([ [ dev.id, "late" ] ])
        expect(body["summary"]).to include("working_count" => 1, "on_break_count" => 1, "late_count" => 1)
        expect(response.body).not_to include(ben.full_name)

        get "/api/v1/admin/timekeeping_team/activity", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok)
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
        activity = response.parsed_body
        expect(activity["week_start"]).to eq("2026-12-06")
        rows = activity["workers"].index_by { |row| row["employee_id"] }
        expect(rows.keys).to contain_exactly(ana.id, cora.id, dev.id)
        expect(rows[ana.id]).to include("early_count" => 1, "scheduled_seconds" => 8 * 3600, "currently" => "working", "worked_seconds" => 69 * 60)
        expect(rows[cora.id]).to include("late_count" => 1, "currently" => "on_break")
        expect(rows[dev.id]).to include("shift_count" => 0, "scheduled_count" => 1)
        expect(activity["refused_clock_ins"].map { |row| [ row["employee_id"], row["code"], row["work_recorded"] ] })
          .to eq([ [ ana.id, "clock_in_too_early", false ] ])
        expect(response.body).not_to include(ben.full_name)

        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(ungrouped_manager)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

        get "/api/v1/admin/timekeeping_team/activity", headers: staff_headers(accountant)
        expect(response).to have_http_status(:forbidden)

        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer, other_demo_company)
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include(ana.full_name)

        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer).merge(ViewAsGrant::HEADER => "not-a-real-grant")
        expect(response).not_to have_http_status(:ok)
        expect(response.body).not_to include(ana.full_name)

        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "soon" }, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end
  end
  describe "Who's Working worked time during a break" do
    it "holds worked time at the start of an open unpaid lunch, and keeps counting through a paid break or no break" do
      ana_user, ana_link = make_worker(ana, "user_live_ana")
      cora_user, cora_link = make_worker(cora, "user_live_cora")
      dev_user, dev_link = make_worker(dev, "user_live_dev")
      set_up_groups!

      at(7, 8, 56) { clock_in(ana_user, ana_link, "live-ana") }
      at(7, 9, 0) { clock_in(dev_user, dev_link, "live-dev") }
      at(7, 9, 30) { clock_in(cora_user, cora_link, "live-cora") }
      # Cora: a finished paid rest (still worked time), then an open unpaid lunch.
      at(7, 9, 40) do
        json_post("/api/v1/employee/clock/breaks/start", { action_key: "live-cora-rest", break_type: "paid_rest" }, worker_headers(cora_user, cora_link))
        expect(response).to have_http_status(:created), response.body
      end
      at(7, 9, 50) do
        json_post("/api/v1/employee/clock/breaks/end", { action_key: "live-cora-rest-end" }, worker_headers(cora_user, cora_link))
        expect(response).to have_http_status(:ok).or have_http_status(:created)
      end
      at(7, 10, 0) do
        json_post("/api/v1/employee/clock/breaks/start", { action_key: "live-cora-lunch", break_type: "unpaid_meal" }, worker_headers(cora_user, cora_link))
        expect(response).to have_http_status(:created), response.body
        json_post("/api/v1/employee/clock/breaks/start", { action_key: "live-dev-rest", break_type: "paid_rest" }, worker_headers(dev_user, dev_link))
        expect(response).to have_http_status(:created), response.body
      end

      rows_at = lambda do |minute|
        at(7, 10, minute) do
          get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
          expect(response).to have_http_status(:ok), response.body
          return_rows = response.parsed_body["working"].index_by { |row| row["employee_id"] }
          next return_rows
        end
      end

      first = rows_at.call(5)
      later = rows_at.call(20)

      # No break: worked time runs, and there is no held value.
      expect(first[ana.id]).to include("worked_seconds_so_far" => 69 * 60, "worked_seconds_before_break" => nil)
      expect(later[ana.id]).to include("worked_seconds_so_far" => 84 * 60, "worked_seconds_before_break" => nil)
      # Open paid rest: worked time keeps counting, as pay counts it.
      expect(first[dev.id]).to include("break_type" => "paid_rest", "worked_seconds_so_far" => 65 * 60, "worked_seconds_before_break" => nil)
      expect(later[dev.id]).to include("worked_seconds_so_far" => 80 * 60, "worked_seconds_before_break" => nil)
      # Open unpaid lunch: 30 minutes worked before it (the paid rest included), and it stays 30
      # however long the lunch runs. worked_seconds_so_far keeps its existing meaning.
      expect(first[cora.id]).to include("break_type" => "unpaid_meal", "worked_seconds_before_break" => 30 * 60, "break_elapsed_seconds" => 5 * 60)
      expect(later[cora.id]).to include("worked_seconds_before_break" => 30 * 60, "break_elapsed_seconds" => 20 * 60)
      expect(later[cora.id]["worked_seconds_so_far"]).to eq(first[cora.id]["worked_seconds_so_far"] + 15 * 60)
    end
  end

  describe "p2.08 review rework" do
    let!(:back_reviewer) do
      create(:user, role: :manager, organization: organization, company: demo_company, clerk_id: "user_p208_back_reviewer", email: "back@p208-demo.example")
    end

    def assign_back_reviewer!(groups)
      CompanyAssignment.create!(user: back_reviewer, company: demo_company)
      json_post("/api/v1/admin/timekeeping_assignments/review_groups/#{groups[:back]}/reviewers", { user_id: back_reviewer.id }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
    end

    def move_worker!(employee, group, flexible: false)
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: group, flexible_hours: flexible }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:ok), response.body
    end

    def staff_entry(employee, key, from, to, refused_id: nil, headers:)
      json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
        { employee_id: employee.id, action_key: key, clocked_in_at: from, clocked_out_at: to, reason: "Recorded by reviewer",
          recovery_source: "missed_punch", refused_clock_action_id: refused_id }.compact,
        headers)
    end

    it "keeps a transferred worker's earlier refusals, schedule and shifts with the old review group, which can still record the work" do
      cora_user, cora_link = make_worker(cora, "user_p208_cora")
      groups = set_up_groups!
      assign_back_reviewer!(groups)
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ cora ], %w[2026-12-07 2026-12-09])

      at(7, 6, 30) { move_worker!(cora, groups[:back]) }
      at(7, 17, 30) { clock_in(cora_user, cora_link, "p208-transfer-refused") }
      refused_id = TenantScope.with_company(demo_company.id) do
        TimekeepingClockAction.where(company_id: demo_company.id, outcome_kind: "rejected").sole.id
      end
      # Tuesday morning she works an unscheduled shift that spans her transfer to Front.
      at(8, 7, 0) { clock_in(cora_user, cora_link, "p208-transfer-tue-in") }
      at(8, 8, 0) { move_worker!(cora, groups[:front]) }
      at(8, 9, 0) { clock_out(cora_user, cora_link, "p208-transfer-tue-out") }

      at(8, 10, 0) do
        get "/api/v1/admin/timekeeping_team/activity", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        front = response.parsed_body
        expect(front["refused_clock_ins"]).to be_empty
        front_cora = front["workers"].find { |row| row["employee_id"] == cora.id }
        # Only Wednesday's shift, scheduled after the transfer, belongs to Front.
        expect(front_cora).to include("scheduled_count" => 1, "shift_count" => 0)

        get "/api/v1/admin/timekeeping_team/activity", headers: staff_headers(back_reviewer)
        back = response.parsed_body
        expect(back["refused_clock_ins"].map { |row| row["clock_action_id"] }).to eq([ refused_id.to_s ])
        expect(back["workers"].find { |row| row["employee_id"] == cora.id }).to include("scheduled_count" => 1, "shift_count" => 1)

        # Front cannot record against Back's refusal (neither at Back's time nor
        # by pairing Back's refusal ID with a time inside Front's own period).
        staff_entry(cora, "front-try", "2026-12-07T17:30:00+10:00", "2026-12-07T19:00:00+10:00", refused_id: refused_id, headers: staff_headers(reviewer))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

        staff_entry(cora, "front-cross-refusal", "2026-12-08T09:30:00+10:00", "2026-12-08T10:00:00+10:00", refused_id: refused_id, headers: staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_refused_clock_action")

        staff_entry(cora, "back-record", "2026-12-07T17:30:00+10:00", "2026-12-07T19:00:00+10:00", refused_id: refused_id, headers: staff_headers(back_reviewer))
        expect(response).to have_http_status(:created), response.body

        get "/api/v1/admin/timekeeping_team/activity", headers: staff_headers(back_reviewer)
        expect(response.parsed_body["refused_clock_ins"].sole["work_recorded"]).to be(true)

        # Front's entry inside its own period overlaps Back's shift: refused
        # without naming a shift Front cannot open.
        staff_entry(cora, "front-overlap", "2026-12-08T08:30:00+10:00", "2026-12-08T08:45:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
        expect(response.parsed_body).not_to have_key("conflicting_shift_id")
      end
    end

    it "refuses Clerk Sign in as sessions on every schedule board write and staff-assisted entry, with private, no-store responses" do
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana ], %w[2026-12-08])
      shift_id = response.parsed_body.dig("scheduled_shifts", 0, "id")
      impersonated = ->(user) { bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" }).merge("X-Company-Id" => demo_company.id.to_s) }

      writes = [
        [ :post, "/api/v1/admin/timekeeping_schedule_board/presets", { name: "Night", start_time_minutes: 1320, end_time_minutes: 360, crosses_midnight: true } ],
        [ :patch, "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}", { name: "Renamed" } ],
        [ :post, "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}/archive", {} ],
        [ :post, "/api/v1/admin/timekeeping_schedule_board/shifts", { preset_id: preset_id, employee_ids: [ ben.id ], work_dates: %w[2026-12-09] } ],
        [ :post, "/api/v1/admin/timekeeping_schedule_board/shifts/#{shift_id}/clear", { reason: "Impersonated" } ],
        [ :post, "/api/v1/admin/timekeeping_schedule_board/clear_week", { week_start: "2026-12-06", reason: "Impersonated", expected_count: 1, expected_clearable_shift_ids: [ shift_id ] } ]
      ]
      writes.each do |verb, path, body|
        send(verb, path, params: body.to_json, headers: impersonated.call(org_admin).merge("CONTENT_TYPE" => "application/json"))
        expect(response).to have_http_status(:forbidden), "#{verb} #{path}: #{response.status} #{response.body}"
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
      end

      at(8, 12, 0) do
        staff_entry(cora, "act-entry", "2026-12-08T08:00:00+10:00", "2026-12-08T10:00:00+10:00", headers: impersonated.call(reviewer))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
      end

      expect do
        Timekeeping::StaffAssistedEntry.new.record!(
          company: demo_company, actor: reviewer, employee_id: cora.id, action_key: "svc-act", clocked_in_at: "2026-12-07T08:00:00+10:00",
          clocked_out_at: "2026-12-07T09:00:00+10:00", reason: "x", recovery_source: "outage", impersonated: true
        )
      end.to raise_error(Timekeeping::ShiftReview::ForbiddenError)

      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingSchedulePreset.where(company_id: demo_company.id).pluck(:name, :status)).to eq([ [ "Day shift", "active" ] ])
        expect(TimekeepingScheduledShift.where(company_id: demo_company.id).pluck(:status)).to eq([ "scheduled" ])
        expect(TimekeepingShift.where(company_id: demo_company.id).count).to eq(0)
      end

      # Error responses from the team views are private too.
      get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
    end

    it "accepts an early clock-in late tonight for a shift starting at midnight, with or without an earlier shift today" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      cora_user, cora_link = make_worker(cora, "user_p208_cora")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ cora ], %w[2026-12-07])
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id, cora.id ], work_dates: %w[2026-12-08], start_time_minutes: 0, end_time_minutes: 480, early_clock_in_minutes: 5 },
        staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body

      at(7, 23, 50) do
        clock_in(cora_user, cora_link, "p208-midnight-cora-early")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("scheduled_shift_ended")
      end

      at(7, 23, 57) do
        get "/api/v1/employee/clock", headers: worker_headers(ana_user, ana_link)
        expect(response.parsed_body.dig("schedule_window", "state")).to eq("open")
        expect(response.parsed_body.dig("schedule_window", "matched_shift", "starts_at")).to eq("2026-12-08T00:00:00+10:00")

        clock_in(ana_user, ana_link, "p208-midnight-ana")
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "attendance")).to include(
          "status" => "early", "minutes_from_scheduled_start" => -3, "scheduled_starts_at" => "2026-12-08T00:00:00+10:00"
        )

        clock_in(cora_user, cora_link, "p208-midnight-cora")
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "attendance")).to include("status" => "early", "scheduled_starts_at" => "2026-12-08T00:00:00+10:00")
      end

      # An overnight shift still running shows as today's shift after midnight.
      at(8, 2, 0) do
        get "/api/v1/employee/clock", headers: worker_headers(ana_user, ana_link)
        expect(response.parsed_body.dig("schedule_window", "today_shifts").map { |row| row["starts_at"] }).to eq([ "2026-12-08T00:00:00+10:00" ])
      end
    end

    it "rejects overnight times that end after they start with 422 on presets, preset edits and custom shifts" do
      set_up_groups!
      json_post("/api/v1/admin/timekeeping_schedule_board/presets",
        { name: "Broken", start_time_minutes: 540, end_time_minutes: 600, crosses_midnight: true }, staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_preset")

      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-08], start_time_minutes: 540, end_time_minutes: 600, crosses_midnight: true },
        staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_shift_times")

      preset_id = create_day_preset!
      patch "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}",
        params: { crosses_midnight: true }.to_json, headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_preset")

      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingScheduledShift.where(company_id: demo_company.id).count).to eq(0)
        # The database refuses the same window outside the service.
        preset = TimekeepingSchedulePreset.find(preset_id)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { preset.update_columns(crosses_midnight: true) }
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_schedule_presets_window_check/)
      end

      # A real overnight preset still works.
      json_post("/api/v1/admin/timekeeping_schedule_board/presets",
        { name: "Night", start_time_minutes: 1320, end_time_minutes: 360, crosses_midnight: true }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
    end

    it "edits an active preset with an audit row and refuses edits to archived presets" do
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana ], %w[2026-12-08])

      patch "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}",
        params: { name: "Early day", start_time_minutes: 480, end_time_minutes: 960, early_clock_in_minutes: 10 }.to_json,
        headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body["preset"]).to include("name" => "Early day", "start_time_minutes" => 480, "end_time_minutes" => 960, "early_clock_in_minutes" => 10)

      TenantScope.with_company(demo_company.id) do
        audit = AuditLog.where(company_id: demo_company.id).find_by!(action: "timekeeping_schedule_preset#update")
        expect(audit).to have_attributes(user_id: org_admin.id, organization_id: organization.id, record_id: preset_id)
        expect(audit.metadata.dig("before", "name")).to eq("Day shift")
        expect(audit.metadata.dig("after", "start_time_minutes")).to eq(480)
        # Shifts already scheduled keep their own times.
        expect(TimekeepingScheduledShift.where(company_id: demo_company.id).sole.starts_at).to eq(guam.local(2026, 12, 8, 9, 0))
        # Board writes audit through AuditLog.record!, with the organization filled in.
        expect(AuditLog.where(company_id: demo_company.id, action: "timekeeping_scheduled_shift#bulk_create").sole.organization_id).to eq(organization.id)
      end

      patch "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}",
        params: { name: "Bad", early_clock_in_minutes: 500 }.to_json, headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:unprocessable_entity)

      patch "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}",
        params: { name: "Renamed" }.to_json, headers: staff_headers(accountant).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:forbidden)

      json_post("/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}/archive", {}, staff_headers(org_admin))
      patch "/api/v1/admin/timekeeping_schedule_board/presets/#{preset_id}",
        params: { name: "Renamed" }.to_json, headers: staff_headers(org_admin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("preset_archived")
    end

    it "classifies a staff-assisted entry with the Flexible hours setting in effect at the time worked" do
      groups = set_up_groups!
      at(8, 9, 0) { move_worker!(ana, groups[:front], flexible: true) }

      at(8, 12, 0) do
        staff_entry(ana, "flex-history", "2026-12-07T10:00:00+10:00", "2026-12-07T12:00:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["attendance"]).to include("status" => "unscheduled", "flexible_hours" => false, "unscheduled_review_required" => true)

        staff_entry(ana, "flex-today", "2026-12-08T09:30:00+10:00", "2026-12-08T11:00:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["attendance"]).to include("flexible_hours" => true, "unscheduled_review_required" => false)
      end
    end

    it "never clears a scheduled shift worked through worker recovery or a clock shift without attendance" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana, ben ], %w[2026-12-07])

      at(7, 18, 0) do
        post "/api/v1/employee/clock/recoveries",
          params: { action_key: "p208-worker-recovery", recovery_kind: "outage_shift", recovery_source: "outage", reason: "Phone died",
                    clocked_in_at: "2026-12-07T09:00:00+10:00", clocked_out_at: "2026-12-07T17:00:00+10:00" }.to_json,
          headers: worker_headers(ana_user, ana_link).merge("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created), response.body
      end

      TenantScope.with_company(demo_company.id) do
        attendance = TimekeepingShiftAttendance.where(company_id: demo_company.id).sole
        expect(attendance).to have_attributes(capture_channel: "worker_recovery", attendance_status: "on_time")

        # A clock shift with no attendance row (as a kiosk shift has) also protects Ben's scheduled shift.
        subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: ben.id)
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last
        TimekeepingShift.create!(
          company: demo_company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 7, 12, 0), clocked_out_at: guam.local(2026, 12, 7, 13, 0),
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 3600, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
      end

      at(7, 18, 30) do
        get "/api/v1/admin/timekeeping_schedule_board", headers: staff_headers(org_admin)
        expect(response.parsed_body["summary"]).to include("worked_count" => 2)
        ben_shift = response.parsed_body["workers"].find { |row| row["employee_id"] == ben.id }["shifts"].sole
        expect(ben_shift["worked"]).to be(true)

        json_post("/api/v1/admin/timekeeping_schedule_board/shifts/#{ben_shift['id']}/clear", { reason: "Mistake" }, staff_headers(org_admin))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("scheduled_shift_has_work")

        json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
          { week_start: "2026-12-06", reason: "Test week", expected_count: 0, expected_clearable_shift_ids: [] }, staff_headers(org_admin))
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("cleared_count" => 0, "kept_worked_count" => 2)
      end

      TenantScope.with_company(demo_company.id) do
        ben_scheduled = TimekeepingScheduledShift.where(company_id: demo_company.id).find_by!(employee_id: ben.id)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ben_scheduled.update!(status: "cleared", cleared_at: Time.current, cleared_by_user: org_admin, clear_reason: "Bypass")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /recorded work cannot be cleared/)
      end
    end

    it "lists a scheduled-but-missed earlier split shift while the worker is clocked into a later one, and yesterday's running overnight shift" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      set_up_groups!
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 420, end_time_minutes: 600 }, staff_headers(org_admin))
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 780, end_time_minutes: 1020 }, staff_headers(org_admin))
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ cora.id ], work_dates: %w[2026-12-07], start_time_minutes: 1320, end_time_minutes: 360, crosses_midnight: true }, staff_headers(org_admin))
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ dev.id ], work_dates: %w[2026-12-07], start_time_minutes: 780, end_time_minutes: 1020, early_clock_in_minutes: 10 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body

      at(7, 12, 58) { clock_in(ana_user, ana_link, "p208-split-in") }
      at(7, 13, 5) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"], row.dig("scheduled_shift", "starts_at") ] }
        expect(rows).to contain_exactly(
          [ ana.id, "missed", "2026-12-07T07:00:00+10:00" ],
          [ dev.id, "starting", "2026-12-07T13:00:00+10:00" ],
          [ cora.id, "upcoming", "2026-12-07T22:00:00+10:00" ]
        )
        expect(response.parsed_body["summary"]).to include("missed_count" => 1, "starting_count" => 1, "late_count" => 0, "upcoming_count" => 1)
      end

      at(8, 2, 0) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response.parsed_body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"] ] }).to include([ cora.id, "late" ])
      end
    end

    it "rejects clear_week with 409 when shift A is replaced by shift B with the same clearable count" do
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana ], %w[2026-12-07])
      shift_a_id = response.parsed_body.dig("scheduled_shifts", 0, "id")

      # Operator 1 reads the board when only shift A is clearable.
      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: staff_headers(org_admin)
      expect(response.parsed_body.dig("summary", "clearable_shift_ids")).to eq([ shift_a_id ])

      # Operator 2 replaces shift A with shift B (still 1 clearable shift).
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts/#{shift_a_id}/clear", { reason: "Swapped worker" }, staff_headers(org_admin))
      expect(response).to have_http_status(:ok), response.body
      bulk_schedule!(preset_id, [ ben ], %w[2026-12-08])
      shift_b_id = response.parsed_body.dig("scheduled_shifts", 0, "id")

      # Operator 1 confirms clear_week using stale shift A ID: must return 409 and preserve shift B.
      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "Clear stale week", expected_count: 1, expected_clearable_shift_ids: [ shift_a_id ] }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clear_week_changed", "clearable_count" => 1, "clearable_shift_ids" => [ shift_b_id ])
      expect(TenantScope.with_company(demo_company.id) { TimekeepingScheduledShift.find(shift_b_id) }).to be_scheduled
    end

    it "rejects linking a refused clock-in to work on an unrelated date and rejects impossible calendar dates" do
      ana_user, ana_link = make_worker(ana, "user_p208_ana")
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana ], %w[2026-12-07])

      # Monday refused clock-in (too early at 08:30 before 09:00 shift with 5 min early window).
      refusal_id = nil
      at(7, 8, 30) do
        clock_in(ana_user, ana_link, "p208-mon-early")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_in_too_early")
      end
      at(7, 9, 0) do
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
        refusal_id = response.parsed_body.dig("refused_clock_ins", 0, "clock_action_id")
        expect(refusal_id).to be_present
      end

      # Friday work cannot consume Monday's refused clock-in.
      at(11, 18, 0) do
        staff_entry(ana, "p208-fri-wrong-refusal", "2026-12-11T09:00:00+10:00", "2026-12-11T17:00:00+10:00",
          refused_id: refusal_id, headers: staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("refused_clock_action_date_mismatch")

        # Unrelated Friday work still succeeds when recorded without the refusal link.
        staff_entry(ana, "p208-fri-unlinked", "2026-12-11T09:00:00+10:00", "2026-12-11T17:00:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:created), response.body

        # Impossible calendar date (Feb 30) is rejected with 422 instead of rolling to March 2.
        staff_entry(ana, "p208-bad-cal-in", "2026-02-30T09:00:00+10:00", "2026-03-02T17:00:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_in_time")

        staff_entry(ana, "p208-bad-cal-out", "2026-12-10T09:00:00+10:00", "2026-02-30T17:00:00+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

        # Valid timezone offset and fractional seconds succeed.
        staff_entry(ana, "p208-frac-offset", "2026-12-10T08:00:15.125+10:00", "2026-12-10T10:00:15.500+10:00", headers: staff_headers(reviewer))
        expect(response).to have_http_status(:created), response.body
      end

      # Monday's refusal remains unrecorded.
      at(11, 18, 5) do
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
        refusal = response.parsed_body["refused_clock_ins"].find { |row| row["clock_action_id"] == refusal_id }
        expect(refusal["work_recorded"]).to be(false)
      end
    end

    it "counts completed non-undone kiosk shifts as schedule coverage and excludes undone shifts" do
      set_up_groups!
      preset_id = create_day_preset!
      bulk_schedule!(preset_id, [ ana, cora ], %w[2026-12-07])

      # Ana completes a kiosk shift during her scheduled window without an attendance row.
      # Cora has an undone kiosk shift (0 seconds) during her scheduled window.
      TenantScope.with_company(demo_company.id) do
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last!
        ana_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: ana.id)
        cora_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: cora.id)
        TimekeepingShift.create!(
          company: demo_company, clock_subject: ana_subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 7, 9, 0), clocked_out_at: guam.local(2026, 12, 7, 17, 0),
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 28_800, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
        undone_at = guam.local(2026, 12, 7, 9, 5)
        TimekeepingShift.create!(
          company: demo_company, clock_subject: cora_subject, module_switch: activation, status: "undone", entry_source: "phone",
          clocked_in_at: undone_at, clocked_out_at: undone_at,
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 0, paid_break_seconds: 0, unpaid_break_seconds: 0,
          undone_at: undone_at + 10.seconds, undone_action_key: "kiosk-undo-cora"
        )
      end

      at(7, 18, 30) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        not_in = response.parsed_body["scheduled_not_clocked_in"]
        expect(not_in.map { |row| [ row["employee_id"], row["state"] ] }).to eq([ [ cora.id, "missed" ] ])
        expect(response.parsed_body["summary"]).to include("missed_count" => 1)
      end
    end

    it "never lists a worker who already worked and clocked out that day as Starting now, but keeps a split shift's later half" do
      ana_user, ana_link = make_worker(ana, "user_p3sup_ana")
      set_up_groups!
      # Dev and Ana are both scheduled 1:00-5:00 PM. Ana also has a morning shift, 7:00-10:00 AM.
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ dev.id, ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 780, end_time_minutes: 1020 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 420, end_time_minutes: 600 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body

      # Ana works her morning shift through the phone clock, so attendance matches it to the morning slot.
      at(7, 6, 58) { clock_in(ana_user, ana_link, "p3sup-ana-in") }
      expect(response).to have_http_status(:created), response.body
      at(7, 10, 0) { clock_out(ana_user, ana_link, "p3sup-ana-out") }
      expect(response).to have_http_status(:ok), response.body

      # Dev came in early and left before the scheduled start, with no attendance match.
      TenantScope.with_company(demo_company.id) do
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last!
        dev_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: dev.id)
        TimekeepingShift.create!(
          company: demo_company, clock_subject: dev_subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 7, 9, 0), clocked_out_at: guam.local(2026, 12, 7, 12, 0),
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 10_800, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
      end

      at(7, 13, 5) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"], row.dig("scheduled_shift", "starts_at") ] }
        expect(rows).to eq([ [ ana.id, "starting", "2026-12-07T13:00:00+10:00" ] ])
        expect(response.parsed_body["summary"]).to include("starting_count" => 1, "late_count" => 0, "missed_count" => 0)
      end
    end

    it "keeps a split shift's afternoon block when an unmatched morning shift already covered the morning block" do
      set_up_groups!
      # Ana is scheduled 7:00-10:00 AM and 1:00-5:00 PM.
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 420, end_time_minutes: 600 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ ana.id ], work_dates: %w[2026-12-07], start_time_minutes: 780, end_time_minutes: 1020 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body

      # Her morning shift was recorded with no attendance match; it only overlaps the morning block.
      TenantScope.with_company(demo_company.id) do
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last!
        ana_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: ana.id)
        TimekeepingShift.create!(
          company: demo_company, clock_subject: ana_subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 7, 7, 0), clocked_out_at: guam.local(2026, 12, 7, 10, 0),
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 10_800, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
      end

      at(7, 13, 5) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"], row.dig("scheduled_shift", "starts_at") ] }
        expect(rows).to eq([ [ ana.id, "starting", "2026-12-07T13:00:00+10:00" ] ])
      end
    end

    it "still lists today's unworked schedule when the only finished shift was corrected to another work date" do
      groups = set_up_groups!
      json_post("/api/v1/admin/timekeeping_schedule_board/shifts",
        { employee_ids: [ dev.id ], work_dates: %w[2026-12-07], start_time_minutes: 780, end_time_minutes: 1020 }, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body

      # Dev's 9:00-12:00 shift was punched on Dec 7, then corrected to Dec 6, the day it was really worked.
      TenantScope.with_company(demo_company.id) do
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last!
        dev_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: dev.id)
        shift = TimekeepingShift.create!(
          company: demo_company, clock_subject: dev_subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 7, 9, 0), clocked_out_at: guam.local(2026, 12, 7, 12, 0),
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", worked_seconds: 10_800, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
        TimekeepingShiftCorrection.create!(
          company: demo_company, clock_subject: dev_subject, employee: dev, shift: shift, module_switch: activation,
          review_group_id: groups[:front], actor_user: reviewer, revision_number: 1,
          corrected_clocked_in_at: guam.local(2026, 12, 6, 9, 0), corrected_clocked_out_at: guam.local(2026, 12, 6, 12, 0),
          corrected_clock_in_work_date: Date.new(2026, 12, 6), corrected_clock_out_work_date: Date.new(2026, 12, 6),
          corrected_workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 10_800,
          action_key: "p3sup-corr-dev-to-dec6", request_fingerprint: Digest::SHA256.hexdigest("fp-p3sup-dev-dec6"), recorded_at: Time.current,
          reason: "Punch recorded on wrong day"
        )
      end

      at(7, 13, 5) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["scheduled_not_clocked_in"].map { |row| [ row["employee_id"], row["state"], row.dig("scheduled_shift", "starts_at") ] }
        expect(rows).to eq([ [ dev.id, "starting", "2026-12-07T13:00:00+10:00" ] ])
      end
    end

    it "selects weekly team activity by effective corrected date and returns reviewer-scoped recordable_workers" do
      at(4, 12, 0) { set_up_groups! }
      # Create a worker in reviewer's group with zero shifts/schedules/refusals, plus a terminated worker and an out-of-scope worker (ben).
      quiet_worker = create(:employee, company: demo_company, first_name: "Elena", last_name: "Gomez", department: nil)
      terminated_worker = create(:employee, company: demo_company, first_name: "Frank", last_name: "Cruz", status: "terminated", department: nil)
      TenantScope.with_company(demo_company.id) do
        front_group = TimekeepingReviewGroup.find_by!(company_id: demo_company.id, name: "Front")
        board = Timekeeping::ScheduleBoard.new
        auth = ->(_) { org_admin }
        board.assign_worker!(company: demo_company, employee_id: quiet_worker.id, params: { review_group_id: front_group.id }, authorize: auth)
        board.assign_worker!(company: demo_company, employee_id: terminated_worker.id, params: { review_group_id: front_group.id }, authorize: auth)

        # Ana worked Saturday Dec 5 (week of Nov 29), then a reviewer corrected it to Sunday Dec 6 (week of Dec 6).
        activation = CompanyModuleSwitch.where(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).order(:id).last!
        ana_subject = TimekeepingClockSubject.find_by!(company_id: demo_company.id, employee_id: ana.id)
        shift = TimekeepingShift.create!(
          company: demo_company, clock_subject: ana_subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 5, 9, 0), clocked_out_at: guam.local(2026, 12, 5, 13, 0),
          clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5), workweek_started_on: Date.new(2026, 11, 29),
          timezone: "Pacific/Guam", worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
        TimekeepingShiftCorrection.create!(
          company: demo_company, clock_subject: ana_subject, employee: ana, shift: shift, module_switch: activation,
          review_group: front_group, actor_user: reviewer, revision_number: 1,
          corrected_clocked_in_at: guam.local(2026, 12, 6, 9, 0), corrected_clocked_out_at: guam.local(2026, 12, 6, 13, 0),
          corrected_clock_in_work_date: Date.new(2026, 12, 6), corrected_clock_out_work_date: Date.new(2026, 12, 6),
          corrected_workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 14_400,
          action_key: "p208-corr-sat-to-sun", request_fingerprint: Digest::SHA256.hexdigest("fp-sat-to-sun"), recorded_at: Time.current,
          reason: "Punch recorded on wrong day"
        )
      end

      at(7, 12, 0) do
        # Saturday's week (2026-11-29) does NOT include the shift corrected to Sunday.
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-11-29" }, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["workers"]).to eq([])
        expect(response.parsed_body.dig("summary", "worked_seconds")).to eq(0)

        # Sunday's week (2026-12-06) DOES include the corrected shift's 4 hours.
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        ana_row = response.parsed_body["workers"].find { |row| row["employee_id"] == ana.id }
        expect(ana_row).to include("worked_seconds" => 14_400, "shift_count" => 1)

        # recordable_workers includes active in-scope workers (even with no activity yet),
        # and excludes out-of-scope (ben) and terminated workers.
        recordable_ids = response.parsed_body["recordable_workers"].map { |row| row["employee_id"] }
        expect(response.parsed_body["workers"].pluck("employee_id")).not_to include(quiet_worker.id)
        expect(response.parsed_body["recordable_workers"]).to include(
          { "employee_id" => quiet_worker.id, "full_name" => quiet_worker.full_name }
        )
        expect(recordable_ids).to include(ana.id, cora.id, dev.id, quiet_worker.id)
        expect(recordable_ids).not_to include(ben.id, terminated_worker.id)
      end
    end

    it "returns active assigned sites and work categories on recordable_workers without pay rates" do
      at(4, 12, 0) { set_up_groups! }
      hangar = nil
      archived_site = nil
      flight = nil
      archived_cat = nil
      TenantScope.with_company(demo_company.id) do
        hangar = TimekeepingSite.create!(company: demo_company, name: "Main Hangar", timezone: "Pacific/Guam", status: "active", created_by_user: org_admin)
        archived_site = TimekeepingSite.create!(company: demo_company, name: "Old Shed", timezone: "Pacific/Guam", status: "archived", created_by_user: org_admin, archived_at: Time.current, archived_by_user: org_admin)
        flight = TimekeepingWorkCategory.create!(company: demo_company, name: "Flight Hours", status: "active", created_by_user: org_admin)
        archived_cat = TimekeepingWorkCategory.create!(company: demo_company, name: "Old Job", status: "archived", created_by_user: org_admin, archived_at: Time.current, archived_by_user: org_admin)
        assignment = TimekeepingWorkerAssignment.active.find_by!(company_id: demo_company.id, employee_id: ana.id)
        TimekeepingWorkerAssignmentSite.create!(company: demo_company, worker_assignment: assignment, site: hangar, is_primary: true)
        TimekeepingWorkerAssignmentSite.create!(company: demo_company, worker_assignment: assignment, site: archived_site, is_primary: false)
        TimekeepingWorkerAssignmentCategory.create!(company: demo_company, worker_assignment: assignment, work_category: flight)
        TimekeepingWorkerAssignmentCategory.create!(company: demo_company, worker_assignment: assignment, work_category: archived_cat)
      end

      at(7, 12, 0) do
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        expect(body["break_types"]).to be_an(Array)
        expect(body["minimum_unpaid_meal_minutes"]).to be_an(Integer)

        ana_recordable = body["recordable_workers"].find { |row| row["employee_id"] == ana.id }
        expect(ana_recordable["work_choices"]).to include(
          "assignment_version" => 1,
          "allowed_sites" => [ { "id" => hangar.id.to_s, "name" => "Main Hangar", "is_primary" => true } ],
          "allowed_work_categories" => [ { "id" => flight.id.to_s, "name" => "Flight Hours" } ]
        )
        expect(ana_recordable.dig("work_choices", "history")).to match([
          include(
            "assignment_version" => 1,
            "effective_from" => be_a(String),
            "effective_to" => nil,
            "allowed_sites" => [ { "id" => hangar.id.to_s, "name" => "Main Hangar", "is_primary" => true } ],
            "allowed_work_categories" => [ { "id" => flight.id.to_s, "name" => "Flight Hours" } ]
          )
        ])
        expect(ana_recordable.to_json).not_to match(/rate|wage|pay_rate|hourly/i)
      end
    end

    it "scopes bulk active and historical assignment choices strictly to the reviewer's and supervisor's authorized review groups" do
      groups = nil
      hangar = nil
      ramp = nil
      flight = nil
      kitchen = nil
      ENV[DemoOutbound::ENV_KEY] = "#{ENV[DemoOutbound::ENV_KEY]},sup@p208-demo.example"
      supervisor = create(:user, role: :time_supervisor, organization: organization, company: demo_company,
        clerk_id: "user_p320_supervisor", email: "sup@p208-demo.example")
      CompanyAssignment.create!(user: supervisor, company: demo_company)

      at(4, 12, 0) do
        groups = set_up_groups!
        TenantScope.with_company(demo_company.id) do
          TimekeepingReviewGroupReviewer.create!(
            company: demo_company, review_group_id: groups[:front], user: supervisor,
            status: "active", assigned_by_user: org_admin, assigned_at: Time.current
          )
          hangar = TimekeepingSite.create!(company: demo_company, name: "Main Hangar", timezone: "Pacific/Guam", status: "active", created_by_user: org_admin)
          ramp = TimekeepingSite.create!(company: demo_company, name: "North Ramp", timezone: "Pacific/Guam", status: "active", created_by_user: org_admin)
          flight = TimekeepingWorkCategory.create!(company: demo_company, name: "Flight Hours", status: "active", created_by_user: org_admin)
          kitchen = TimekeepingWorkCategory.create!(company: demo_company, name: "Back Kitchen", status: "active", created_by_user: org_admin)

          # Ana starts in Front (v1: Main Hangar / Flight Hours).
          ana_v1 = TimekeepingWorkerAssignment.active.find_by!(company_id: demo_company.id, employee_id: ana.id)
          TimekeepingWorkerAssignmentSite.create!(company: demo_company, worker_assignment: ana_v1, site: hangar, is_primary: true)
          TimekeepingWorkerAssignmentCategory.create!(company: demo_company, worker_assignment: ana_v1, work_category: flight)

          # Ben starts in Back (v1: North Ramp / Back Kitchen) — outside the Front review group.
          ben_v1 = TimekeepingWorkerAssignment.active.find_by!(company_id: demo_company.id, employee_id: ben.id)
          TimekeepingWorkerAssignmentSite.create!(company: demo_company, worker_assignment: ben_v1, site: ramp, is_primary: true)
          TimekeepingWorkerAssignmentCategory.create!(company: demo_company, worker_assignment: ben_v1, work_category: kitchen)
        end
      end

      # On Dec 6: Ana gets v2 still in Front (North Ramp / Flight Hours); Ben transfers from Back -> Front (v2: Main Hangar / Flight Hours).
      at(6, 9, 0) do
        TenantScope.with_company(demo_company.id) do
          service = Timekeeping::Assignments.new
          auth = ->(_locked) { org_admin }
          service.assign_worker!(company: demo_company, employee_id: ana.id,
            params: { review_group_id: groups[:front], site_ids: [ ramp.id ], primary_site_id: ramp.id, work_category_ids: [ flight.id ] },
            authorize: auth)
          service.assign_worker!(company: demo_company, employee_id: ben.id,
            params: { review_group_id: groups[:front], site_ids: [ hangar.id ], primary_site_id: hangar.id, work_category_ids: [ flight.id ] },
            authorize: auth)
        end
      end

      at(7, 12, 0) do
        # 1. HTTP admin team activity for Front-scoped reviewer (manager role):
        get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body

        # 2. Supervisor audience payload for Front-scoped time_supervisor:
        supervisor_payload = TenantScope.with_company(demo_company.id) do
          Timekeeping::TeamActivity.new(audience: :supervisor).activity_payload(
            company: demo_company,
            actor: supervisor,
            week_start: "2026-12-06"
          )
        end

        [ response.parsed_body, supervisor_payload ].each do |payload|
          by_id = payload["recordable_workers"].index_by { |row| row["employee_id"] }

          # Ana stayed in Front for both v1 and v2 -> sees both versions in history.
          ana_history = by_id.fetch(ana.id).dig("work_choices", "history")
          expect(ana_history.map { |snap| snap["assignment_version"] }).to eq([ 2, 1 ])
          expect(ana_history[0]["effective_to"]).to be_nil
          expect(ana_history[1]["effective_to"]).to eq(ana_history[0]["effective_from"])

          # Ben transferred from Back (v1) to Front (v2) -> sees ONLY Front's v2, NEVER Back's v1 ("Back Kitchen").
          ben_history = by_id.fetch(ben.id).dig("work_choices", "history")
          expect(ben_history.map { |snap| snap["assignment_version"] }).to eq([ 2 ])
          expect(by_id.fetch(ben.id).to_json).not_to include("Back Kitchen")
          expect(by_id.fetch(ben.id).to_json).not_to match(/rate|wage|pay_rate|hourly/i)
        end
      end
    end
  end
end
