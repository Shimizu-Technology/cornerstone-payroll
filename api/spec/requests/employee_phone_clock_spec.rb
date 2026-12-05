# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee phone clock", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-clock-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-clock-demo" })
  end
  let(:other_company) do
    create(:company,
      organization: organization,
      name: "Other Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-clock-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-clock-demo" })
  end
  let(:real_company) { create(:company, organization: organization, name: "Real Client Co", subdomain_slug: "real-clock-co") }
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: real_company, view_as_allowed: true, clerk_id: "user_clock_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:coworker) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:other_company_employee) { create(:employee, company: other_company, department: nil, first_name: "Cara", last_name: "Diaz") }
  let(:real_employee) { create(:employee, company: real_company, department: nil, first_name: "Dana", last_name: "Lim") }

  let(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, email: "ana.clock@demo-clock.example", clerk_id: "user_clock_ana") }
  let(:coworker_user) { create(:user, role: :portal_employee, organization: organization, company: company, email: "ben.clock@demo-clock.example", clerk_id: "user_clock_ben") }
  let(:other_company_user) { create(:user, role: :portal_employee, organization: organization, company: other_company, email: "cara.clock@demo-clock.example", clerk_id: "user_clock_cara") }
  let(:real_worker) { create(:user, role: :portal_employee, organization: organization, company: real_company, clerk_id: "user_clock_dana") }

  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let!(:coworker_link) { EmployeeAccountLink.create!(user: coworker_user, company: company, employee: coworker, status: "active") }
  let!(:other_link) { EmployeeAccountLink.create!(user: other_company_user, company: other_company, employee: other_company_employee, status: "active") }
  let!(:real_link) { EmployeeAccountLink.create!(user: real_worker, company: real_company, employee: real_employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.clock@demo-clock.example,ben.clock@demo-clock.example,cara.clock@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    enable_employee_app!(other_company)
    enable_employee_app!(real_company)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
  end

  def enable_phone_clock!(target_company = company)
    TenantScope.with_company(target_company.id) do
      ModuleSwitch.turn_on_for_demo!(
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

  def headers_for(subject_id, target_link, extra: {}, **claims)
    bearer(subject_id, **claims).merge("X-Employee-Link-Id" => target_link.id.to_s).merge(extra)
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

  describe "Phase 1 real-company demo-only guard" do
    it "keeps real companies switched off even if a stray activation row exists in the database" do
      expect do
        TenantScope.with_company(real_company.id) do
          ModuleSwitch.turn_on!(real_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        end
      end.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::DEMO_ONLY_KEY_BLOCKER)

      # Simulate a stray persisted activation row directly in the database.
      TenantScope.with_company(real_company.id) do
        CompanyModuleSwitch.create!(
          company: real_company,
          key: Timekeeping::PhoneClock::SWITCH_KEY,
          turned_on_at: Time.current,
          turned_on_by: admin
        )
      end

      get "/api/v1/employee/context", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

      get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")

      post "/api/v1/employee/clock/in",
        params: { action_key: "ck-stray-real-1" }.to_json,
        headers: headers_for("user_clock_dana", real_link, extra: { "CONTENT_TYPE" => "application/json" })
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(TimekeepingShift.count).to eq(0)
    end
  end

  describe "when timekeeping.phone_clock is enabled for the demo fixture company" do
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

    it "keeps phone clock capability, history, and writes worker-only and denies support View As and impersonation" do
      demo_origin = "https://harbor-clock-demo.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}"
      TenantSubdomainRegistry.invalidate!

      # Worker clocks in so history exists before support View As starts.
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 9, 0, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-worker-only-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)

        # Create a valid staff View As grant for this employee.
        post "/api/v1/auth/view_as",
          params: { target_type: "employee", target_id: employee.id, reason: "Verify worker-only phone clock" },
          as: :json,
          headers: bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
        expect(response).to have_http_status(:created)
        grant_token = response.parsed_body.fetch("token")

        view_headers = bearer(admin.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true)
          .merge(ViewAsGrant::HEADER => grant_token)

        # Existing support surfaces (context, help) still work, but phone_clock is hidden.
        get "/api/v1/employee/context", headers: view_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

        get "/api/v1/employee/help", headers: view_headers
        expect(response).to have_http_status(:ok)

        # Direct clock status/history and writes are disallowed under View As.
        get "/api/v1/employee/clock", headers: view_headers
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("view_as_unavailable")

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-view-as-in" }.to_json,
          headers: view_headers.merge("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("view_as_read_only")

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-view-as-out" }.to_json,
          headers: view_headers.merge("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("view_as_read_only")

        # Clerk impersonation ("act" claim) is also refused on context capability, reads, and writes.
        impersonated_headers = headers_for("user_clock_ana", link, act: { "sub" => "user_support" })
        get "/api/v1/employee/context", headers: impersonated_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

        get "/api/v1/employee/clock", headers: impersonated_headers
        expect([ response.status, response.body ]).to eq([ 404, "" ])

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-impersonated-out" }.to_json,
          headers: impersonated_headers.merge("CONTENT_TYPE" => "application/json")
        expect([ response.status, response.body ]).to eq([ 404, "" ])

        expect(TimekeepingShift.sole.status).to eq("working")
        expect(TimekeepingPunch.count).to eq(1)
      end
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

    it "uses approved Pacific/Guam business dates across midnight even when CompanyWorkweek has a different configured timezone" do
      # Replace the workweek with an effective-dated Monday workweek configured in America/Los_Angeles,
      # plus an effective-dated rule change on Guam Dec 7 (Monday) to Wednesday (starts_on_weekday: 3) in UTC.
      TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id).delete_all
        CompanyWorkweek.create!(
          company: company,
          starts_on_weekday: 1,
          starts_at_minutes: 0,
          timezone: "America/Los_Angeles",
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: admin,
          confirmed_at: Time.current,
          notes: "Monday workweek with non-Guam configured zone",
          effective_on: Date.new(2026, 1, 1),
          ends_on: Date.new(2026, 12, 6)
        )
        CompanyWorkweek.create!(
          company: company,
          starts_on_weekday: 3,
          starts_at_minutes: 0,
          timezone: "UTC",
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: admin,
          confirmed_at: Time.current,
          notes: "Wednesday workweek effective Dec 7 with UTC configured zone",
          effective_on: Date.new(2026, 12, 7)
        )
      end

      # 2026-12-06 23:15 ChST (Sunday in Guam; still 2026-12-06 05:15 PST / 13:15 UTC)
      start_guam = Time.find_zone("Pacific/Guam").local(2026, 12, 6, 23, 15, 0)
      # 2026-12-07 01:45 ChST (Monday in Guam; STILL Sunday 2026-12-06 07:45 PST and Sunday 2026-12-06 15:45 UTC!)
      end_guam = Time.find_zone("Pacific/Guam").local(2026, 12, 7, 1, 45, 0)

      travel_to(start_guam) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("timezone" => "Pacific/Guam", "local_date" => "2026-12-06")

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-guam-tz-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        expect(response.parsed_body).to include("timezone" => "Pacific/Guam")
        # Sunday Dec 6 under Monday-start workweek => workweek started Monday Nov 30.
        expect(response.parsed_body.dig("shift", "clock_in_work_date")).to eq("2026-12-06")
        expect(response.parsed_body.dig("shift", "workweek_started_on")).to eq("2026-11-30")
        expect(response.parsed_body.dig("punch", "work_date")).to eq("2026-12-06")
        expect(response.parsed_body.dig("punch", "workweek_started_on")).to eq("2026-11-30")
        expect(response.parsed_body.dig("punch", "occurred_at")).to eq("2026-12-06T23:15:00+10:00")
      end

      travel_to(end_guam) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_ana", link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("timezone" => "Pacific/Guam", "local_date" => "2026-12-07")

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-guam-tz-out" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "timezone")).to eq("Pacific/Guam")
        expect(response.parsed_body.dig("shift", "clock_in_work_date")).to eq("2026-12-06")
        expect(response.parsed_body.dig("shift", "clock_out_work_date")).to eq("2026-12-07")
        expect(response.parsed_body.dig("shift", "crosses_midnight")).to eq(true)
        # Monday Dec 7 under Wednesday-start effective rule => workweek started Wednesday Dec 2.
        expect(response.parsed_body.dig("punch", "work_date")).to eq("2026-12-07")
        expect(response.parsed_body.dig("punch", "workweek_started_on")).to eq("2026-12-02")
        expect(response.parsed_body.dig("punch", "timezone")).to eq("Pacific/Guam")
        expect(response.parsed_body.dig("punch", "occurred_at")).to eq("2026-12-07T01:45:00+10:00")
      end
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
          ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id)
          link.update!(status: "former", former_at: Time.current, former_access_until: 30.days.from_now)
        end

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-recheck-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:not_found)
        expect(response.body).to eq("")
      end
    end

    it "rejects overlapping shifts and enforces the one-active-shift worker slot for on_break at both HTTP and DB levels" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8, 0, 0)
      travel_to(base) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-slot-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
      end

      # Simulate active on_break state occupying the one-active-shift worker slot.
      shift = TimekeepingShift.sole
      shift.update!(status: "on_break")

      # Database constraints refuse a second active working shift while on_break occupies the worker slot.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingShift.create!(
            company: company,
            clock_subject: shift.clock_subject,
            module_switch: shift.module_switch,
            status: "working",
            timezone: "Pacific/Guam",
            clocked_in_at: base + 1.hour,
            clock_in_work_date: Date.new(2026, 12, 5),
            workweek_started_on: Date.new(2026, 11, 29)
          )
        end
      end.to raise_error(
        ActiveRecord::StatementInvalid,
        /idx_timekeeping_shifts_one_active_per_subject|timekeeping_shifts_no_overlapping_intervals/
      )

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

    it "enforces database-level company, worker, link, shift, and punch consistency even when Rails validations are bypassed" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8, 0, 0)
      travel_to(base) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-db-ana-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-db-ben-1" }.to_json,
          headers: headers_for("user_clock_ben", coworker_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
      end

      ana_subject = TimekeepingClockSubject.find_by!(company: company, employee: employee)
      ben_subject = TimekeepingClockSubject.find_by!(company: company, employee: coworker)
      ana_shift = TimekeepingShift.find_by!(company: company, clock_subject: ana_subject)
      ben_shift = TimekeepingShift.find_by!(company: company, clock_subject: ben_subject)
      ana_punch = TimekeepingPunch.find_by!(company: company, shift: ana_shift, punch_type: "clock_in")
      ben_punch = TimekeepingPunch.find_by!(company: company, shift: ben_shift, punch_type: "clock_in")
      switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
      connection = ActiveRecord::Base.connection

      # 1. Same-tenant cross-worker employee_account_link rejected on timekeeping_punches.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_punches
                (company_id, clock_subject_id, employee_id, shift_id, module_switch_id, actor_user_id,
                 employee_account_link_id, punch_type, capture_channel, occurred_at, work_date,
                 workweek_started_on, timezone, client_action_key, metadata, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'clock_out', 'phone', ?, '2026-12-05', '2026-11-29', 'Pacific/Guam', 'ck-bad-link', '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, switch.id, worker.id,
            coworker_link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_punches_employee_account_link/)

      # 2. Cross-company employee_account_link rejected on timekeeping_punches.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_punches
                (company_id, clock_subject_id, employee_id, shift_id, module_switch_id, actor_user_id,
                 employee_account_link_id, punch_type, capture_channel, occurred_at, work_date,
                 workweek_started_on, timezone, client_action_key, metadata, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'clock_out', 'phone', ?, '2026-12-05', '2026-11-29', 'Pacific/Guam', 'ck-bad-co-link', '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, switch.id, worker.id,
            other_link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_punches_employee_account_link/)

      # 3. Attempting to bypass by putting coworker's employee_id on Ana's subject rejected by fk_timekeeping_punches_subject_employee.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_punches
                (company_id, clock_subject_id, employee_id, shift_id, module_switch_id, actor_user_id,
                 employee_account_link_id, punch_type, capture_channel, occurred_at, work_date,
                 workweek_started_on, timezone, client_action_key, metadata, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'clock_out', 'phone', ?, '2026-12-05', '2026-11-29', 'Pacific/Guam', 'ck-bad-subj-emp', '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, coworker.id, ana_shift.id, switch.id, worker.id,
            coworker_link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_punches_subject_employee/)

      # 4. Same-tenant cross-worker punch_id rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_in', 'ck-bad-action-punch', ?, 201, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ben_punch.id, worker.id,
            link.id, "a" * 64, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch/)

      # 5. Action pointing to punch with mismatched action_type vs punch_type rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-bad-action-type', ?, 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_punch.id, worker.id,
            link.id, "b" * 64, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch/)

      # 6. Same-tenant cross-worker employee_account_link rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_in', 'ck-bad-action-link', ?, 201, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_punch.id, worker.id,
            coworker_link.id, "c" * 64, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_employee_account_link/)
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
