# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee phone clock", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Test Co") }
  let(:other_company) { create(:company, organization: organization, name: "Other Test Co") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:coworker) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:other_company_employee) { create(:employee, company: other_company, department: nil, first_name: "Cara", last_name: "Diaz") }

  let(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_clock_ana") }
  let(:coworker_user) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_clock_ben") }
  let(:other_company_user) { create(:user, role: :portal_employee, organization: organization, company: other_company, clerk_id: "user_clock_cara") }

  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let!(:coworker_link) { EmployeeAccountLink.create!(user: coworker_user, company: company, employee: coworker, status: "active") }
  let!(:other_link) { EmployeeAccountLink.create!(user: other_company_user, company: other_company, employee: other_company_employee, status: "active") }

  before do
    enable_employee_app!(company)
    enable_employee_app!(other_company)
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
  end

  def enable_phone_clock!(target_company = company)
    TenantScope.with_company(target_company.id) do
      ModuleSwitch.turn_on!(
        target_company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin,
        expected_id: nil
      )
    end
  end

  def disable_phone_clock!(target_company = company, reason: "Pause phone clock")
    TenantScope.with_company(target_company.id) do
      latest = CompanyModuleSwitch.open.find_by!(company: target_company, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(
        target_company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin,
        expected_id: latest.id,
        reason: reason
      )
    end
  end

  def headers_for(subject_id, target_link, extra: {})
    bearer(subject_id).merge("X-Employee-Link-Id" => target_link.id.to_s).merge(extra)
  end

  describe "when timekeeping.phone_clock is switched off" do
    it "omits phone_clock from context and refuses clock reads and writes with 404" do
      get "/api/v1/employee/context", headers: headers_for("user_clock_ana", link)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

      get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(response.headers["Cache-Control"]).to eq("no-store")

      post "/api/v1/employee/clock/in",
        params: { action_key: "ck-off-1" }.to_json,
        headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(TimekeepingShift.count).to eq(0)
    end
  end

  describe "when timekeeping.phone_clock is enabled for the fixture company" do
    before do
      enable_phone_clock!(company)
      TenantScope.with_company(company.id) do
        CompanyWorkweek.create!(
          company: company,
          starts_on_weekday: 0,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: admin,
          confirmed_at: Time.current,
          notes: "Confirmed Sunday Guam workweek",
          effective_on: Date.new(2026, 1, 1)
        )
      end
    end

    it "advertises phone_clock in context without changing working hours sources" do
      hours_before = HoursSources::Configuration.new(company).payload

      get "/api/v1/employee/context", headers: headers_for("user_clock_ana", link)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("features", "phone_clock")).to eq(true)

      expect(HoursSources::Configuration.new(company.reload).payload).to eq(hours_before)
    end

    it "supports clocking in and out across Guam midnight using server time and preserves durable evidence" do
      # 2026-12-05 22:30:00 +10:00 (2026-12-05 12:30:00 UTC)
      start_time = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 22, 30, 0)
      # 2026-12-06 06:15:00 +10:00 (2026-12-05 20:15:00 UTC — still Dec 5 in UTC, Dec 6 in Guam!)
      end_time = Time.find_zone("Pacific/Guam").local(2026, 12, 6, 6, 15, 0)

      travel_to(start_time) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include(
          "status" => "clocked_out",
          "can_clock" => true,
          "timezone" => "Pacific/Guam",
          "local_date" => "2026-12-05",
          "active_shift" => nil,
          "recent_shifts" => []
        )

        # Client-supplied timestamps are ignored; server time is authoritative.
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-overnight-in", occurred_at: "2020-01-01T00:00:00Z" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil

        in_body = response.parsed_body
        expect(in_body).to include(
          "action" => "clock_in",
          "action_key" => "ck-overnight-in",
          "saved" => true,
          "status" => "working",
          "timezone" => "Pacific/Guam"
        )
        expect(in_body.dig("shift", "clock_in_work_date")).to eq("2026-12-05")
        expect(in_body.dig("shift", "workweek_started_on")).to eq("2026-11-29")
        expect(in_body.dig("punch", "occurred_at")).to eq("2026-12-05T22:30:00+10:00")
      end

      # After Guam midnight, before clock-out: active shift persists and a conflicting start is refused.
      after_midnight = Time.find_zone("Pacific/Guam").local(2026, 12, 6, 1, 0, 0)
      travel_to(after_midnight) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("working")
        expect(response.parsed_body["local_date"]).to eq("2026-12-06")
        expect(response.parsed_body.dig("active_shift", "clock_in_work_date")).to eq("2026-12-05")

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-conflicting-start" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("already_clocked_in")
        expect(response.parsed_body.dig("active_shift", "clock_in_work_date")).to eq("2026-12-05")
      end

      travel_to(end_time) do
        shift_id = TimekeepingShift.sole.id.to_s
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-overnight-out", shift_id: shift_id }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil

        out_body = response.parsed_body
        expect(out_body).to include(
          "action" => "clock_out",
          "action_key" => "ck-overnight-out",
          "saved" => true,
          "status" => "completed"
        )
        expect(out_body.dig("shift", "clock_in_work_date")).to eq("2026-12-05")
        expect(out_body.dig("shift", "clock_out_work_date")).to eq("2026-12-06")
        expect(out_body.dig("shift", "crosses_midnight")).to eq(true)
        expect(out_body.dig("shift", "worked_seconds")).to eq(7 * 3600 + 45 * 60)
        expect(out_body.dig("shift", "punches").pluck("punch_type")).to eq(%w[clock_in clock_out])
        expect(out_body.dig("shift", "punches").pluck("work_date")).to eq(%w[2026-12-05 2026-12-06])

        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("clocked_out")
        expect(response.parsed_body["active_shift"]).to be_nil
        expect(response.parsed_body["recent_shifts"].length).to eq(1)
        expect(response.parsed_body.dig("recent_shifts", 0, "crosses_midnight")).to eq(true)
      end

      # Completed evidence is retained after switching the module off and is append-only at the DB layer.
      disable_phone_clock!(company)
      expect(TimekeepingShift.count).to eq(1)
      expect(TimekeepingPunch.count).to eq(2)
      expect(TimekeepingClockAction.count).to eq(2)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingPunch.first.delete }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingClockAction.first.delete }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingShift.sole.update!(worked_seconds: 0) }
      end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    end

    it "replays identical retries without duplicating records and rejects mismatched key reuse" do
      start_time = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 9, 0, 0)
      travel_to(start_time) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-retry-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        first_body = response.parsed_body

        # Lost response retry 5 minutes later returns the exact stored outcome without creating a second shift/punch.
        travel 5.minutes
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-retry-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(first_body)
        expect(TimekeepingShift.count).to eq(1)
        expect(TimekeepingPunch.count).to eq(1)
        expect(TimekeepingClockAction.count).to eq(1)

        # Reusing the same action_key for a different action (clock_out) is refused.
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-retry-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
        expect(TimekeepingShift.sole.status).to eq("working")
        expect(TimekeepingPunch.count).to eq(1)
      end
    end

    it "rechecks current module switch and employee authorization before serving a stored retry outcome" do
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 9, 0, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-recheck-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)

        # Turning off the module switch refuses even an identical retry with the original key.
        disable_phone_clock!(company)
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-recheck-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "module_switched_off")

        # Re-enabling switch, then revoking the link refuses the retry as well.
        TenantScope.with_company(company.id) do
          latest = CompanyModuleSwitch.where(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY).order(id: :desc).first
          ModuleSwitch.turn_on!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id)
          link.update!(status: "former", former_at: Time.current, former_access_until: 30.days.from_now)
        end

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-recheck-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:not_found)
        expect(response.body).to eq("")
      end
    end

    it "rejects overlapping shifts and reserves the active shift slot for on_break" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8, 0, 0)
      travel_to(base) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-slot-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
      end

      # Simulate future on_break state occupying the one-active-shift slot.
      shift = TimekeepingShift.sole
      shift.update!(status: "on_break")

      travel_to(base + 2.hours) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("on_break")

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-slot-conflict-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("already_clocked_in")

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-slot-break-out" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("shift_on_break")
      end

      # Complete the shift at base + 4 hours, then verify an overlapping clock-in at base + 2 hours is refused.
      shift.update!(status: "working")
      travel_to(base + 4.hours) do
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-slot-out" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)
      end

      travel_to(base + 2.hours) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-overlap-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
        expect(TimekeepingShift.count).to eq(1)
      end
    end

    it "isolates clock records across coworkers and switched-off companies" do
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 10, 0, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-ana-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        ana_shift_id = response.parsed_body.dig("shift", "id")

        # Coworker in the same company cannot see or close Ana's shift.
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ben", coworker_link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("clocked_out")
        expect(response.parsed_body["active_shift"]).to be_nil
        expect(response.parsed_body["recent_shifts"]).to eq([])

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-ben-steal", shift_id: ana_shift_id }.to_json,
          headers: headers_for("user_clock_ben", coworker_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("not_clocked_in")

        # Coworker passing Ana's link header is refused with bare 404.
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ben", link)
        expect([ response.status, response.body ]).to eq([ 404, "" ])

        # Worker in another company where phone_clock is OFF is refused.
        get "/api/v1/employee/clock", headers: headers_for("user_clock_cara", other_link)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "module_switched_off")
      end
    end
  end
end
