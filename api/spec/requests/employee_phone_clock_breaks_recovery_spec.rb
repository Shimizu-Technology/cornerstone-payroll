# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee phone clock breaks, exceptions, and manual recovery", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Breaks Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-breaks-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-breaks-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, view_as_allowed: true, clerk_id: "user_breaks_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz", email: "ana.breaks@demo-clock.example", clerk_id: "user_breaks_ana") }
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.breaks@demo-clock.example"
    # Make the portal profile effective before the examples' fixed Guam dates.
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 4))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    # Written for the opt-in mode: rest and lunch offered, relief asked (W-B1).
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(
        company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin,
        expected_id: nil
      )

      group = TimekeepingReviewGroup.create!(
        company: company,
        name: "Breaks Attest Group",
        status: "active",
        created_by_user: admin
      )
      subject = TimekeepingClockSubject.create!(
        company: company,
        employee: employee,
        subject_kind: "employee"
      )
      TimekeepingWorkerAssignment.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        review_group: group,
        version: 1,
        status: "active",
        assigned_by_user: admin,
        assigned_at: Time.find_zone("Pacific/Guam").local(2026, 12, 1).utc
      )
      TimekeepingReviewGroupReviewer.create!(
        company: company,
        review_group: group,
        user: admin,
        status: "active",
        assigned_by_user: admin,
        assigned_at: Time.current
      )
    end
  end

  def auth_headers(extra = {})
    bearer("user_breaks_ana").merge("X-Employee-Link-Id" => link.id.to_s).merge(extra)
  end

  it "lets a 1099 contractor with the employee app clock in from their phone, like an employee" do
    TenantScope.with_company(company.id) do
      employee.update_columns(employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "hourly")
    end
    get "/api/v1/employee/clock", headers: auth_headers
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/employee/clock/in", params: { action_key: "contractor-in" }.to_json,
      headers: auth_headers("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:created), response.body
  end

  it "shares the configured options and records a 35-minute lunch as paid under a 45-minute minimum" do
    BreakPolicyHelpers.policy_settings!(company, rest_break_minutes: 10, minimum_unpaid_meal_minutes: 45)
    get "/api/v1/employee/clock", headers: auth_headers
    expect(response.parsed_body).to include("break_types" => %w[paid_rest unpaid_meal], "rest_break_minutes" => 10,
      "minimum_unpaid_meal_minutes" => 45)
    headers = auth_headers("CONTENT_TYPE" => "application/json")
    post "/api/v1/employee/clock/in", params: { action_key: "configured-in" }.to_json, headers: headers
    expect(response).to have_http_status(:created)
    post "/api/v1/employee/clock/breaks/start", params: { action_key: "disabled", break_type: "on_duty_meal" }.to_json, headers: headers
    expect(response.parsed_body["code"]).to eq("break_type_not_allowed")
    post "/api/v1/employee/clock/breaks/start", params: { action_key: "lunch", break_type: "unpaid_meal" }.to_json, headers: headers
    expect(response.parsed_body.dig("break", "minimum_unpaid_meal_seconds")).to eq(2700)
    travel 35.minutes
    post "/api/v1/employee/clock/breaks/end", params: { action_key: "back", fully_relieved: true }.to_json,
      headers: auth_headers("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("break")).to include("paid" => true, "minimum_unpaid_meal_seconds" => 2700)
  end

  describe "Undo right after starting a break" do
    let(:headers) { auth_headers("CONTENT_TYPE" => "application/json") }

    before do
      post "/api/v1/employee/clock/in", params: { action_key: "undo-in" }.to_json, headers: headers
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/employee/clock/breaks/start", params: { action_key: "undo-lunch", break_type: "unpaid_meal" }.to_json,
        headers: headers
      expect(response).to have_http_status(:created).or have_http_status(:ok)
    end

    it "takes the break back, so it never shows as a break in the shift history" do
      travel 6.seconds
      break_id = TenantScope.with_company(company.id) { TimekeepingBreak.last.id }
      post "/api/v1/employee/clock/breaks/end", params: { action_key: "undo-lunch-back", break_id: break_id.to_s, undo: true }.to_json,
        headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "status" => "working")
      expect(response.parsed_body.dig("break", "status")).to eq("undone")
      expect(response.parsed_body.dig("shift", "breaks")).to eq([])

      TenantScope.with_company(company.id) do
        brk = TimekeepingBreak.find(break_id)
        expect(brk).to have_attributes(status: "undone", duration_seconds: 0, undone_action_key: "undo-lunch-back")
        expect(brk.shift.reload).to have_attributes(status: "working", unpaid_break_seconds: 0, paid_break_seconds: 0)
      end

      get "/api/v1/employee/clock", headers: auth_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      shifts = [ body["active_shift"], *Array(body["recent_shifts"]) ].compact
      expect(shifts).not_to be_empty
      expect(shifts.flat_map { |shift| shift["breaks"] }).to eq([])

      # The same tap again replays; it doesn't end anything.
      post "/api/v1/employee/clock/breaks/end", params: { action_key: "undo-lunch-back", break_id: break_id.to_s, undo: true }.to_json,
        headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      # The replay carries the same marker, so a client whose first answer was lost still says "taken back".
      expect(response.parsed_body).to include("undone" => true)
      expect(response.parsed_body.dig("break", "status")).to eq("undone")
    end

    it "ends the break as usual when a review was recorded on the shift after the break began, as the kiosk does" do
      brk = TenantScope.with_company(company.id) { TimekeepingBreak.last }
      TenantScope.with_company(company.id) do
        Timekeeping::ReviewExceptions.record!(
          company_id: brk.company_id, clock_subject_id: brk.clock_subject_id, employee_id: brk.employee_id, shift_id: brk.shift_id,
          module_switch_id: brk.module_switch_id, exception_type: "long_break_review", authority_kind: "worker_report",
          recorded_at: brk.started_at, work_date: brk.start_work_date, workweek_started_on: brk.workweek_started_on,
          timezone: brk.timezone, reason: "Synthetic review", evidence_summary: "Synthetic evidence", client_action_key: "synthetic-review",
          metadata: { "break_id" => brk.id.to_s }, capture_channel: "phone", actor_user: worker, employee_account_link: link
        )
      end
      travel 5.seconds
      post "/api/v1/employee/clock/breaks/end", params: { action_key: "locked-undo", undo: true }.to_json, headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("undone")
      expect(response.parsed_body.dig("break", "status")).to eq("completed")
    end

    it "ends the break as usual once the undo window has passed" do
      travel 40.seconds
      post "/api/v1/employee/clock/breaks/end", params: { action_key: "late-undo", undo: true }.to_json, headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("undone")
      expect(response.parsed_body.dig("break", "status")).to eq("completed")
    end
  end

  it "applies the same threshold to recovered lunch records and simulated totals" do
    BreakPolicyHelpers.policy_settings!(company, minimum_unpaid_meal_minutes: 45)
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
      post "/api/v1/employee/clock/recoveries", params: {
        action_key: "recovered-lunch", recovery_kind: "outage_shift", recovery_source: "outage", reason: "Network outage prevented clock-in",
        clocked_in_at: "2026-12-05T08:00:00+10:00", clocked_out_at: "2026-12-05T16:00:00+10:00",
        breaks: [ { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:35:00+10:00", fully_relieved: true } ]
      }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["shift"]).to include("worked_seconds" => 28_800, "paid_break_seconds" => 2100)
      expect(response.parsed_body.dig("shift", "breaks", 0, "minimum_unpaid_meal_seconds")).to eq(2700)
    end
  end

  describe "breaks in an overnight shift (paid rest, qualifying unpaid meal, short non-qualifying meal, and on-duty meal)" do
    it "records paid rest, qualifying 30m unpaid meal, and on-duty meal across Guam midnight with accurate worked and break totals" do
      TimekeepingKioskSetting.find_by!(company_id: company.id).update!(break_types: TimekeepingBreak::BREAK_TYPES)
      # Overnight shift in Pacific/Guam: Dec 5 21:00 ChST -> Dec 6 06:00 ChST (9h elapsed = 32,400s)
      # Paid rest: 15m (900s) -> paid, included in worked_seconds
      # Qualifying unpaid meal: 30m (1,800s) -> unpaid, deducted from worked_seconds
      # On-duty meal: 30m (1,800s) -> paid, included in worked_seconds
      # Expected worked_seconds: 32,400 - 1,800 = 30,600 (8h 30m)
      shift_id = nil

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 21:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "ov-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        shift_id = response.parsed_body.dig("shift", "id")
      end

      # Start 15m paid rest
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 22:30:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ov-rest-start", break_type: "paid_rest", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body["status"]).to eq("on_break")
        expect(response.parsed_body.dig("break", "break_type")).to eq("paid_rest")
        expect(response.parsed_body.dig("break", "paid")).to be(true)

        # Idempotent replay preserves exact response without creating a second break
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ov-rest-start", break_type: "paid_rest", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(TimekeepingBreak.where(shift_id: shift_id).count).to eq(1)

        # Cannot clock out while on break
        post "/api/v1/employee/clock/out",
          params: { action_key: "ov-out-while-break", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("shift_on_break")

        # Cannot start another break while already on break
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ov-second-break-conflict", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("already_on_break")
      end

      # End paid rest after 15m
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 22:45:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "ov-rest-end", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("working")
        expect(response.parsed_body.dig("break", "duration_seconds")).to eq(900)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      # Start qualifying 30m unpaid meal spanning midnight (23:45 -> 00:15)
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 23:45:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ov-meal-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 00:15:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "ov-meal-end", shift_id: shift_id, fully_relieved: true }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "duration_seconds")).to eq(1800)
        expect(response.parsed_body.dig("break", "fully_relieved")).to be(true)
        expect(response.parsed_body.dig("break", "paid")).to be(false)
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(true)
        expect(response.parsed_body.dig("break", "start_work_date")).to eq("2026-12-05")
        expect(response.parsed_body.dig("break", "end_work_date")).to eq("2026-12-06")
      end

      # On-duty meal (30m) remains paid compensable work time
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 03:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ov-onduty-start", break_type: "on_duty_meal", shift_id: shift_id, notes: "Solo coverage" }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 03:30:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "ov-onduty-end", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "duration_seconds")).to eq(1800)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(false)
      end

      # Clock out at 06:00 next morning
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 06:00:00")) do
        post "/api/v1/employee/clock/out",
          params: { action_key: "ov-out", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)

        shift = response.parsed_body["shift"]
        expect(shift["crosses_midnight"]).to be(true)
        expect(shift["clock_in_work_date"]).to eq("2026-12-05")
        expect(shift["clock_out_work_date"]).to eq("2026-12-06")
        expect(shift["worked_seconds"]).to eq(30_600)
        expect(shift["paid_break_seconds"]).to eq(2700)
        expect(shift["unpaid_break_seconds"]).to eq(1800)
        expect(shift["break_totals"]).to include(
          "paid_rest_seconds" => 900,
          "on_duty_meal_seconds" => 1800,
          "qualifying_unpaid_meal_seconds" => 1800,
          "qualifying_unpaid_meal_count" => 1
        )
        expect(shift["policy_summary"]).to include(
          "qualifying_unpaid_meal_taken" => true,
          "on_duty_meal_taken" => true
        )
      end
    end

    it "treats an unpaid meal shorter than 30 minutes as non-qualifying paid time" do
      shift_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "sm-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_id = response.parsed_body.dig("shift", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 12:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "sm-meal-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
      end

      # Only 20 minutes -> does NOT qualify as a 30-minute unpaid meal, so remains paid
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 12:20:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "sm-meal-end", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(false)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 14:00:00")) do
        post "/api/v1/employee/clock/out",
          params: { action_key: "sm-out", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        shift = response.parsed_body["shift"]
        expect(shift["worked_seconds"]).to eq(21_600) # full 6h paid
        expect(shift["unpaid_break_seconds"]).to eq(0)
        expect(shift["paid_break_seconds"]).to eq(1200)
        expect(shift.dig("policy_summary", "qualifying_unpaid_meal_taken")).to be(false)
      end
    end
  end

  describe "documented mutual meal waiver and ineligible longer-day waiver" do
    it "records a mutual meal waiver on an eligible <=6h workday and rejects waivers on >6h workdays or without mutual consent" do
      # Eligible 5h30m shift (08:00 -> 13:30)
      shift_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "mw-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 13:30:00")) do
        post "/api/v1/employee/clock/out", params: { action_key: "mw-out", shift_id: shift_id }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)

        # Missing worker consent -> 422
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "mw-no-consent",
            shift_id: shift_id,
            exception_type: "meal_waiver",
            worker_consented: false,
            employer_consented: true,
            reason: "Short workday",
            evidence_summary: "Missing worker consent"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("mutual_consent_required")

        # Worker report with worker-supplied employer_consented flag records evidence
        # but NEVER publishes as effective without authoritative employer attestation.
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "mw-valid",
            shift_id: shift_id,
            exception_type: "meal_waiver",
            worker_consented: true,
            employer_consented: true,
            reason: "5.5h workday, both parties agreed to waive meal",
            evidence_summary: "Mutual written waiver ref #MW-101"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("exception", "authority_kind")).to eq("worker_report")
        expect(response.parsed_body.dig("exception", "worker_consented")).to be(true)
        expect(response.parsed_body.dig("exception", "employer_consented")).to be(false)
        expect(response.parsed_body.dig("exception", "authorization_status")).to eq("pending_employer_attestation")
        expect(response.parsed_body.dig("exception", "effective_eligible")).to be(false)
        expect(response.parsed_body.dig("exception", "metadata", "worker_reported_employer_consent")).to be(true)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(19_800) # work remains recorded and payable
        expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_recorded")).to be(true)
        expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_pending_employer_attestation")).to be(true)
        expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_effective")).to be(false)

        # Unauthorized worker cannot self-attest as employer
        expect do
          TenantScope.with_company(company.id) do
            Timekeeping::PhoneClock.attest_exception!(
              company: company,
              actor: worker,
              shift_id: shift_id,
              exception_type: "meal_waiver",
              action_key: "mw-self-attest",
              reason: "Self attest attempt",
              evidence_summary: "Invalid"
            )
          end
        end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)

        # Authorized employer attestation makes the eligible mutual waiver effective
        attest_result = TenantScope.with_company(company.id) do
          token = Timekeeping::ShiftReview.new.shift_detail_payload(
            company: company, actor: admin, shift_id: shift_id
          ).dig("shift", "source_revision", "revision_token")
          Timekeeping::PhoneClock.attest_exception!(
            company: company,
            actor: admin,
            shift_id: shift_id,
            exception_type: "meal_waiver",
            action_key: "mw-admin-attest",
            reason: "Manager confirmed mutual waiver for 5.5h shift",
            evidence_summary: "Signed mutual waiver form #MW-101",
            expected_revision_token: token
          )
        end
        expect(attest_result.status_code).to eq(201)
        expect(attest_result.payload.dig("exception", "authority_kind")).to eq("employer_attestation")
        expect(attest_result.payload.dig("exception", "employer_consented")).to be(true)
        expect(attest_result.payload.dig("exception", "authorization_status")).to eq("effective")
        expect(attest_result.payload.dig("shift", "policy_summary", "meal_waiver_effective")).to be(true)
      end

      # Ineligible longer day: 6h30m shift on Dec 6 (08:00 -> 14:30)
      long_shift_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "mw-long-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        long_shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 14:30:00")) do
        post "/api/v1/employee/clock/out", params: { action_key: "mw-long-out", shift_id: long_shift_id }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)

        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "mw-long-reject",
            shift_id: long_shift_id,
            exception_type: "meal_waiver",
            worker_consented: true,
            employer_consented: true,
            reason: "Attempted waiver on 6.5h day",
            evidence_summary: "Ref #MW-102"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")
      end
    end
  end

  describe "14-hour split-shift extraordinary-emergency exception including overnight span" do
    it "detects an overnight split shift exceeding 14 hours within 24 hours and requires documented extraordinary emergency" do
      # Shift 1: Dec 5 08:00 -> 12:00 ChST
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "sp-1-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
      end
      shift_1_id = TimekeepingShift.last.id.to_s
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 12:00:00")) do
        post "/api/v1/employee/clock/out", params: { action_key: "sp-1-out", shift_id: shift_1_id }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")

        # Cannot record split-shift exception when only one shift exists
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-single-reject",
            shift_id: shift_1_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Not actually a split shift",
            evidence_summary: "None"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("split_shift_required")
      end

      # Shift 2 (overnight): Dec 5 21:00 -> Dec 6 01:00 ChST (17h span from Dec 5 08:00 -> Dec 6 01:00)
      shift_2_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 21:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "sp-2-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_2_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 01:00:00")) do
        post "/api/v1/employee/clock/out", params: { action_key: "sp-2-out", shift_id: shift_2_id }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)

        policy = response.parsed_body.dig("shift", "policy_summary")
        expect(policy["split_shift_detected"]).to be(true)
        expect(policy["split_shift_exceeds_14_hours"]).to be(true)
        expect(policy["overnight_split_shift"]).to be(true)
        expect(policy["split_shift_span_seconds"]).to eq(17 * 3600)

        # Reject without extraordinary_emergency: true
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-no-emerg",
            shift_id: shift_2_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: false,
            reason: "Routine coverage",
            evidence_summary: "Schedule change"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("extraordinary_emergency_required")

        # Succeed with documented extraordinary emergency
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-emerg-ok",
            shift_id: shift_2_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Typhoon emergency generator restoration",
            evidence_summary: "Incident report #EMG-2026-12"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_recorded")).to be(true)
        expect(response.parsed_body.dig("exception", "metadata", "overnight_split_shift")).to be(true)
        expect(response.parsed_body.dig("exception", "metadata", "split_shift_span_seconds")).to eq(17 * 3600)
      end
    end
  end

  describe "auditable manual recovery (outage shift and missed clock-out)" do
    it "recovers an outage shift with source, actor, reason, breaks, and what changed, and rejects overlapping recovery" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rec-outage-1",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Network outage prevented phone clock-in and clock-out",
            clocked_in_at: "2026-12-05T08:00:00+10:00",
            clocked_out_at: "2026-12-05T16:30:00+10:00",
            breaks: [
              { break_type: "paid_rest", started_at: "2026-12-05T10:00:00+10:00", ended_at: "2026-12-05T10:15:00+10:00" },
              { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00", fully_relieved: true }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")

        expect(response).to have_http_status(:created)
        shift = response.parsed_body["shift"]
        recovery = response.parsed_body["recovery"]
        expect(shift["entry_source"]).to eq("manual_recovery")
        expect(shift["worked_seconds"]).to eq(8 * 3600) # 8h30m elapsed - 30m unpaid meal; 15m paid rest stays paid
        expect(shift["paid_break_seconds"]).to eq(900)
        expect(shift["unpaid_break_seconds"]).to eq(1800)
        expect(recovery["recovery_source"]).to eq("outage")
        expect(recovery["actor_name"]).to eq("Ana Cruz")
        expect(recovery["reason"]).to eq("Network outage prevented phone clock-in and clock-out")
        expect(recovery.dig("changes_summary", "before")).to be_nil
        expect(recovery.dig("changes_summary", "after", "worked_seconds")).to eq(8 * 3600)

        # Idempotent replay
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rec-outage-1",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Network outage prevented phone clock-in and clock-out",
            clocked_in_at: "2026-12-05T08:00:00+10:00",
            clocked_out_at: "2026-12-05T16:30:00+10:00",
            breaks: [
              { break_type: "paid_rest", started_at: "2026-12-05T10:00:00+10:00", ended_at: "2026-12-05T10:15:00+10:00" },
              { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00", fully_relieved: true }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(TimekeepingShift.count).to eq(1)

        # Overlapping recovery rejected with 409
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rec-overlap-2",
            recovery_kind: "outage_shift",
            recovery_source: "missed_punch",
            reason: "Duplicate entry",
            clocked_in_at: "2026-12-05T14:00:00+10:00",
            clocked_out_at: "2026-12-05T18:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
        expect(TimekeepingShift.count).to eq(1)
      end
    end

    it "recovers a missed clock-out on an active shift and preserves append-only DB guards" do
      shift_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 09:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "mco-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_id = response.parsed_body.dig("shift", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 18:00:00")) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "mco-with-untracked-break",
            recovery_kind: "missed_clock_out",
            recovery_source: "missed_punch",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            reason: "Phone battery died at shift end",
            breaks: [
              { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00", fully_relieved: true }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_recovery_parameters")
        expect(TimekeepingShift.find(shift_id).status).to eq("working")
        expect(TimekeepingRecoveryEvent.count).to eq(0)

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "mco-recover",
            recovery_kind: "missed_clock_out",
            recovery_source: "missed_punch",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            reason: "Phone battery died at shift end"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "status")).to eq("completed")
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(8 * 3600)
        expect(response.parsed_body.dig("recovery", "changes_summary", "before", "status")).to eq("working")
        expect(response.parsed_body.dig("recovery", "changes_summary", "after", "status")).to eq("completed")
      end

      # Append-only trigger prevents mutating recovery events or shift entry_source
      recovery_row = TimekeepingRecoveryEvent.sole

      # Reviewers are told the worker entered this stop time, and when (a staff entry is not marked).
      punch = TimekeepingPunch.find_by!(shift_id: shift_id, punch_type: "clock_out")
      review = Timekeeping::ShiftReview.new
      expect(review.send(:worker_entered_stop_recorded_at, punch, [ recovery_row ])).to eq(Time.iso8601("2026-12-05T18:00:00+10:00"))
      staff_punch = punch.dup.tap { |copy| copy.metadata = punch.metadata.merge("staff_assisted" => true) }
      expect(review.send(:worker_entered_stop_recorded_at, staff_punch, [ recovery_row ])).to be_nil

      expect do
        ActiveRecord::Base.connection.execute(
          "UPDATE timekeeping_recovery_events SET reason = 'tampered' WHERE id = #{recovery_row.id}"
        )
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "recovers a missed clock-out while on an active break only with an explicit truthful historical break endpoint" do
      shift_id = nil
      break_id = nil
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "ab-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 12:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "ab-brk-start", break_type: "unpaid_meal", shift_id: shift_id, notes: "Lunch before outage" }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        break_id = response.parsed_body.dig("break", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 09:00:00")) do
        # Missing active_break_ended_at -> actionable refusal without mutating evidence
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ab-rec-missing-end",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            reason: "Outage while on lunch"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("active_break_end_required")
        expect(TimekeepingShift.find(shift_id).status).to eq("on_break")
        expect(TimekeepingBreak.find(break_id).status).to eq("active")

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ab-rec-missing-id",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            active_break_ended_at: "2026-12-05T12:35:00+10:00",
            reason: "Outage while on lunch"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("break_mismatch")
        expect(TimekeepingBreak.find(break_id).status).to eq("active")

        # Break end after shift clock-out -> actionable refusal without mutating evidence
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ab-rec-bad-end",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            active_break_id: break_id,
            active_break_ended_at: "2026-12-05T17:15:00+10:00",
            active_break_fully_relieved: true,
            reason: "Inconsistent break end"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("invalid_break_time")
        expect(TimekeepingShift.find(shift_id).status).to eq("on_break")

        # Valid explicit historical break endpoint -> atomically closes break and shift
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ab-rec-valid",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T17:00:00+10:00",
            active_break_id: break_id,
            active_break_ended_at: "2026-12-05T12:35:00+10:00",
            active_break_fully_relieved: true,
            reason: "Outage prevented ending lunch and clocking out"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        shift = response.parsed_body["shift"]
        expect(shift["status"]).to eq("completed")
        expect(shift["worked_seconds"]).to eq(9 * 3600 - 35 * 60) # 9h - 35m qualifying unpaid meal
        expect(shift["unpaid_break_seconds"]).to eq(35 * 60)
        expect(response.parsed_body.dig("recovery", "changes_summary", "before", "status")).to eq("on_break")
        expect(response.parsed_body.dig("recovery", "changes_summary", "after", "closed_active_break", "id")).to eq(break_id)
        expect(response.parsed_body.dig("recovery", "changes_summary", "after", "closed_active_break", "qualifying_unpaid_meal")).to be(true)

        # Retained original break start facts
        brk = TimekeepingBreak.find(break_id)
        expect(brk.start_action_key).to eq("ab-brk-start")
        expect(brk.notes).to eq("Lunch before outage")
        expect(brk.capture_channel).to eq("phone")
      end
    end
  end

  describe "qualifying unpaid meal unrounded 30-minute boundary and relief facts" do
    it "treats 29:59.5, interrupted, and unknown-relief unpaid meals as compensable on both live and recovered paths" do
      # Live path: 29:59.5 unpaid meal with fully_relieved: true must stay PAID (unrounded < 1800s)
      shift_id = nil
      start_at = Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")
      travel_to(start_at) do
        post "/api/v1/employee/clock/in", params: { action_key: "um-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_id = response.parsed_body.dig("shift", "id")
      end

      meal_start = Time.find_zone("Pacific/Guam").parse("2026-12-05 11:00:00")
      travel_to(meal_start) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "um-29595-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
      end

      travel_to(meal_start + 1799.5) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "um-29595-end", shift_id: shift_id, fully_relieved: true }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "duration_seconds")).to eq(1799)
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(false)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      # 35-minute unpaid meal interrupted (fully_relieved: false) -> paid
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 13:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "um-int-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 13:35:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "um-int-end", shift_id: shift_id, interrupted: true }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "fully_relieved")).to be(false)
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(false)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      # 35-minute unpaid meal with unknown relief (omitted) -> paid
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 15:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "um-unk-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 15:35:00")) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "um-unk-end", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "fully_relieved")).to be_nil
        expect(response.parsed_body.dig("break", "qualifying_unpaid_meal")).to be(false)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      # Recovered shift with 29:59.5 meal and exact 30:00.0 relieved meal
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 12:00:00")) do
        post "/api/v1/employee/clock/out", params: { action_key: "um-out", shift_id: shift_id }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "um-rec-meals",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Recovered shift with boundary meals",
            clocked_in_at: "2026-12-04T08:00:00+10:00",
            clocked_out_at: "2026-12-04T16:00:00+10:00",
            breaks: [
              { break_type: "unpaid_meal", started_at: "2026-12-04T10:00:00.000000+10:00", ended_at: "2026-12-04T10:29:59.500000+10:00", fully_relieved: true },
              { break_type: "unpaid_meal", started_at: "2026-12-04T13:00:00.000000+10:00", ended_at: "2026-12-04T13:30:00.000000+10:00", fully_relieved: true }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        shift = response.parsed_body["shift"]
        expect(shift["unpaid_break_seconds"]).to eq(1800) # only the exact 30:00 meal deducted
        expect(shift["paid_break_seconds"]).to eq(1799)   # 29:59.5 stays paid
        expect(shift["worked_seconds"]).to eq(8 * 3600 - 1800)
      end
    end
  end

  describe "Guam workday midnight splitting and waiver re-evaluation" do
    it "splits overnight shift 22:00-02:00 across midnight so 08:00-13:00 on day 2 counts 7h and rejects waiver, and re-evaluates prior attested waivers when new work pushes the day over 6h" do
      # Day 1 22:00 -> Day 2 02:00 (2h on Day 1, 2h on Day 2)
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 14:00:00")) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "gd-ov-shift",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Overnight shift",
            clocked_in_at: "2026-12-04T22:00:00+10:00",
            clocked_out_at: "2026-12-05T02:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)

        # Day 2 08:00 -> 13:00 (5h on Day 2; combined Day 2 = 2h + 5h = 7h = 25,200s)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "gd-day2-shift",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Day 2 morning shift",
            clocked_in_at: "2026-12-05T08:00:00+10:00",
            clocked_out_at: "2026-12-05T13:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        day2_shift_id = response.parsed_body.dig("shift", "id")
        expect(response.parsed_body.dig("shift", "policy_summary", "workday_worked_seconds")).to eq(7 * 3600)
        expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_eligible")).to be(false)

        # Writer rejects meal waiver on Day 2 with exact 7h (25,200s) workday total
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "gd-day2-waiver-reject",
            shift_id: day2_shift_id,
            exception_type: "meal_waiver",
            worker_consented: true,
            reason: "Attempted waiver on Day 2",
            evidence_summary: "Ref #GD-1"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")
        expect(response.parsed_body["workday_worked_seconds"]).to eq(7 * 3600)

        # GET /employee/clock reports the exact same 7h Day 2 total
        get "/api/v1/employee/clock", headers: auth_headers
        expect(response).to have_http_status(:ok)
        read_day2 = response.parsed_body["recent_shifts"].find { |row| row["id"] == day2_shift_id }
        expect(read_day2.dig("policy_summary", "workday_worked_seconds")).to eq(7 * 3600)

        # Re-evaluation test: Day 3 starts with a 5h shift (eligible & attested), then a 2h shift is added
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "gd-day3-shift-1",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Day 3 morning",
            clocked_in_at: "2026-12-06T06:00:00+10:00",
            clocked_out_at: "2026-12-06T11:00:00+10:00",
            exceptions: [
              {
                exception_type: "meal_waiver",
                worker_consented: true,
                reason: "5h day waiver",
                evidence_summary: "Waiver #D3"
              }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        day3_shift_id = response.parsed_body.dig("shift", "id")
        # Shared exception builder populated workday metadata in manual recovery
        expect(response.parsed_body.dig("shift", "exceptions", 0, "metadata", "workday_worked_seconds_at_capture")).to eq(5 * 3600)

        # Employer attests -> becomes effective
        TenantScope.with_company(company.id) do
          token = Timekeeping::ShiftReview.new.shift_detail_payload(
            company: company, actor: admin, shift_id: day3_shift_id
          ).dig("shift", "source_revision", "revision_token")
          attest = Timekeeping::PhoneClock.attest_exception!(
            company: company,
            actor: admin,
            shift_id: day3_shift_id,
            exception_type: "meal_waiver",
            action_key: "gd-day3-attest",
            reason: "Approved 5h waiver",
            evidence_summary: "Signed #D3",
            expected_revision_token: token
          )
          expect(attest.payload.dig("shift", "policy_summary", "meal_waiver_effective")).to be(true)
        end

        # Adding 2h more on Day 3 (11:30 -> 13:30) pushes Day 3 to 7h -> prior attested waiver re-evaluates to ineligible
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "gd-day3-shift-2",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Extra afternoon work",
            clocked_in_at: "2026-12-06T11:30:00+10:00",
            clocked_out_at: "2026-12-06T13:30:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)

        get "/api/v1/employee/clock", headers: auth_headers
        re_evaluated = response.parsed_body["recent_shifts"].find { |row| row["id"] == day3_shift_id }
        expect(re_evaluated.dig("policy_summary", "workday_worked_seconds")).to eq(7 * 3600)
        expect(re_evaluated.dig("policy_summary", "meal_waiver_eligible")).to be(false)
        expect(re_evaluated.dig("policy_summary", "meal_waiver_effective")).to be(false)
        expect(re_evaluated["exceptions"].all? { |exc| exc["authorization_status"] == "ineligible" }).to be(true)
      end
    end
  end

  describe "extraordinary emergency split-shift isolation and disjoint derived recovery keys" do
    it "rejects split-shift emergency for <=14h spans, requires employer approval, and prevents a newly recovered unrelated shift from inheriting an earlier approval" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        # Shift A: 06:00 -> 10:00, Shift B: 12:00 -> 16:00 (10h span <= 14h)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-iso-a",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Shift A",
            clocked_in_at: "2026-12-05T06:00:00+10:00",
            clocked_out_at: "2026-12-05T10:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-iso-b",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Shift B (10h span)",
            clocked_in_at: "2026-12-05T12:00:00+10:00",
            clocked_out_at: "2026-12-05T16:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_b_id = response.parsed_body.dig("shift", "id")

        # <= 14h split span cannot record split_shift_emergency
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-under-14h",
            shift_id: shift_b_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Not over 14h",
            evidence_summary: "Ref"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("split_shift_required")

        # Shift C: 19:00 -> 22:00 (16h span with Shift A > 14h)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-iso-c",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Shift C (16h span with A)",
            clocked_in_at: "2026-12-05T19:00:00+10:00",
            clocked_out_at: "2026-12-05T22:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        shift_c_id = response.parsed_body.dig("shift", "id")

        # Worker report records evidence, NOT approval
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-c-worker-report",
            shift_id: shift_c_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Power outage emergency",
            evidence_summary: "Incident #55"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_recorded")).to be(true)
        expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_approved")).to be(false)
        expect(response.parsed_body.dig("exception", "authorization_status")).to eq("pending_employer_approval")

        # Employer approves the specific (A, C) span
        TenantScope.with_company(company.id) do
          token = Timekeeping::ShiftReview.new.shift_detail_payload(
            company: company, actor: admin, shift_id: shift_c_id
          ).dig("shift", "source_revision", "revision_token")
          attest = Timekeeping::PhoneClock.attest_exception!(
            company: company,
            actor: admin,
            shift_id: shift_c_id,
            exception_type: "split_shift_emergency",
            action_key: "sp-c-admin-approve",
            reason: "Confirmed power emergency",
            evidence_summary: "Incident #55 signed",
            expected_revision_token: token
          )
          expect(attest.payload.dig("shift", "policy_summary", "split_shift_emergency_approved")).to be(true)
        end

        # Introduce a new unrelated recovered shift D at 04:00 -> 05:00 (18h span with C)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-iso-d",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "New unrelated early shift D",
            clocked_in_at: "2026-12-05T04:00:00+10:00",
            clocked_out_at: "2026-12-05T05:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)

        # Neither D nor C inherits (A, C)'s approval for the new (D, C) >14h span
        get "/api/v1/employee/clock", headers: auth_headers
        shift_c_after = response.parsed_body["recent_shifts"].find { |row| row["id"] == shift_c_id }
        expect(shift_c_after.dig("policy_summary", "split_shift_emergency_approved")).to be(false)
        expect(shift_c_after.dig("policy_summary", "split_shift_emergency_effective")).to be(false)
      end
    end

    it "prevents derived manual-recovery keys from colliding with valid user action keys and enforces DB break immutability and containment" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        # Manual recovery with action_key = "rec1"
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rec1",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Outage shift",
            clocked_in_at: "2026-12-05T08:00:00+10:00",
            clocked_out_at: "2026-12-05T12:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)

        # Unrelated user clock_in with action_key = "rec1:in" must NOT collide!
        post "/api/v1/employee/clock/in",
          params: { action_key: "rec1:in" }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        shift_id = response.parsed_body.dig("shift", "id")

        # Start a break to verify DB immutability of notes/metadata and shift transition guard
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "rec1:bs0", break_type: "paid_rest", shift_id: shift_id, notes: "Original note" }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        break_id = response.parsed_body.dig("break", "id")

        # DB trigger rejects mutating notes on an active break
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(
              "UPDATE timekeeping_breaks SET notes = 'Tampered note' WHERE id = #{break_id.to_i}"
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /notes, and metadata are immutable/)

        # DB trigger rejects mutating metadata on an active break
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(
              "UPDATE timekeeping_breaks SET metadata = '{\"tampered\":true}'::jsonb WHERE id = #{break_id.to_i}"
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /notes, and metadata are immutable/)

        # DB trigger rejects transitioning shift to working while break is still active
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(
              "UPDATE timekeeping_shifts SET status = 'working' WHERE id = #{shift_id.to_i}"
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /while a break is still active/)
      end
    end

    it "targets meal waivers to specific Guam workdays on overnight shifts, reflects same-date attested evidence, and recomputes on new recovery" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 18:00:00")) do
        # Overnight shift: Dec 5 18:30 -> Dec 6 07:00 ChST
        # Dec 5 side: 5.5h (eligible <= 6h)
        # Dec 6 side: 7.0h (ineligible > 6h)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ov-wd-shift",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Overnight shift with distinct day durations",
            clocked_in_at: "2026-12-05T18:30:00+10:00",
            clocked_out_at: "2026-12-06T07:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        overnight_id = response.parsed_body.dig("shift", "id")

        # Omitting work_date on an overnight shift requires explicit work_date
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "ov-wd-missing",
            shift_id: overnight_id,
            exception_type: "meal_waiver",
            worker_consented: true,
            reason: "Waiver without date",
            evidence_summary: "Ref"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("work_date_required")
        expect(response.parsed_body["affected_work_dates"]).to eq([ "2026-12-05", "2026-12-06" ])

        # Targeting Dec 6 (7.0h > 6h) is rejected as ineligible
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "ov-wd-dec6-inelig",
            shift_id: overnight_id,
            work_date: "2026-12-06",
            exception_type: "meal_waiver",
            worker_consented: true,
            reason: "Dec 6 side",
            evidence_summary: "Ref"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")

        # Targeting Dec 5 (5.5h <= 6h) succeeds!
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "ov-wd-dec5-ok",
            shift_id: overnight_id,
            work_date: "2026-12-05",
            exception_type: "meal_waiver",
            worker_consented: true,
            reason: "Dec 5 side is 5.5h",
            evidence_summary: "Worker signed Dec 5 waiver"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("exception", "work_date")).to eq("2026-12-05")
        expect(response.parsed_body.dig("exception", "authorization_status")).to eq("pending_employer_attestation")

        # Employer attests Dec 5 specifically
        TenantScope.with_company(company.id) do
          token = Timekeeping::ShiftReview.new.shift_detail_payload(
            company: company, actor: admin, shift_id: overnight_id
          ).dig("shift", "source_revision", "revision_token")
          attest = Timekeeping::PhoneClock.attest_exception!(
            company: company,
            actor: admin,
            shift_id: overnight_id,
            work_date: "2026-12-05",
            exception_type: "meal_waiver",
            action_key: "ov-wd-dec5-attest",
            reason: "Employer confirmed Dec 5 waiver",
            evidence_summary: "Signed Dec 5",
            expected_revision_token: token
          )
          waivers = attest.payload.dig("shift", "policy_summary", "workday_meal_waivers")
          expect(waivers.dig("2026-12-05", "meal_waiver_eligible")).to be(true)
          expect(waivers.dig("2026-12-05", "effective")).to be(true)
          expect(waivers.dig("2026-12-06", "meal_waiver_eligible")).to be(false)
          expect(waivers.dig("2026-12-06", "effective")).to be(false)
        end

        # Same-date related shift on Dec 5 (17:00 -> 17:30, total Dec 5 = 6.0h <= 6h) reflects Dec 5 attested evidence;
        # Day-2-only shift on Dec 6 (10:00 -> 11:00) must NOT show Dec 5's waiver.
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ov-wd-dec5-rel",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Short 30m shift on Dec 5",
            clocked_in_at: "2026-12-05T17:00:00+10:00",
            clocked_out_at: "2026-12-05T17:30:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        dec5_related_id = response.parsed_body.dig("shift", "id")

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ov-wd-dec6-only",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Shift on Dec 6 only",
            clocked_in_at: "2026-12-06T10:00:00+10:00",
            clocked_out_at: "2026-12-06T11:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        dec6_only_id = response.parsed_body.dig("shift", "id")

        get "/api/v1/employee/clock", headers: auth_headers
        dec5_rel_view = response.parsed_body["recent_shifts"].find { |s| s["id"] == dec5_related_id }
        dec6_only_view = response.parsed_body["recent_shifts"].find { |s| s["id"] == dec6_only_id }
        expect(dec5_rel_view.dig("policy_summary", "meal_waiver_effective")).to be(true)
        expect(dec5_rel_view["exceptions"].map { |e| e["work_date"] }).to all(eq("2026-12-05"))
        expect(dec6_only_view["exceptions"]).to be_empty
        expect(dec6_only_view.dig("policy_summary", "meal_waiver_effective")).to be(false)

        # Recovering 1h more on Dec 5 pushes Dec 5 to 7.0h (> 6h) and recomputes Dec 5 waivers to ineligible!
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "ov-wd-dec5-push-over",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Extra 1h on Dec 5",
            clocked_in_at: "2026-12-05T14:00:00+10:00",
            clocked_out_at: "2026-12-05T15:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)

        get "/api/v1/employee/clock", headers: auth_headers
        overnight_after = response.parsed_body["recent_shifts"].find { |s| s["id"] == overnight_id }
        expect(overnight_after.dig("policy_summary", "workday_meal_waivers", "2026-12-05", "meal_waiver_eligible")).to be(false)
        expect(overnight_after.dig("policy_summary", "workday_meal_waivers", "2026-12-05", "effective")).to be(false)
        expect(overnight_after["exceptions"].map { |e| e["authorization_status"] }).to all(eq("ineligible"))
      end
    end

    it "deduplicates recovery split-shift exceptions after related shift resolution so omitted and explicit IDs do not roll back outage capture" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 08:00:00")) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "dedup-shift-a",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Morning shift",
            clocked_in_at: "2026-12-05T06:00:00+10:00",
            clocked_out_at: "2026-12-05T08:00:00+10:00"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        shift_a_id = response.parsed_body.dig("shift", "id")

        # Submit outage shift B (21:00 -> 22:00, 16h span with A) with BOTH omitted and explicit related_shift_id
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "dedup-shift-b",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Evening shift with duplicate pair exception specs",
            clocked_in_at: "2026-12-05T21:00:00+10:00",
            clocked_out_at: "2026-12-05T22:00:00+10:00",
            exceptions: [
              {
                exception_type: "split_shift_emergency",
                extraordinary_emergency: true,
                reason: "Emergency (implicit pair)",
                evidence_summary: "Incident #88"
              },
              {
                exception_type: "split_shift_emergency",
                related_shift_id: shift_a_id,
                extraordinary_emergency: true,
                reason: "Emergency (explicit pair)",
                evidence_summary: "Incident #88"
              }
            ]
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "exceptions").length).to eq(1)
        expect(response.parsed_body.dig("recovery", "changes_summary", "after", "exception_count")).to eq(1)
      end
    end

    it "rejects unrecognized break relief strings like 'unknown' without recording or deducting, and enforces exact active_break_id on missed_clock_out recovery" do
      shift_id = nil
      first_break_id = nil
      second_break_id = nil

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 08:00:00")) do
        post "/api/v1/employee/clock/in", params: { action_key: "rel-in" }.to_json, headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        shift_id = response.parsed_body.dig("shift", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 11:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "rel-brk-1-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        first_break_id = response.parsed_body.dig("break", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 11:35:00")) do
        # Unrecognized string "unknown" MUST be rejected with 422, NEVER cast to true!
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "rel-brk-1-unknown", shift_id: shift_id, break_id: first_break_id, fully_relieved: "unknown" }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_break_relief")
        expect(TimekeepingBreak.find(first_break_id).status).to eq("active")

        # Properly end break 1 (with nil relief -> compensable)
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "rel-brk-1-end", shift_id: shift_id, break_id: first_break_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "paid")).to be(true)
      end

      # Start break 2 on the same shift
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 13:00:00")) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "rel-brk-2-start", break_type: "unpaid_meal", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:created)
        second_break_id = response.parsed_body.dig("break", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 15:00:00")) do
        # Stale missed_clock_out submission referencing replaced first_break_id MUST be rejected with 409 break_mismatch
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rel-rec-stale-brk",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T14:30:00+10:00",
            active_break_id: first_break_id,
            active_break_ended_at: "2026-12-05T13:35:00+10:00",
            active_break_fully_relieved: true,
            reason: "Stale break submission"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("break_mismatch")
        expect(TimekeepingBreak.find(second_break_id).status).to eq("active")

        # Matching second_break_id closes break 2 and shift atomically
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "rel-rec-exact-brk",
            recovery_kind: "missed_clock_out",
            recovery_source: "outage",
            shift_id: shift_id,
            clocked_out_at: "2026-12-05T14:30:00+10:00",
            active_break_id: second_break_id,
            active_break_ended_at: "2026-12-05T13:35:00+10:00",
            active_break_fully_relieved: true,
            reason: "Exact active break recovery"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(TimekeepingBreak.find(second_break_id).status).to eq("completed")
        expect(TimekeepingShift.find(shift_id).status).to eq("completed")
      end
    end
  end

  # #1324: a recovered whole shift names its site and work category from the
  # worker's assignment, and keeps the recovered break pay rules.
  describe "structured site and work category on recovered shifts" do
    let(:other_company) do
      create(:company, organization: create(:organization), name: "Other Recovery Co", payroll_environment: "live",
        demo: true, subdomain_slug: "other-recovery-demo",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-recovery-demo" })
    end
    let(:catalog) do
      TenantScope.with_company(company.id) do
        {
          hangar: TimekeepingSite.create!(company: company, name: "Main Hangar", timezone: "Pacific/Guam", status: "active", created_by_user: admin),
          ramp: TimekeepingSite.create!(company: company, name: "North Ramp", timezone: "Pacific/Guam", status: "active", created_by_user: admin),
          flight: TimekeepingWorkCategory.create!(company: company, name: "Flight Hours", status: "active", created_by_user: admin),
          admin_duties: TimekeepingWorkCategory.create!(company: company, name: "Admin Duties", status: "active", created_by_user: admin)
        }
      end
    end

    before do
      catalog
      TenantScope.with_company(company.id) do
        assignment = TimekeepingWorkerAssignment.find_by!(company_id: company.id, employee_id: employee.id)
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: catalog[:hangar], is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: catalog[:flight])
      end
    end

    def recover(key, **extra)
      post "/api/v1/employee/clock/recoveries",
        params: {
          action_key: key, recovery_kind: "outage_shift", recovery_source: "outage",
          reason: "Network outage prevented phone clock-in and clock-out",
          clocked_in_at: "2026-12-05T08:00:00+10:00", clocked_out_at: "2026-12-05T16:30:00+10:00",
          breaks: [
            { break_type: "paid_rest", started_at: "2026-12-05T10:00:00+10:00", ended_at: "2026-12-05T10:15:00+10:00" },
            { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00", fully_relieved: true },
            { break_type: "unpaid_meal", started_at: "2026-12-05T14:00:00+10:00", ended_at: "2026-12-05T14:20:00+10:00", fully_relieved: true }
          ],
          **extra
        }.to_json,
        headers: auth_headers("CONTENT_TYPE" => "application/json")
    end

    it "records the assigned site and category with the recovered shift, and pays its short meal" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        recover("rec-choice-1", site_id: catalog[:hangar].id.to_s, work_category_id: catalog[:flight].id.to_s)

        expect(response).to have_http_status(:created), response.body
        shift = response.parsed_body["shift"]
        expect(shift["work_choice"]).to include("site_id" => catalog[:hangar].id.to_s, "work_category_name" => "Flight Hours")
        # 8h30m elapsed; only the fully relieved 30-minute meal is unpaid.
        expect(shift["unpaid_break_seconds"]).to eq(1800)
        expect(shift["paid_break_seconds"]).to eq(900 + 1200)
        expect(shift["worked_seconds"]).to eq(8 * 3600)
        expect(response.parsed_body.dig("recovery", "changes_summary", "after", "work_category_id")).to eq(catalog[:flight].id.to_s)
        choice = TenantScope.with_company(company.id) { TimekeepingWorkChoiceRecord.find_by!(shift_id: shift["id"].to_i) }
        expect(choice).to have_attributes(capture_channel: "manual_recovery", actor_user_id: worker.id,
          employee_account_link_id: link.id)

        recover("rec-choice-1", site_id: catalog[:hangar].id.to_s, work_category_id: catalog[:flight].id.to_s)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        recover("rec-choice-1")
        expect(response).to have_http_status(:conflict)
      end
    end

    it "checks a recovered shift's choice against the assignment in force when it began" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        # Reassigned to Admin Duties after the Dec 5 shift being recovered.
        TenantScope.with_company(company.id) do
          group = TimekeepingWorkerAssignment.find_by!(company_id: company.id, employee_id: employee.id).review_group_id
          Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee.id,
            params: { review_group_id: group, site_ids: [ catalog[:hangar].id ], primary_site_id: catalog[:hangar].id,
                      work_category_ids: [ catalog[:admin_duties].id ] },
            authorize: ->(_locked) { admin })
        end
        recover("rec-now-category", site_id: catalog[:hangar].id, work_category_id: catalog[:admin_duties].id)
        expect(response.parsed_body["code"]).to eq("work_category_not_assigned")

        recover("rec-then-category", site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "work_choice")).to include("work_category_name" => "Flight Hours",
          "assignment_version" => 1)

        # GET /api/v1/employee/clock exposes both v2 (active) and v1 (historical) effective windows with no pay rates.
        get "/api/v1/employee/clock", headers: auth_headers
        expect(response).to have_http_status(:ok), response.body
        history = response.parsed_body.dig("work_choices", "history")
        expect(history.map { |snap| snap["assignment_version"] }).to eq([ 2, 1 ])
        expect(history[0]["effective_to"]).to be_nil
        expect(history[0]["allowed_work_categories"].map { |c| c["name"] }).to eq([ "Admin Duties" ])
        expect(history[1]["effective_to"]).to eq(history[0]["effective_from"])
        expect(history[1]["allowed_work_categories"].map { |c| c["name"] }).to eq([ "Flight Hours" ])
      end
    end

    it "refuses an unassigned or other company's site or category, and a choice on a missed clock-out" do
      other_category = TenantScope.with_company(other_company.id) do
        TimekeepingWorkCategory.create!(company: other_company, name: "Flight Hours", status: "active", created_by_user: admin)
      end
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 10:00:00")) do
        recover("rec-bad-category", site_id: catalog[:hangar].id, work_category_id: catalog[:admin_duties].id)
        expect(response.parsed_body["code"]).to eq("work_category_not_assigned")
        recover("rec-bad-site", site_id: catalog[:ramp].id, work_category_id: catalog[:flight].id)
        expect(response.parsed_body["code"]).to eq("site_not_assigned")
        recover("rec-other-company", site_id: catalog[:hangar].id, work_category_id: other_category.id)
        expect(response.parsed_body["code"]).to eq("work_category_not_assigned")
        recover("rec-half", work_category_id: catalog[:flight].id)
        expect(response.parsed_body["code"]).to eq("incomplete_work_choice")

        post "/api/v1/employee/clock/recoveries",
          params: { action_key: "rec-mco-choice", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
            shift_id: "1", clocked_out_at: "2026-12-05T17:00:00+10:00", reason: "Battery died",
            site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response.parsed_body["code"]).to eq("invalid_recovery_parameters")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }).to eq(0)
      end
    end
  end
end
