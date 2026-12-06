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

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "Test week", expected_count: 8 }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clear_week_changed", "clearable_count" => 7, "kept_worked_count" => 1)
      expect(TenantScope.with_company(demo_company.id) { TimekeepingScheduledShift.where(company_id: demo_company.id).scheduled.count }).to eq(8)

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-07", reason: "Test week", expected_count: 7 }, staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_week_start")

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "", expected_count: 7 }, staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")

      json_post("/api/v1/admin/timekeeping_schedule_board/clear_week",
        { week_start: "2026-12-06", reason: "Test week", expected_count: 7 }, staff_headers(org_admin))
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

        json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
          entry.merge(action_key: "staff-entry-2", clocked_in_at: "2026-12-07T18:00:00+10:00"), staff_headers(reviewer))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")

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
end
