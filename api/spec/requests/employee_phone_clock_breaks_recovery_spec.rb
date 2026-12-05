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
    example.run
  ensure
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
      ModuleSwitch.turn_on_for_demo!(
        company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin,
        expected_id: nil
      )
    end
  end

  def auth_headers(extra = {})
    bearer("user_breaks_ana").merge("X-Employee-Link-Id" => link.id.to_s).merge(extra)
  end

  describe "breaks in an overnight shift (paid rest, qualifying unpaid meal, short non-qualifying meal, and on-duty meal)" do
    it "records paid rest, qualifying 30m unpaid meal, and on-duty meal across Guam midnight with accurate worked and break totals" do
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
          params: { action_key: "ov-meal-end", shift_id: shift_id }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "duration_seconds")).to eq(1800)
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

        # Missing employer consent -> 422
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "mw-no-consent",
            shift_id: shift_id,
            exception_type: "meal_waiver",
            worker_consented: true,
            employer_consented: false,
            reason: "Short workday",
            evidence_summary: "Worker only"
          }.to_json,
          headers: auth_headers("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("mutual_consent_required")

        # Valid mutual waiver -> 201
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
        expect(response.parsed_body.dig("exception", "effective_eligible")).to be(true)
        expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_effective")).to be(true)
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
              { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00" }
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
              { break_type: "unpaid_meal", started_at: "2026-12-05T12:00:00+10:00", ended_at: "2026-12-05T12:30:00+10:00" }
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
      expect do
        ActiveRecord::Base.connection.execute(
          "UPDATE timekeeping_recovery_events SET reason = 'tampered' WHERE id = #{recovery_row.id}"
        )
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end
  end
end
