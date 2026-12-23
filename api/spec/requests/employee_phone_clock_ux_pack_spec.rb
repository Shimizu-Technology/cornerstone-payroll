# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee phone clock UX pack: end break & clock out, logged completed work", type: :request do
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
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def auth_headers(extra = {})
    bearer("user_breaks_ana").merge("X-Employee-Link-Id" => link.id.to_s).merge(extra)
  end

  let(:guam) { Time.find_zone("Pacific/Guam") }

  def json_headers
    auth_headers("CONTENT_TYPE" => "application/json")
  end

  def post_json(path, params)
    post path, params: params.to_json, headers: json_headers
  end

  def in_tenant(&)
    TenantScope.with_company(company.id, &)
  end

  describe "End break & clock out" do
    it "ends a qualifying lunch at the clock-out time and closes the shift in one request, replaying safely" do
      shift_id = break_id = nil
      travel_to(guam.parse("2026-12-06 08:00:00")) do
        post_json("/api/v1/employee/clock/in", { action_key: "ux-in" })
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.parse("2026-12-06 12:00:00")) do
        post_json("/api/v1/employee/clock/breaks/start", { action_key: "ux-lunch", break_type: "unpaid_meal" })
        break_id = response.parsed_body.dig("break", "id")
      end

      travel_to(guam.parse("2026-12-06 12:45:00")) do
        # Without the flag a clock-out on break is still refused.
        post_json("/api/v1/employee/clock/out", { action_key: "ux-out-plain" })
        expect(response.parsed_body["code"]).to eq("shift_on_break")

        params = { action_key: "ux-out", shift_id: shift_id, end_active_break: true, break_id: break_id, fully_relieved: true }
        post_json("/api/v1/employee/clock/out", params)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        expect(body["status"]).to eq("completed")
        expect(body["break"]).to include("id" => break_id, "status" => "completed", "paid" => false, "fully_relieved" => true,
          "duration_seconds" => 2700)
        expect(body.dig("shift", "clocked_out_at")).to start_with("2026-12-06T12:45:00")
        # 4h45m elapsed less the 45-minute qualifying lunch.
        expect(body.dig("shift", "worked_seconds")).to eq(4 * 3600)

        post_json("/api/v1/employee/clock/out", params)
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      end

      in_tenant do
        brk = TimekeepingBreak.find(break_id)
        expect(brk.end_capture_channel).to eq("phone")
        expect(brk.ended_at).to eq(TimekeepingShift.find(shift_id).clocked_out_at)
        expect(TimekeepingPunch.where(shift_id: shift_id, punch_type: "clock_out").count).to eq(1)
        log = AuditLog.where(record_type: "TimekeepingShift", record_id: shift_id, action: "timekeeping_phone_clock#clock_out").last
        expect(log.metadata).to include("ended_break_id" => brk.id, "ended_break_paid" => false)
      end
    end

    it "keeps a lunch without the relief answer paid, refuses a stale break and break details without the flag" do
      break_id = nil
      travel_to(guam.parse("2026-12-06 08:00:00")) { post_json("/api/v1/employee/clock/in", { action_key: "ux2-in" }) }
      travel_to(guam.parse("2026-12-06 12:00:00")) do
        post_json("/api/v1/employee/clock/breaks/start", { action_key: "ux2-lunch", break_type: "unpaid_meal" })
        break_id = response.parsed_body.dig("break", "id")
      end
      travel_to(guam.parse("2026-12-06 12:40:00")) do
        post_json("/api/v1/employee/clock/out", { action_key: "ux2-bad", fully_relieved: true })
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_parameters")

        post_json("/api/v1/employee/clock/out", { action_key: "ux2-stale", end_active_break: true, break_id: (break_id.to_i + 999).to_s })
        expect(response.parsed_body["code"]).to eq("break_mismatch")
        in_tenant { expect(TimekeepingBreak.find(break_id)).to be_active }

        post_json("/api/v1/employee/clock/out", { action_key: "ux2-out", end_active_break: true, break_id: break_id })
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["break"]).to include("paid" => true)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(4 * 3600 + 40 * 60)
      end
    end

    it "simply clocks out when the break already ended elsewhere" do
      travel_to(guam.parse("2026-12-06 08:00:00")) { post_json("/api/v1/employee/clock/in", { action_key: "ux3-in" }) }
      travel_to(guam.parse("2026-12-06 10:00:00")) do
        post_json("/api/v1/employee/clock/out", { action_key: "ux3-out", end_active_break: true })
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).not_to have_key("break")
      end
    end

    it "refuses a named break that already ended, and still replays a real End break & clock out" do
      shift_id = break_id = nil
      travel_to(guam.parse("2026-12-06 08:00:00")) do
        post_json("/api/v1/employee/clock/in", { action_key: "ux4-in" })
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.parse("2026-12-06 10:00:00")) do
        post_json("/api/v1/employee/clock/breaks/start", { action_key: "ux4-rest", break_type: "paid_rest" })
        break_id = response.parsed_body.dig("break", "id")
      end
      travel_to(guam.parse("2026-12-06 10:10:00")) do
        post_json("/api/v1/employee/clock/breaks/end", { action_key: "ux4-back" })
        expect(response).to have_http_status(:ok), response.body
      end

      travel_to(guam.parse("2026-12-06 11:00:00")) do
        post_json("/api/v1/employee/clock/out", { action_key: "ux4-stale", end_active_break: true, break_id: break_id })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "not_on_break", "error" => "You are not currently on a break.")
        expect(response.parsed_body.dig("active_shift", "id")).to eq(shift_id)
        in_tenant { expect(TimekeepingShift.find(shift_id)).to have_attributes(status: "working", clocked_out_at: nil) }
      end

      lunch_id = nil
      travel_to(guam.parse("2026-12-06 12:00:00")) do
        post_json("/api/v1/employee/clock/breaks/start", { action_key: "ux4-lunch", break_type: "unpaid_meal" })
        lunch_id = response.parsed_body.dig("break", "id")
      end
      params = { action_key: "ux4-out", end_active_break: true, break_id: lunch_id, fully_relieved: true }
      travel_to(guam.parse("2026-12-06 12:40:00")) do
        post_json("/api/v1/employee/clock/out", params)
        expect(response).to have_http_status(:ok), response.body
      end
      # A retry after the break and the shift have both closed replays the saved result.
      travel_to(guam.parse("2026-12-06 12:45:00")) do
        post_json("/api/v1/employee/clock/out", params)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body.dig("break", "id")).to eq(lunch_id)
      end
    end
  end

  describe "Log completed work" do
    it "records a finished shift for review with no incident source, never auto-approved" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-1", recovery_kind: "completed_work", reason: "",
          clocked_in_at: "2026-12-06T13:00:00+10:00", clocked_out_at: "2026-12-06T15:30:00+10:00",
          breaks: [ { break_type: "paid_rest", started_at: "2026-12-06T14:00:00+10:00", ended_at: "2026-12-06T14:10:00+10:00" } ]
        })
        expect(response).to have_http_status(:created), response.body
        body = response.parsed_body
        expect(body["recovery"]).to include("recovery_kind" => "outage_shift", "recovery_source" => "missed_punch",
          "entry_kind" => "completed_work", "reason" => Timekeeping::PhoneClock::COMPLETED_WORK_DEFAULT_REASON)
        expect(body.dig("recovery", "changes_summary", "summary")).to eq("Logged completed work")
        expect(body.dig("shift", "worked_seconds")).to eq(9000)
        expect(body.dig("shift", "entry_source")).to eq("manual_recovery")

        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-1", recovery_kind: "completed_work", reason: "",
          clocked_in_at: "2026-12-06T13:00:00+10:00", clocked_out_at: "2026-12-06T15:30:00+10:00",
          breaks: [ { break_type: "paid_rest", started_at: "2026-12-06T14:00:00+10:00", ended_at: "2026-12-06T14:10:00+10:00" } ]
        })
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        shift_id = body.dig("shift", "id")
        in_tenant do
          expect(TimekeepingShiftReviewDecision.where(shift_id: shift_id).count).to eq(0)
          event = TimekeepingRecoveryEvent.find_by!(shift_id: shift_id)
          expect(event.changes_summary).to include("entry_kind" => "completed_work")
          expect(TimekeepingPunch.where(shift_id: shift_id).pluck(:metadata)).to all(include("entry_kind" => "completed_work"))
        end

        get "/api/v1/employee/clock", headers: auth_headers
        recent = response.parsed_body["recent_shifts"].find { |row| row["id"] == shift_id }
        expect(recent.dig("recoveries", 0, "entry_kind")).to eq("completed_work")
      end
    end

    it "refuses an end equal to the start without writing anything" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-zero", recovery_kind: "completed_work",
          clocked_in_at: "2026-12-06T09:00:00+10:00", clocked_out_at: "2026-12-06T09:00:00+10:00"
        })
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_recovery_interval")
      end
      in_tenant do
        expect(TimekeepingShift.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingRecoveryEvent.where(company_id: company.id).count).to eq(0)
      end
    end

    it "keeps a short note, refuses an incident source, overlaps, future ends and locked periods" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-src", recovery_kind: "completed_work", recovery_source: "outage", reason: "Lesson",
          clocked_in_at: "2026-12-06T08:00:00+10:00", clocked_out_at: "2026-12-06T09:00:00+10:00"
        })
        expect(response.parsed_body["code"]).to eq("invalid_recovery_source")

        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-ok", recovery_kind: "completed_work", reason: "  Discovery flight, N123AB  ",
          clocked_in_at: "2026-12-06T08:00:00+10:00", clocked_out_at: "2026-12-06T09:00:00+10:00"
        })
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("recovery", "reason")).to eq("Discovery flight, N123AB")

        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-overlap", recovery_kind: "completed_work",
          clocked_in_at: "2026-12-06T08:30:00+10:00", clocked_out_at: "2026-12-06T10:00:00+10:00"
        })
        expect(response.parsed_body["code"]).to eq("overlapping_shift")

        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-future", recovery_kind: "completed_work",
          clocked_in_at: "2026-12-06T17:00:00+10:00", clocked_out_at: "2026-12-06T19:00:00+10:00"
        })
        expect(response.parsed_body["code"]).to eq("future_recovery_time")
      end

      in_tenant do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 5), ends_on: Date.new(2026, 12, 5), status: "locked",
          lock_reason: "Reviewed", locked_by_user: admin, locked_at: Time.current, action_key: "ap3-lock-dec-5", request_fingerprint: "e" * 64)
      end
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        post_json("/api/v1/employee/clock/recoveries", {
          action_key: "cw-locked", recovery_kind: "completed_work",
          clocked_in_at: "2026-12-05T08:00:00+10:00", clocked_out_at: "2026-12-05T10:00:00+10:00"
        })
        expect(response.parsed_body["code"]).to eq("period_locked")
      end
      in_tenant { expect(TimekeepingRecoveryEvent.where(company_id: company.id).count).to eq(1) }
    end
  end

  describe Timekeeping::EarlierClockOut do
    it "plans without writing, refuses an end before the break, and closes break and shift at the stated times" do
      shift_id = break_id = nil
      travel_to(guam.parse("2026-12-06 08:00:00")) do
        post_json("/api/v1/employee/clock/in", { action_key: "eco-in" })
        shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.parse("2026-12-06 12:00:00")) do
        post_json("/api/v1/employee/clock/breaks/start", { action_key: "eco-lunch", break_type: "unpaid_meal" })
        break_id = response.parsed_body.dig("break", "id").to_i
      end

      travel_to(guam.parse("2026-12-06 20:00:00")) do
        in_tenant do
          ActiveRecord::Base.transaction do
            shift = TimekeepingShift.lock("FOR UPDATE").find(shift_id)
            missing = described_class.plan(shift: shift, clocked_out_at: guam.parse("2026-12-06 16:00:00").utc)
            expect(missing).to have_attributes(code: "active_break_end_required", detail: :active_shift_and_break)

            early = described_class.plan(shift: shift, clocked_out_at: guam.parse("2026-12-06 11:00:00").utc,
              active_break_id: break_id, active_break_ended_at: guam.parse("2026-12-06 12:30:00").utc)
            expect(early.code).to eq("invalid_break_time")
            expect(shift.reload).to be_on_break

            plan = described_class.plan(shift: shift, clocked_out_at: guam.parse("2026-12-06 16:00:00").utc,
              active_break_id: break_id, active_break_ended_at: guam.parse("2026-12-06 12:30:00").utc, active_break_fully_relieved: true)
            expect(plan).to be_a(described_class::Plan)
            expect(plan.computed[:worked_seconds]).to eq(7.5 * 3600)
            expect(shift.reload).to be_on_break

            reviews = described_class.apply!(plan, break_end_key: "eco-break-end", review_key: "eco-review", capture_channel: "manual_recovery",
              review_channel: { capture_channel: "manual_recovery", actor_user: worker, employee_account_link: link }, recorded_at: Time.current)
            expect(reviews).to eq([])
            expect(shift.reload).to have_attributes(status: "completed", worked_seconds: 27_000)
            expect(TimekeepingBreak.find(break_id)).to have_attributes(status: "completed", qualifying_unpaid_meal: true, end_action_key: "eco-break-end")
            raise ActiveRecord::Rollback
          end
        end
      end
    end
  end
end
