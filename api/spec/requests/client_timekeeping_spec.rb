# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Client portal Time workspace", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization, subdomain_slug: "time-manager") }
  let(:admin) { create(:user, role: :org_admin, clerk_id: "user_time_admin", organization: organization, company: company) }
  let(:manager) { portal_user(company, "manager") }
  let(:viewer) { portal_user(company, "viewer") }
  let(:worker) { create(:employee, company: company, department: nil) }
  let(:range) { { from_date: "2026-12-01", to_date: "2026-12-07" } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "manager@client-time.example,viewer@client-time.example,supervisor@client-time.example,stranger@client-time.example,worker@client-time.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 14)) { example.run }
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    TenantScope.with_company(company.id) do
      @activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
    end
  end

  def portal_user(target, level)
    create(:user, organization: organization, company: target, role: :client, client_access_level: level,
      email: "#{level}@client-time.example", clerk_id: "user_time_#{level}").tap do |user|
      CompanyAssignment.create!(user: user, company: target)
    end
  end

  def headers_for(user = manager, target: company, **claims)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims).merge("X-Company-Id" => target.id.to_s)
  end

  def call_time(verb, path, params = {}, status: 200, headers: headers_for)
    process(verb, "/api/v1/client/timekeeping_#{path}", params: params, headers: headers, as: (verb == :get ? nil : :json))
    expect(response.status).to eq(status), "#{verb} #{path}: #{response.status} #{response.parsed_body['code'] if response.media_type == 'application/json'}"
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    response.parsed_body
  end

  it "refuses Sign in as sessions on the batch list, bulk review and undo" do
    act = { act: { "sub" => "user_support" } }
    get "/api/v1/client/timekeeping_reviews/batches", headers: headers_for(**act)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
    post "/api/v1/client/timekeeping_reviews/batches/1/undo", params: { action_key: "act-undo", reason: "No" }.to_json,
      headers: headers_for(**act).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
  end

  it "denies both kiosk rosters to time supervisors without disclosing pay" do
    worker
    supervisor = create(:user, role: :time_supervisor, organization: organization, company: company,
      email: "supervisor@client-time.example", clerk_id: "user_time_supervisor")
    CompanyAssignment.create!(user: supervisor, company: company, granted_by: admin)
    %w[admin client].each do |scope|
      get "/api/v1/#{scope}/timekeeping_kiosks", headers: headers_for(supervisor)
      expect(response.status).to eq(403)
      expect(response.body).not_to match(/pay_rate|pay_type|pay_frequency/)
    end
  end

  it "keeps pay and break settings out of viewer responses" do
    worker
    [ [ :get, "kiosks" ], [ :get, "break_settings" ], [ :patch, "break_settings" ] ].each do |verb, path|
      call_time(verb, path, { settings: { rest_break_minutes: 12 }, expected_version: 1 }, headers: headers_for(viewer), status: 403)
      expect(response.body).not_to match(/pay_rate|pay_type|pay_frequency|break_types|rest_break_minutes|minimum_unpaid_meal_minutes/)
    end
  end

  it "refuses break settings for an unassigned company" do
    other = create_live_demo_company(organization: organization, name: "Other", fixture_key: "other-time")
    %i[get patch].each do |verb|
      process(verb, "/api/v1/client/timekeeping_break_settings", headers: headers_for(manager, target: other))
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.body).not_to include("break_types")
    end
  end

  it "reads and audits only the versioned break policy" do
    policy = call_time(:get, "break_settings")
    expect(policy.keys).to match_array(%w[version rest_break_minutes long_rest_threshold_minutes
      long_meal_threshold_minutes break_types meal_relief_question break_options custom_break_types])
    expect(policy).to include("break_types" => %w[unpaid_meal], "meal_relief_question" => false, "custom_break_types" => false)
    changes = { rest_break_minutes: 12, break_types: %w[paid_rest unpaid_meal on_duty_meal],
                meal_relief_question: true }
    input = { settings: changes, expected_version: policy.fetch("version") }
    saved = call_time(:patch, "break_settings", input)
    expect(saved.except("break_options")).to eq(policy.except("break_options").merge(changes.stringify_keys)
      .merge("version" => policy["version"] + 1))
    expect(saved["break_options"].map { |option| option["kind"] }).to eq(%w[paid_rest unpaid_meal on_duty_meal])
    expect(call_time(:get, "break_settings")).to eq(saved)
    TenantScope.with_company(company.id) do
      expect(AuditLog.exists?(company: company, user: manager, action: "timekeeping_policy#settings_updated")).to be(true)
    end
    call_time(:patch, "break_settings", input, status: 409)
    [ { rest_break_minutes: 0 }, { kiosk_wording: true }, { meal_relief_question: "yes" },
      { meal_relief_question: nil } ].each do |invalid|
      call_time(:patch, "break_settings", { settings: invalid, expected_version: saved["version"] }, status: 422)
    end
    expect(call_time(:get, "break_settings")).to eq(saved)
  end

  def recorded_shift
    call_time(:post, "team/staff_assisted_entries",
      { employee_id: worker.id, action_key: "record-work", reason: "Timesheet", recovery_source: "missed_punch",
        clocked_in_at: "2026-12-03T09:00:00+10:00", clocked_out_at: "2026-12-03T15:00:00+10:00" }, status: 201).dig("shift", "id")
  end

  def revision(id)
    rev = call_time(:get, "reviews/shifts/#{id}").dig("shift", "source_revision")
    { expected_correction_revision: rev.fetch("correction_revision"), expected_decision_number: rev.fetch("decision_number"),
      expected_revision_token: rev.fetch("revision_token") }
  end

  it "keeps the hours preview and downloads restricted to staff and authorized time managers" do
    other = create_live_demo_company(organization: organization, name: "Other Kitchen", fixture_key: "other-hours-preview")
    employee_login = create(:user, role: :portal_employee, organization: organization, company: company,
      email: "worker@client-time.example")
    EmployeeAccountLink.create!(user: employee_login, company: company, employee: worker, status: "active")
    recorded_shift

    call_time(:get, "workforce_exports", range)
    expect(response.parsed_body.fetch("rows").sole).to include("clock_out_missing" => false)
    attempts = [
      [ headers_for(viewer), [ 403 ] ],
      [ headers_for(employee_login), [ 401, 403 ] ],
      [ headers_for(manager, target: other), [ 403, 404 ] ]
    ]
    attempts.each do |headers, denied_statuses|
      %w[timekeeping_workforce_exports timekeeping_workforce_exports/download].each do |path|
        get "/api/v1/client/#{path}", params: range.merge(kind: "detailed_csv"), headers: headers
        expect(response.status).to be_in(denied_statuses)
        expect(response.body).not_to include("clock_out_missing", worker.full_name)
      end
    end
  end

  it "offers Time only to the assigned manager and keeps explicit company selection mandatory" do
    [ manager, viewer ].each do |user|
      get "/api/v1/companies", headers: headers_for(user)
      expect(response.parsed_body.fetch("companies").sole.fetch("manage_client_timekeeping")).to eq(user == manager)
    end
    call_time(:get, "reviews", status: 403, headers: bearer(manager.clerk_id))
    call_time(:get, "reviews", status: 403, headers: headers_for(viewer))
    call_time(:get, "reviews", status: 403, headers: headers_for(admin))
    call_time(:post, "assignments/sites", { name: "Blocked" }, status: 403,
      headers: headers_for(manager, act: { "sub" => "user_support" }))
  end

  it "does not fall back to a home company after the assignment expires" do
    # Keep the login valid so the request reaches the company access check.
    other = create_live_demo_company(organization: organization, name: "Still assigned", fixture_key: "still-assigned")
    CompanyAssignment.create!(user: manager, company: other)
    expect(Timekeeping::ClientAccess.available?(manager, company)).to be(true)
    manager.company_assignments.find_by!(company: company).update!(expires_at: 1.second.ago)
    expect(Timekeeping::ClientAccess.available?(manager, company)).to be(false)
    expect(Timekeeping::ShiftReview.can_review_company?(company: company, user: manager, audience: :client)).to be(false)
    get "/api/v1/client/timekeeping_reviews", headers: headers_for
    expect(response.status).to eq(403)
  end

  it "manages sites, location rules, work choices and assignments without granting reviewer access" do
    site = call_time(:post, "assignments/sites", { name: "Front desk" }, status: 201).dig("site", "id")
    call_time(:patch, "assignments/sites/#{site}", { name: "Lobby" })
    call_time(:put, "location_rules/sites/#{site}/pin", { latitude: "13.474500", longitude: "144.750500", radius_meters: 100 })
    call_time(:put, "location_rules/policy", { enforcement: "flag", unavailable_action: "flag" })
    expect(call_time(:get, "location_rules").dig("policy", "enforcement")).to eq("flag")
    call_time(:put, "location_rules/policy", { enforcement: "off", unavailable_action: "block" })
    call_time(:delete, "location_rules/sites/#{site}/pin")
    group = call_time(:post, "assignments/review_groups", { name: "Day" }, status: 201).dig("review_group", "id")
    category = call_time(:post, "assignments/work_categories", { name: "Sales" }, status: 201).dig("work_category", "id")
    schedule = call_time(:post, "assignments/schedules", { name: "Morning", workdays: [ 1, 2 ], start_time_minutes: 480,
      end_time_minutes: 720, timezone: "Pacific/Guam", crosses_midnight: false, early_clock_in_minutes: 5 }, status: 201).dig("schedule", "id")
    call_time(:put, "assignments/workers/#{worker.id}", { site_ids: [ site ], primary_site_id: site, review_group_id: group,
      schedule_id: schedule, flexible_hours: false, work_category_ids: [ category ] })
    call_time(:get, "assignments/workers/#{worker.id}")
    expect(call_time(:get, "assignments")).to include("can_manage_reviewers" => false, "eligible_reviewers" => [])
    expect(response.body).not_to include("user_email")
  end

  it "sets up a kiosk and manages worker PINs without caching secrets" do
    site = call_time(:post, "assignments/sites", { name: "Kitchen" }, status: 201).dig("site", "id")
    call_time(:put, "kiosks/settings", { identification_mode: "pin_only", pairing_duration_days: 90, break_types: %w[paid_rest unpaid_meal] })
    device = call_time(:post, "kiosks", { name: "Counter", site_id: site }, status: 201)
    expect(device.fetch("pairing_code")).to be_present
    call_time(:get, "kiosks")
    call_time(:get, "kiosks/unsaved_actions")
    call_time(:post, "kiosks/workers/#{worker.id}/pin", { mode: "generate" })
    expect(call_time(:get, "kiosk_pins").fetch("scope")).to eq("company")
    call_time(:post, "kiosk_pins/workers/#{worker.id}/reset")
    call_time(:post, "kiosks/workers/pins/assign_all")
    call_time(:post, "kiosks/workers/#{worker.id}/credential/disable")
    call_time(:post, "kiosks/#{device.dig('device', 'id')}/revoke", { reason: "Replaced" })
  end

  it "schedules a worker, clears the shift and archives the preset" do
    preset = call_schedule(:post, "schedule_board/presets", { name: "Day", start_time_minutes: 540, end_time_minutes: 1020,
      early_clock_in_minutes: 5 }, status: 201).dig("preset", "id")
    call_schedule(:patch, "schedule_board/presets/#{preset}", { name: "Weekday" })
    shift = call_schedule(:post, "schedule_board/shifts", { employee_ids: [ worker.id ], work_dates: [ "2026-12-08" ],
      preset_id: preset }, status: 201).dig("scheduled_shifts", 0, "id")
    call_schedule(:get, "schedule_board")
    call_schedule(:post, "schedule_board/shifts/#{shift}/clear", { reason: "Swap" })
    call_schedule(:post, "schedule_board/presets/#{preset}/archive")
  end

  # p3.05 (#878): the shared schedule board actions reach the client namespace.
  def pay_fields = /pay_rate|pay_type|pay_frequency|hourly_rate|salary/

  # A successful client schedule response never carries pay or money fields.
  def call_schedule(verb, path, params = {}, **options)
    body = call_time(verb, path, params, **options)
    expect(response.body).not_to match(pay_fields), "#{verb} #{path} disclosed a pay field"
    body
  end

  def seed_week!
    presets = call_schedule(:post, "schedule_board/presets/suggested", {}, status: 201).fetch("presets")
    expect(presets.map { |preset| preset["name"] }).to match_array(%w[Morning Mid Closing])
    ids = presets.to_h { |preset| [ preset["name"], preset["id"] ] }
    shifts = call_schedule(:post, "schedule_board/shifts",
      { employee_ids: [ worker.id ], work_dates: %w[2026-12-08 2026-12-09], preset_id: ids["Morning"] }, status: 201).fetch("scheduled_shifts")
    [ ids, shifts ]
  end

  def schedule_counts
    TenantScope.with_company(company.id) { [ TimekeepingScheduledShift.count, TimekeepingSchedulePreset.count ] }
  end

  it "lets a client manager add suggested presets, copy a week, edit a shift and clear one day" do
    ids, shifts = seed_week!
    expect(call_schedule(:post, "schedule_board/presets/suggested", {}, status: 201)).to include("presets" => [], "skipped_names" => %w[Morning Mid Closing])

    copied = call_schedule(:post, "schedule_board/copy_week",
      { source_week_start: "2026-12-06", target_week_start: "2026-12-13", expected_count: 2 }, status: 201)
    expect(copied).to include("created_count" => 2, "skipped" => [])
    expect(call_schedule(:get, "schedule_board", { week_start: "2026-12-13" }).fetch("workers").flat_map { |row| row["shifts"] }.size).to eq(2)

    edited = call_schedule(:post, "schedule_board/shifts/#{shifts.first['id']}/replace", { preset_id: ids["Closing"], reason: "Swapped to close" })
    expect(edited.dig("scheduled_shift", "preset_id")).to eq(ids["Closing"])
    expect(edited.dig("cleared_scheduled_shift", "status")).to eq("cleared")

    board = call_schedule(:get, "schedule_board", { week_start: "2026-12-06" })
    day_ids = board.fetch("workers").flat_map { |row| row["shifts"] }
      .select { |shift| shift["work_date"] == "2026-12-09" && shift["status"] == "scheduled" && !shift["worked"] }.map { |shift| shift["id"] }.sort
    expect(day_ids.size).to eq(1)
    cleared = call_schedule(:post, "schedule_board/clear_week",
      { week_start: "2026-12-06", work_date: "2026-12-09", reason: "Closed", expected_count: 1, expected_clearable_shift_ids: day_ids })
    expect(cleared).to include("cleared_count" => 1)
    call_schedule(:post, "schedule_board/clear_week",
      { week_start: "2026-12-06", work_date: "2026-12-09", reason: "Closed", expected_count: 1 }, status: 422)
    expect(response.body).not_to match(pay_fields)
  end

  it "keeps staff-only leave summaries off the client schedule board" do
    seed_week!
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: worker.id)
      guam = Time.find_zone!("Pacific/Guam")
      request = TimekeepingLeaveRequest.create!(
        company: company, clock_subject: subject, employee: worker, requested_by_user: admin, leave_type: "sick",
        start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 10), starts_at: guam.local(2026, 12, 10), ends_at: guam.local(2026, 12, 11)
      )
      TimekeepingLeaveRequestEvent.create!(company: company, leave_request: request, version: 0, event_type: "submitted",
        to_status: "pending", actor_user: admin, actor_role: "worker", created_at: Time.current)
    end

    board = call_schedule(:get, "schedule_board", { week_start: "2026-12-06" })
    expect(board.fetch("workers").map { |row| row["employee_id"] }).to include(worker.id)
    expect(board.fetch("workers").flat_map(&:keys)).not_to include("leave")
    expect(response.body).not_to match(/leave_type|Sick/)

    # The staff board still shows it.
    get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: headers_for(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("workers").flat_map { |row| row["leave"] || [] }.map { |row| row["leave_type"] }).to eq([ "sick" ])
  end

  it "refuses every new schedule write for a client viewer with no writes" do
    ids, shifts = seed_week!
    before = schedule_counts
    headers = headers_for(viewer)
    {
      "schedule_board/presets/suggested" => {},
      "schedule_board/copy_week" => { source_week_start: "2026-12-06", target_week_start: "2026-12-13", expected_count: 2 },
      "schedule_board/shifts/#{shifts.first['id']}/replace" => { preset_id: ids["Closing"], reason: "Swap" },
      "schedule_board/clear_week" => { week_start: "2026-12-06", work_date: "2026-12-08", reason: "Closed", expected_count: 1,
                                       expected_clearable_shift_ids: [ shifts.first["id"] ] }
    }.each do |path, body|
      process(:post, "/api/v1/client/timekeeping_#{path}", params: body, headers: headers, as: :json)
      expect(response.status).to eq(403), path
      expect(response.parsed_body["code"]).to eq("client_view_only")
      expect(response.body).not_to match(pay_fields)
    end
    expect(schedule_counts).to eq(before)
  end

  it "keeps the new schedule writes closed to another company and to a company with the phone clock off" do
    ids, shifts = seed_week!
    before = schedule_counts
    off = create_live_demo_company(organization: organization, name: "Phone clock off", fixture_key: "phone-clock-off")
    stranger = create(:user, organization: organization, company: off, role: :client, client_access_level: "manager",
      email: "stranger@client-time.example", clerk_id: "user_time_stranger")
    CompanyAssignment.create!(user: stranger, company: off)
    bodies = {
      "schedule_board/presets/suggested" => {},
      "schedule_board/copy_week" => { source_week_start: "2026-12-06", target_week_start: "2026-12-13", expected_count: 2 },
      "schedule_board/shifts/#{shifts.first['id']}/replace" => { preset_id: ids["Closing"], reason: "Swap" },
      "schedule_board/clear_week" => { week_start: "2026-12-06", work_date: "2026-12-08", reason: "Closed", expected_count: 1,
                                       expected_clearable_shift_ids: [ shifts.first["id"] ] }
    }
    bodies.each do |path, body|
      url = "/api/v1/client/timekeeping_#{path}"
      process(:post, url, params: body, headers: headers_for(stranger, target: company), as: :json)
      cross_company = [ response.status, response.body ]
      expect(cross_company.first).to eq(403), "#{path} across companies"
      expect(cross_company.last).not_to match(pay_fields), "#{path} across companies disclosed a pay field"
      process(:post, url, params: body, headers: headers_for(stranger, target: off), as: :json)
      expect(response.status).to eq(404), "#{path} with the phone clock off"
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      expect(response.body).not_to match(pay_fields)
    end
    expect(schedule_counts).to eq(before)
  end

  it "records live time and sees the whole team without any reviewer grants" do
    punch = { employee_id: worker.id, reason: "Phone unavailable" }
    id = call_time(:post, "team/staff_assisted_clock_ins", punch.merge(action_key: "clock-in", clocked_in_at: "2026-12-07T09:00:00+10:00"),
      status: 201).dig("shift", "id")
    call_time(:get, "team/whos_working")
    expect(response.body).to include(worker.full_name)
    call_time(:post, "team/staff_assisted_clock_outs", punch.merge(action_key: "clock-out", shift_id: id, clocked_out_at: "2026-12-07T13:00:00+10:00"))
    expect(call_time(:get, "team/activity").fetch("recordable_workers")).to include(include("employee_id" => worker.id))
  end

  it "shows who's working from the manager's own company only, and refuses a viewer and another company" do
    other = create_live_demo_company(organization: organization, name: "Other Kitchen", fixture_key: "other-kitchen")
    TenantScope.with_company(other.id) do
      # A fresh admin: the shared one already remembered its companies from before this one existed.
      ModuleSwitch.turn_on_for_demo!(other, Timekeeping::PhoneClock::SWITCH_KEY, actor: User.find(admin.id), expected_id: nil)
    end
    stranger = create(:user, organization: organization, company: other, role: :client, client_access_level: "manager",
      email: "stranger@client-time.example", clerk_id: "user_time_stranger")
    CompanyAssignment.create!(user: stranger, company: other)
    call_time(:post, "team/staff_assisted_clock_ins",
      { employee_id: worker.id, reason: "Phone unavailable", action_key: "in-now", clocked_in_at: "2026-12-07T09:00:00+10:00" }, status: 201)

    mine = call_time(:get, "team/whos_working")
    expect(mine["company_id"]).to eq(company.id)
    expect(mine["working"].pluck("full_name")).to eq([ worker.full_name ])
    expect(mine["summary"]).to include("working_count" => 1, "on_break_count" => 0)
    expect(response.body).not_to match(/pay_rate|pay_type/)

    # The other company's manager sees their own, empty, board and can't ask for this one.
    theirs = call_time(:get, "team/whos_working", headers: headers_for(stranger, target: other))
    expect(theirs).to include("company_id" => other.id, "working" => [])
    get "/api/v1/client/timekeeping_team/whos_working", headers: headers_for(stranger, target: company)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include(worker.full_name)

    get "/api/v1/client/timekeeping_team/whos_working", headers: headers_for(viewer)
    expect(response).to have_http_status(:forbidden)
  end

  # AP-1: a client manager sees hours alerts and category switches wherever
  # clock rules are open, like staff reviewers. The clock rules page and the
  # client staff-assisted category switch stay staff-only.
  it "shows hours alerts and category switches to the client manager where clock rules are open, never the rules page (p3.02, AP-1)" do
    id = call_time(:post, "team/staff_assisted_clock_ins",
      { employee_id: worker.id, reason: "Phone unavailable", action_key: "rules-in", clocked_in_at: "2026-12-07T09:00:00+10:00" },
      status: 201).dig("shift", "id")
    TenantScope.with_company(company.id) do
      expect(Timekeeping::ClockRules.available?(company)).to be(true)
      TimekeepingClockRule.create!(company: company, early_clock_in_minutes: 0, schedule_required: true,
        daily_alert_minutes: 1, weekly_alert_minutes: 1, updated_by_user: admin)
      category = TimekeepingWorkCategory.create!(company: company, name: "Rules Prep", code: "RP", status: "active", created_by_user: admin)
      shift = TimekeepingShift.find(id)
      TimekeepingWorkCategorySwitch.create!(
        company: company, clock_subject: shift.clock_subject, shift: shift, employee: worker, sequence_number: 1,
        to_work_category: category, to_work_category_name: category.name, switched_at: Time.zone.parse("2026-12-07T10:00:00+10:00"),
        work_date: Date.new(2026, 12, 7), timezone: "Pacific/Guam", capture_channel: "manual_recovery", actor_user: admin,
        client_action_key: "rules-switch", request_fingerprint: "b" * 64, reason: "Inserted for the client check", created_at: Time.current
      )
    end

    row = call_time(:get, "team/whos_working").fetch("working").sole
    expect(row).to include("work_category_name" => "Rules Prep")
    # Since AP-5 a client manager records switches too, so the row lists the categories to switch to.
    expect(row).to have_key("allowed_work_categories")
    queue = call_time(:get, "reviews")
    expect(queue.dig("summary", "hours_alert_count")).to eq(1)
    queue_alert = queue.fetch("shifts").sole.fetch("hours_alert")
    expect(queue_alert["triggered"]).to be(true)
    detail = call_time(:get, "reviews/shifts/#{id}").fetch("shift")
    expect(detail.dig("hours_alert", "triggered")).to be(true)
    # The worker has no review group; the client manager reviews the whole company, so the hours are all of them.
    [ queue_alert, detail.fetch("hours_alert") ].each do |alert|
      expect(alert.dig("daily", "worked_seconds")).to be > 0
      expect(alert.dig("weekly", "worked_seconds")).to be > 0
      expect([ alert.dig("daily", "scope"), alert.dig("weekly", "scope") ]).not_to include(Timekeeping::ReviewVisibility::SCOPE_REVIEW_GROUPS)
    end
    expect(detail.fetch("history").pluck("kind")).to include("work_category_switch")
    expect(response.body).not_to match(/pay_rate|pay_type/)

    process(:get, "/api/v1/client/timekeeping_clock_rules", headers: headers_for)
    expect(response).to have_http_status(:not_found)
    process(:post, "/api/v1/client/timekeeping_team/staff_assisted_category_switches", headers: headers_for, as: :json,
      params: { employee_id: worker.id, shift_id: id, action_key: "client-switch", work_category_id: "1", switched_at: "2026-12-07T11:00:00+10:00",
                reason: "Try" })
    # The client route exists now (AP-5); a category the worker isn't assigned is refused and writes nothing.
    expect(response.status).to eq(422), response.body
    expect(TenantScope.with_company(company.id) { TimekeepingWorkCategorySwitch.where(company_id: company.id).count }).to eq(1)
  end

  it "keeps the audit group out of both portals without hiding an actual archived group with the same name" do
    id = recorded_shift
    call_time(:post, "reviews/shifts/#{id}/decisions", revision(id).merge(action_key: "approve", review_status: "approved"), status: 201)
    expect(response.parsed_body.fetch("decision")).to include("review_group_id" => nil)
    expect(response.parsed_body.dig("shift", "current_decision")).to include("review_group_id" => nil)
    audit_group = TenantScope.with_company(company.id) do
      TimekeepingReviewGroup.unassigned_audit.where(company: company).sole
    end
    expect(call_time(:get, "reviews").fetch("assigned_review_groups")).to be_empty
    call_time(:get, "reviews", { review_group_id: audit_group.id }, status: 403)
    call_time(:get, "workforce_exports", range.merge(review_group_id: audit_group.id), status: 403)
    call_time(:post, "assignments/review_groups", { name: "Reserved", code: audit_group.code }, status: 422)

    real = call_time(:post, "assignments/review_groups", { name: "Unassigned shifts" }, status: 201).fetch("review_group")
    call_time(:post, "assignments/review_groups/#{real.fetch('id')}/archive")
    expect(call_time(:get, "reviews").fetch("assigned_review_groups").pluck("id")).to eq([ real["id"] ])
    { "admin" => admin, "client" => manager }.each do |prefix, user|
      get "/api/v1/#{prefix}/timekeeping_assignments", headers: headers_for(user)
      expect(response.parsed_body.fetch("review_groups").pluck("id")).to eq([ real["id"] ])
      get "/api/v1/#{prefix}/timekeeping_workforce_exports", params: range, headers: headers_for(user)
      expect(response.parsed_body.fetch("review_group_options").pluck("id")).to eq([ real["id"] ])
      expect(response.parsed_body.dig("totals", "shift_count")).to eq(1)
      get "/api/v1/#{prefix}/timekeeping_activity_history", params: range, headers: headers_for(user)
      expect(response.parsed_body.dig("filters", "review_groups").pluck("id")).to eq([ real["id"] ])
      events = response.parsed_body.fetch("events")
      expect(events.pluck("action")).to include("review_approved")
      group_events = events.select { |event| %w[review_group_created review_group_archived].include?(event["action"]) }
      expect(group_events.map { |event| event.dig("review_group", "id") }).to eq([ real["id"], real["id"] ])
    end
  end

  it "reviews unassigned shifts, requires a reason for locked edits and audits the override (with a time-lock grant)" do
    create(:timekeeping_lock_grant, company: company, user: manager, granted_by_user: admin)
    id = recorded_shift
    expect(call_time(:get, "reviews").fetch("shifts").sole).to include("id" => id, "review_group" => nil)
    decision = revision(id).merge(action_key: "approve-first", review_status: "approved")
    call_time(:post, "reviews/shifts/#{id}/decisions", decision, status: 201)
    expect(response.body).not_to match(/material_components|work_profile_pay_basis|material_evidence_fingerprint|pay_basis/)
    period = call_time(:post, "period_locks", { action_key: "lock-first", starts_on: "2026-12-01", ends_on: "2026-12-05",
      reason: "Reviewed" }, status: 201).dig("lock", "id")
    expect(call_time(:get, "period_locks")).to include("can_unlock" => true, "can_correct_locked_time" => true)
    fix = revision(id).merge(action_key: "fix-clock", corrected_clocked_in_at: "2026-12-03T09:00:00+10:00",
      corrected_clocked_out_at: "2026-12-03T14:00:00+10:00", reason: "Left early")
    call_time(:post, "reviews/shifts/#{id}/corrections", fix, status: 409)
    call_time(:post, "reviews/shifts/#{id}/corrections", fix.merge(locked_period_override: true, reason: ""), status: 422)
    call_time(:post, "reviews/shifts/#{id}/corrections", fix.merge(locked_period_override: true), status: 201)
    expect(response.parsed_body.dig("correction", "metadata", "locked_period_override", "id")).to eq(period)
    expect(response.parsed_body.fetch("correction")).to include("review_group_id" => nil)
    expect(response.parsed_body.dig("shift", "corrections").sole).to include("review_group_id" => nil)
    expect(response.parsed_body.dig("shift", "decisions").sole).to include("review_group_id" => nil)
    TenantScope.with_company(company.id) do
      expect(AuditLog.exists?(company: company, user: manager, action: "timekeeping_period_lock#authorized_override")).to be(true)
    end
    call_time(:post, "period_locks/#{period}/unlock", { action_key: "unlock-first", reason: " " }, status: 422)
    call_time(:post, "period_locks/#{period}/unlock", { action_key: "unlock-first", reason: "Reopen" })
    TenantScope.with_company(company.id) do
      entry = AuditLog.find_by!(company: company, user: manager, action: "timekeeping_period_lock#unlock", record_id: period)
      expect(entry.metadata.fetch("reason")).to eq("Reopen")
      expect(entry).to have_attributes(actor_type: "client_user", ip_address: "127.0.0.1")
    end
    bulk = { action_key: "bulk-review", review_status: "approved", reason: "Verified", items: [ revision(id).merge(shift_id: id) ] }
    expect(call_time(:post, "reviews/bulk_decisions", bulk).dig("summary", "saved")).to eq(1)

    # The batch covers a shift with no review group; a client manager sees it and can undo it (p3.09).
    # Newest first: the bulk batch, then the 1-shift batch the single approval above saved.
    batches = call_time(:get, "reviews/batches").fetch("batches")
    expect(batches.pluck("requested_count")).to eq([ 1, 1 ])
    batch_id = batches.first.fetch("id")
    expect(batches.first.fetch("action_key")).to eq("bulk-review")
    undone = call_time(:post, "reviews/batches/#{batch_id}/undo", { action_key: "undo-bulk", reason: "Recheck" })
    expect(undone.fetch("summary")).to include("reverted" => 1, "preserved" => 0)
    expect(call_time(:get, "reviews").dig("shifts", 0, "current_review_status")).to eq("pending")
  end

  it "attests exceptions and filters both fresh and replayed employer evidence" do
    id = recorded_shift
    attestation = { action_key: "confirm-meal", exception_type: "meal_waiver", work_date: "2026-12-03",
      reason: "Mutual agreement", evidence_summary: "Signed waiver", expected_revision_token: revision(id)[:expected_revision_token] }
    call_time(:post, "reviews/shifts/#{id}/exceptions/attest", attestation.merge(expected_revision_token: "0" * 64), status: 409)
    2.times do
      call_time(:post, "reviews/shifts/#{id}/exceptions/attest", attestation, status: 201)
      expect(response.body).not_to match(/practice_choice|metadata|material_components/)
    end
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    call_time(:post, "reviews/shifts/#{id}/exceptions/attest", attestation.merge(reason: "Different waiver"), status: 409)
    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftException.where(company: company, actor_user: manager, authority_kind: "employer_attestation").count).to eq(1)
      expect(AuditLog.exists?(company: company, user: manager, action: "timekeeping_phone_clock#attest_exception")).to be(true)
    end
  end

  it "includes other groups in the queue and workforce downloads, even without any reviewer assignment" do
    TenantScope.with_company(company.id) do
      group = TimekeepingReviewGroup.create!(company: company, name: "Front", created_by_user: admin)
      subject = TimekeepingClockSubject.create!(company: company, employee: worker)
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: worker, review_group: group,
        assigned_at: 7.days.ago, assigned_by_user: admin, version: 1)
    end
    id = recorded_shift
    expect(call_time(:get, "reviews").dig("shifts", 0, "review_group", "name")).to eq("Front")
    call_time(:post, "reviews/shifts/#{id}/decisions", revision(id).merge(action_key: "approve-group", review_status: "approved"), status: 201)
    expect(call_time(:get, "workforce_exports", range)).to include("audience" => "client", "totals" => include("shift_count" => 1))
    %w[detailed_csv timesheet_pdf].each do |kind|
      call_time(:get, "workforce_exports/download", range.merge(kind: kind))
      expect(response.media_type).to eq(kind.end_with?("pdf") ? "application/pdf" : "text/csv")
    end
    expect(call_time(:get, "activity_history", range).fetch("audience")).to eq("client")
    call_time(:get, "activity_history/export", range)
    expect(response.media_type).to eq("text/csv")
  end

  it "refuses decisions, corrections, bulk review and assisted entries on a linked employee" do
    id = recorded_shift
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: worker, user: manager, status: "active", activated_at: 5.days.ago)
    end
    expect(call_time(:get, "reviews").dig("shifts", 0, "self_review_blocked")).to be(true)
    rev = revision(id)
    call_time(:post, "reviews/shifts/#{id}/decisions", rev.merge(action_key: "self-check", review_status: "approved"), status: 403)
    call_time(:post, "reviews/shifts/#{id}/corrections", rev.merge(action_key: "self-fix", reason: "Left early",
      corrected_clocked_in_at: "2026-12-03T09:00:00+10:00", corrected_clocked_out_at: "2026-12-03T14:00:00+10:00"), status: 403)
    call_time(:post, "reviews/shifts/#{id}/exceptions/attest", rev.merge(action_key: "self-attest", exception_type: "meal_waiver",
      reason: "Mutual agreement", evidence_summary: "Signed waiver"), status: 403)
    bulk = { action_key: "bulk-self", review_status: "approved", reason: "Check", items: [ rev.merge(shift_id: id) ] }
    expect(call_time(:post, "reviews/bulk_decisions", bulk, status: 409).dig("refused", 0, "code")).to eq("self_review_forbidden")
    call_time(:post, "team/staff_assisted_clock_ins", { action_key: "self-punch", clocked_in_at: "2026-12-07T09:00:00+10:00", employee_id: worker.id, reason: "Phone unavailable" }, status: 403)
  end

  # Optional self-approval (Timekeeping::SelfApproval) never reaches employer
  # attestation: without a grant the shift review locks refuse it
  # (self_review_forbidden); with one, ClientAttestation refuses it on its own
  # (self_attestation_forbidden). Either way nothing is written.
  it "refuses a client manager's attestation of their own exception, with or without self-approval" do
    id = recorded_shift
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: worker, user: manager, status: "active", activated_at: 5.days.ago)
    end
    attest = ->(key) do
      call_time(:post, "reviews/shifts/#{id}/exceptions/attest", revision(id).merge(action_key: key, exception_type: "meal_waiver",
        work_date: "2026-12-03", reason: "Mutual agreement", evidence_summary: "Signed waiver"), status: 403)
    end

    expect(attest.call("own-attest-no-grant")["code"]).to eq("self_review_forbidden")

    TenantScope.with_company(company.id) { create(:timekeeping_self_approval_grant, company: company, user: manager, granted_by_user: admin) }
    expect(attest.call("own-attest-grant")["code"]).to eq("self_attestation_forbidden")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftException.where(company: company, authority_kind: "employer_attestation")).to be_empty
      expect(TimekeepingClockAction.where(company: company, action_type: "attest_exception")).to be_empty
      expect(AuditLog.where(company: company, action: "timekeeping_phone_clock#attest_exception")).to be_empty
    end
  end

  it "keeps kiosk history after a pause but refuses new setups and normal review" do
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: @activation.id, reason: "Pause")
    end
    get "/api/v1/companies", headers: headers_for
    expect(response.parsed_body.fetch("companies").sole.fetch("manage_client_timekeeping")).to be(true)
    call_time(:get, "kiosks")
    %i[get patch].each do |verb|
      expect(call_time(verb, "break_settings", status: 404)).to include("code" => "module_switched_off")
    end
    call_time(:post, "kiosks", status: 404)
    call_time(:get, "reviews", status: 404)
  end

  it "requires the Timekeeping entitlement even with the switch enabled" do
    TenantScope.with_company(company.id) do
      CompanyEntitlement.create!(company: company, organization: organization, effective_on: PayrollBusinessClock.today,
        version: 1, plan_key: "portals_hr", payer_type: "client", enforcement_mode: "enforced", reason: "Portals only")
    end
    get "/api/v1/companies", headers: headers_for
    expect(response.parsed_body.fetch("companies").sole.fetch("manage_client_timekeeping")).to be(false)
    call_time(:get, "reviews", status: 403)
    call_time(:post, "assignments/sites", { name: "Blocked" }, status: 403)
  end

  def time_routes(namespace)
    Rails.application.routes.routes.filter_map do |route|
      next unless route.defaults[:controller].to_s.start_with?("api/v1/#{namespace}/timekeeping_")

      [ route.verb.downcase.to_sym, route.path.spec.to_s.sub("(.:format)", "").gsub(/:\w+/, "999") ]
    end
  end

  it "refuses every client write for viewers and exposes no practice or reviewer grant routes" do
    routes = time_routes("client")
    expect(routes.size).to be > 40
    expect(routes.map(&:last).join).not_to match(/practice_choices|work_details|staff_time_history|reviewers|time_only_grants/)
    headers = headers_for(viewer)
    routes.each do |verb, path|
      next if verb == :get

      process(verb, path, headers: headers, as: :json)
      expect(response.status).to eq(403), "#{verb} #{path}"
      expect(response.parsed_body["code"]).to eq("client_view_only")
    end
  end

  it "keeps all staff Time endpoints including practice tools closed to client managers" do
    headers = headers_for
    routes = time_routes("admin")
    expect(routes.map(&:last).join).to include("practice_choices", "work_details", "staff_time_history")
    routes.each do |verb, path|
      process(verb, path, headers: headers, as: (verb == :get ? nil : :json))
      expect(response.status).to eq(403), "#{verb} #{path}"
    end
  end

  it "rejects the wrong company across the whole client namespace" do
    other = create_live_demo_company(organization: organization, name: "Other demo", fixture_key: "other-demo")
    headers = headers_for(portal_user(other, "manager"))
    time_routes("client").each do |verb, path|
      process(verb, path, headers: headers, as: (verb == :get ? nil : :json))
      expect(response.status).to eq(403), "#{verb} #{path}"
    end
  end

  it "keeps real companies dark while the phone clock is off" do
    live = create(:company, organization: organization)
    headers = headers_for(portal_user(live, "manager"), target: live)
    %i[get patch].each do |verb|
      expect(call_time(verb, "break_settings", status: 404, headers: headers)).to include("code" => "module_switched_off")
    end
    call_time(:get, "reviews", status: 404, headers: headers)
    call_time(:post, "kiosks", status: 404, headers: headers)
  end
end
