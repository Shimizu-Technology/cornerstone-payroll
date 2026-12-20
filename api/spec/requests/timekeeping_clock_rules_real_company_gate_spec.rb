# frozen_string_literal: true

require "rails_helper"

# p3.02 (#875) stays off for a real company after Phone clock went GA
# (#1308) until an admin turns on timekeeping.clock_rules for it (AP-1, see
# timekeeping_clock_rules_real_company_opt_in_spec.rb): a real company that
# has gone live on Phone clock gets no clock rules page, no category
# switches, no hours alerts and no clock rule enforcement on the phone or the
# kiosk, even when clock rule and switch rows exist in its database
# (Timekeeping::ClockRules.available?).
RSpec.describe "Clock rules stay demo-only for a real Phone clock company", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Real Rules Co", payroll_environment: "live", subdomain_slug: "real-rules-co")
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_rr_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_rr_manager") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Dana", last_name: "Lim") }
  let!(:worker_user) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_rr_dana") }
  let!(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee, status: "active") }
  let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" } }
  let(:rule_keys) { %w[clock_rules hours_alerts work_category] }

  around do |example|
    travel_to(guam.local(2026, 12, 15, 9, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)

    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
      )
      # The #1308 GA state: Phone clock genuinely on for a real company.
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
        checks: readiness, session_claims: session_claims)
    end

    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Front Office", code: "FRONT" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body
    group_id = response.parsed_body.dig("review_group", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers", params: { user_id: manager.id }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body

    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { org_admin }
      @site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Front Office", code: "FO" }, authorize: auth)[:id])
      @desk = TimekeepingWorkCategory.find(assignments.create_work_category!(company: company, params: { name: "Desk", code: "DK" }, authorize: auth)[:id])
      @phones = TimekeepingWorkCategory.find(
        assignments.create_work_category!(company: company, params: { name: "Phones", code: "PH" }, authorize: auth)[:id]
      )
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ @site.id ], primary_site_id: @site.id, work_category_ids: [ @desk.id, @phones.id ], review_group_id: group_id },
        authorize: auth)
      # Rows written straight to the database: every rule on, the strictest it can be.
      TimekeepingClockRule.create!(company: company, early_clock_in_minutes: 0, schedule_required: true,
        daily_alert_minutes: 1, weekly_alert_minutes: 1, updated_by_user: org_admin)
    end
  end

  def staff_headers(user = org_admin)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def phone_headers
    bearer(worker_user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def kiosk_post(path, device_token, params = {}, session_token: nil)
    headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    headers["X-Kiosk-Session-Token"] = session_token if session_token
    post path, params: params.to_json, headers: headers
  end

  def expect_switched_off
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  # A shift clocked in on the phone at 9:00, with a category switch row
  # inserted directly at 9:30 as if one had been recorded.
  def open_shift_with_inserted_switch!
    post "/api/v1/employee/clock/in", params: { action_key: "rr-in-1", site_id: @site.id.to_s, work_category_id: @desk.id.to_s }.to_json,
      headers: phone_headers
    expect(response).to have_http_status(:created), response.body
    shift = TimekeepingShift.find(response.parsed_body.dig("shift", "id"))
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      TimekeepingWorkCategorySwitch.create!(
        company: company, clock_subject: subject, shift: shift, employee: employee, sequence_number: 1,
        from_work_category: @desk, from_work_category_name: "Desk", to_work_category: @phones, to_work_category_name: "Phones",
        switched_at: guam.local(2026, 12, 15, 9, 30), work_date: Date.new(2026, 12, 15), timezone: "Pacific/Guam",
        capture_channel: "manual_recovery", actor_user: org_admin, client_action_key: "rr-inserted-switch",
        request_fingerprint: "a" * 64, reason: "Inserted directly", created_at: Time.current
      )
    end
    shift
  end

  it "is closed by the gate itself, whatever rows exist" do
    expect(company.demo?).to be(false)
    expect(ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(true)
    expect(Timekeeping::ClockRules.available?(company)).to be(false)
    # A seeded required-schedule refusal never reaches Team activity or staff-assisted entry.
    expect(Timekeeping::TeamActivity.refusal_codes(company)).to eq(%w[clock_in_too_early scheduled_shift_ended])
    TenantScope.with_company(company.id) do
      expect(TimekeepingClockRule.where(company_id: company.id).count).to eq(1)
      expect(Timekeeping::ClockRules.for(company)).to eq(Timekeeping::ClockRules::DEFAULT)
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      evaluation = Timekeeping::Attendance.evaluate_clock_in(company: company, clock_subject: subject, at: Time.current)
      expect(evaluation).to have_attributes(outcome: :allowed, attendance_status: "unscheduled")
      expect(Timekeeping::HoursAlerts.worker_payload(company: company, clock_subject: subject, now: Time.current)).to be_nil
    end
  end

  it "answers 404 module_switched_off on the clock rules page and the staff-assisted category switch" do
    get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
    expect_switched_off
    put "/api/v1/admin/timekeeping_clock_rules",
      params: { early_clock_in_minutes: 5, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                expected_lock_version: 0 }.to_json,
      headers: staff_headers
    expect_switched_off
    expect(TenantScope.with_company(company.id) { TimekeepingClockRule.find_by!(company_id: company.id).early_clock_in_minutes }).to eq(0)

    shift = open_shift_with_inserted_switch!
    travel_to(guam.local(2026, 12, 15, 10, 0)) do
      post "/api/v1/admin/timekeeping_team/staff_assisted_category_switches",
        params: { employee_id: employee.id, shift_id: shift.id.to_s, action_key: "rr-staff-switch", work_category_id: @desk.id.to_s,
                  switched_at: guam.local(2026, 12, 15, 9, 45).iso8601, reason: "Missed switch" }.to_json,
        headers: staff_headers(manager)
      expect_switched_off
    end
    expect(TenantScope.with_company(company.id) { TimekeepingWorkCategorySwitch.where(company_id: company.id).count }).to eq(1)
  end

  it "keeps the phone clock free of clock rules, alerts and category switches" do
    get "/api/v1/employee/context", headers: phone_headers
    expect(response.parsed_body.fetch("features")).to include("phone_clock" => true)
    expect(response.parsed_body.fetch("features")).not_to have_key("clock_rules")

    get "/api/v1/employee/clock", headers: phone_headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.keys & rule_keys).to be_empty
    expect(response.parsed_body.dig("schedule_window", "schedule_required")).to be(false)
    expect(response.parsed_body.dig("schedule_window", "state")).not_to eq("schedule_required")

    # Required schedule is saved on, but an unscheduled clock-in goes through as before.
    shift = open_shift_with_inserted_switch!
    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftAttendance.find_by!(company_id: company.id, shift_id: shift.id).attendance_status).to eq("unscheduled")
    end

    travel_to(guam.local(2026, 12, 15, 10, 0)) do
      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.keys & rule_keys).to be_empty
      # The open shift still reads as the clock-in category; the inserted switch never shows.
      expect(response.parsed_body.fetch("active_shift").to_json).to include("Desk")
      expect(response.parsed_body.fetch("active_shift").to_json).not_to include("Phones")
      expect(response.parsed_body.dig("active_shift", "work_category_switches")).to eq([])
      # Recent shifts (PR-D #7) never names the switch either.
      expect(response.parsed_body.fetch("recent_shifts").map { |row| row["work_category_switches"] }).to all(eq([]))
      expect(response.parsed_body.fetch("recent_shifts").to_json).not_to include("Phones")

      post "/api/v1/employee/clock/category_switches", params: { action_key: "rr-phone-switch", work_category_id: @desk.id.to_s }.to_json,
        headers: phone_headers
      expect_switched_off
    end
    expect(TenantScope.with_company(company.id) { TimekeepingWorkCategorySwitch.where(company_id: company.id).count }).to eq(1)
  end

  it "keeps clock rules off the kiosk" do
    put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site.id, name: "Front Tablet" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    device_token = response.parsed_body.fetch("device_token")
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: staff_headers
    expect(response).to have_http_status(:ok), response.body

    kiosk_post("/api/v1/kiosk/sessions", device_token, { pin: response.parsed_body.fetch("pin") })
    expect(response).to have_http_status(:created), response.body
    # Unscheduled, with Required schedule saved on: the kiosk clocks in as before.
    kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "rr-kiosk-in" }, session_token: response.parsed_body.fetch("session_token"))
    expect(response).to have_http_status(:created), response.body
    expect(response.body).not_to include("schedule_required")
  end

  it "shows each scheduled shift's own early window, not the saved company window" do
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee.id ], work_dates: [ "2026-12-16" ], start_time_minutes: 540, end_time_minutes: 1020,
                early_clock_in_minutes: 30 }.to_json,
      headers: staff_headers
    expect(response).to have_http_status(:created), response.body

    get "/api/v1/employee/schedule", headers: phone_headers
    expect(response).to have_http_status(:ok), response.body
    upcoming = response.parsed_body.fetch("upcoming_shifts").find { |row| row["work_date"] == "2026-12-16" }
    expect(upcoming).to include("early_clock_in_minutes" => 30, "earliest_clock_in_at" => "2026-12-16T08:30:00+10:00")

    get "/api/v1/employee/clock", headers: phone_headers
    expect(response.parsed_body.dig("schedule_window", "next_shift")).to include("early_clock_in_minutes" => 30)
  end

  it "returns no hours alerts, category switches or clock rule data to reviewers on Who's working and shift review" do
    shift = open_shift_with_inserted_switch!

    travel_to(guam.local(2026, 12, 15, 10, 0)) do
      get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body.fetch("working").sole
      expect(row).to include("shift_id" => shift.id.to_s, "work_category_name" => "Desk")
      expect(row.keys).not_to include("work_category_id", "allowed_work_categories")
      expect(response.body).not_to include("Phones")

      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("summary")).not_to have_key("hours_alert_count")
      review_row = response.parsed_body.fetch("shifts").find { |item| item["id"] == shift.id.to_s }
      expect(review_row.keys).not_to include("hours_alert", "work_category")

      get "/api/v1/admin/timekeeping_reviews", params: { flag: "hours_alert" }, headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("shifts")).to be_empty

      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      detail = response.parsed_body.fetch("shift")
      expect(detail.keys).not_to include("hours_alert", "work_category")
      expect(detail.fetch("history").pluck("kind")).not_to include("work_category_switch")
      expect(response.body).not_to include("Phones", "Inserted directly")
    end
  end
end
