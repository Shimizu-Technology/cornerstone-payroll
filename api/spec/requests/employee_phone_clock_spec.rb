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

  describe "a real company's go-live" do
    let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
    let(:readiness) { ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" } }

    def turn_on_real_company!
      TenantScope.with_company(real_company.id) do
        ModuleSwitch.turn_on!(real_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil,
          checks: readiness, session_claims: session_claims)
      end
    end

    def approve_real_company_wording!
      TenantScope.with_company(real_company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: real_company, actor: admin, note: "Client approved",
          expected_version: Timekeeping::PolicySettings.for(real_company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      end
    end

    it "stays switched off and refuses the clock until the client's wording is approved" do
      expect { turn_on_real_company! }
        .to raise_error(ModuleSwitch::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(CompanyModuleSwitch.unscoped.where(company_id: real_company.id)).to be_empty

      get "/api/v1/employee/context", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

      get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")

      post "/api/v1/employee/clock/in",
        params: { action_key: "ck-real-off-1" }.to_json,
        headers: headers_for("user_clock_dana", real_link, extra: { "CONTENT_TYPE" => "application/json" })
      expect(response).to have_http_status(:not_found)
      expect(TimekeepingShift.count).to eq(0)
    end

    it "lets the worker clock in and out once every gate holds, and stops the moment it is turned off" do
      approve_real_company_wording!
      TenantScope.with_company(real_company.id) do
        CompanyWorkweek.create!(
          company: real_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current,
          notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
        )
      end
      activation = turn_on_real_company!
      expect(activation).to be_open

      get "/api/v1/employee/context", headers: headers_for("user_clock_dana", real_link)
      expect(response.parsed_body.dig("features", "phone_clock")).to eq(true)

      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 9, 0, 0)) do
        get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("status" => "clocked_out", "can_clock" => true)

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-real-in-1" }.to_json,
          headers: headers_for("user_clock_dana", real_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")
        expect(TimekeepingShift.find(shift_id)).to have_attributes(company_id: real_company.id, status: "working")

        TenantScope.with_company(real_company.id) do
          ModuleSwitch.turn_off!(real_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: activation.id,
            reason: "Pause phone clock")
        end
        get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "module_switched_off")
      end
    end

    it "keeps a pre-GA switch row on a real company inert until Phone clock is turned on through the gates" do
      # A stray open row with no go-live readiness results, as if written before general availability.
      stray = TenantScope.with_company(real_company.id) do
        CompanyModuleSwitch.create!(company: real_company, key: Timekeeping::PhoneClock::SWITCH_KEY, turned_on_at: Time.current, turned_on_by: admin)
      end

      get "/api/v1/employee/context", headers: headers_for("user_clock_dana", real_link)
      expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")
      get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      post "/api/v1/employee/clock/in", params: { action_key: "ck-stray-real-1" }.to_json,
        headers: headers_for("user_clock_dana", real_link, extra: { "CONTENT_TYPE" => "application/json" })
      expect(response).to have_http_status(:not_found)
      expect(TimekeepingShift.count).to eq(0)

      approve_real_company_wording!
      TenantScope.with_company(real_company.id) do
        ModuleSwitch.turn_on!(real_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: stray.id,
          checks: readiness, session_claims: session_claims)
      end
      get "/api/v1/employee/context", headers: headers_for("user_clock_dana", real_link)
      expect(response.parsed_body.dig("features", "phone_clock")).to eq(true)
    end

    it "keeps the demo company's switch separate from the real company's" do
      enable_phone_clock!(company)
      get "/api/v1/employee/clock", headers: headers_for("user_clock_dana", real_link)
      expect(response).to have_http_status(:not_found)
    end
  end

  it "advertises phone_clock in context without changing working hours sources" do
    hours_before = HoursSources::Configuration.new(company).payload

    enable_phone_clock!(company)
    get "/api/v1/employee/context", headers: headers_for("user_clock_ana", link)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("features", "phone_clock")).to eq(true)

    expect(HoursSources::Configuration.new(company.reload).payload).to eq(hours_before)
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
      expect(TimekeepingClockAction.where(outcome_kind: "succeeded").count).to eq(2)
      rejected = TimekeepingClockAction.where(outcome_kind: "rejected").sole
      expect(rejected.action_key).to eq("ck-conflicting-start")
      expect(rejected.shift_id).to be_nil
      expect(rejected.punch_id).to be_nil
      expect(rejected.response_status).to eq(409)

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

    def save_empty_clock_interval!(original, at:)
      work_date = PayrollBusinessClock.date_for(at)
      TimekeepingShift.create!(company: company, clock_subject: original.clock_subject, module_switch: original.module_switch,
        status: "completed", clocked_in_at: at, clocked_out_at: at, clock_in_work_date: work_date, clock_out_work_date: work_date,
        workweek_started_on: original.workweek_started_on, worked_seconds: 0)
    end

    it "allows touching endpoints and ignores empty future intervals when starting or completing a shift" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8)
      travel_to(base) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/in", params: { action_key: "range-first-in" }, headers: headers, as: :json
        expect(response).to have_http_status(:created)
      end
      travel_to(base + 1.hour) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/out", params: { action_key: "range-first-out" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)

        save_empty_clock_interval!(TimekeepingShift.sole, at: base + 2.hours)
        post "/api/v1/employee/clock/in", params: { action_key: "range-second-in" }, headers: headers, as: :json
        expect(response).to have_http_status(:created)
      end
      travel_to(base + 3.hours) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/out", params: { action_key: "range-second-out" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(7200)
      end
      expect(TimekeepingPunch.count).to eq(4)
      expect(TimekeepingShift.order(:clocked_in_at).pluck(:worked_seconds)).to eq([ 3600, 7200, 0 ])
    end

    it "preserves the active shift when newer empty intervals fill the capped history" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8)
      travel_to(base) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/in", params: { action_key: "cap-active-in" }, headers: headers, as: :json
        expect(response).to have_http_status(:created)
        original = TimekeepingShift.sole
        Timekeeping::PhoneClock::RECENT_SHIFTS_LIMIT.times { |index| save_empty_clock_interval!(original, at: base + (index + 1).minutes) }

        get "/api/v1/employee/clock", headers: headers
        expect(response).to have_http_status(:ok)
        current = response.parsed_body
        expect(current["status"]).to eq("working")
        expect(current.dig("active_shift", "id")).to eq(original.id.to_s)
        expect(current.dig("active_shift", "punches").pluck("punch_type")).to eq([ "clock_in" ])
        expect(current["recent_shifts"].length).to eq(Timekeeping::PhoneClock::RECENT_SHIFTS_LIMIT)
        expect(current["recent_shifts"].pluck("id")).not_to include(original.id.to_s)
      end
    end

    it "bounds worked seconds in the model and database while keeping nearest-second and zero-duration clock-outs" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 8)
      travel_to(base) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/in", params: { action_key: "duration-in" }, headers: headers, as: :json
        expect(response).to have_http_status(:created)
      end

      shift = TimekeepingShift.sole
      finish = base + 0.5.seconds
      invalid_completion = { status: "completed", clocked_out_at: finish, clock_out_work_date: base.to_date, worked_seconds: 2 }
      shift.assign_attributes(invalid_completion)
      expect(shift).not_to be_valid
      expect(shift.errors[:worked_seconds]).to include("cannot exceed the elapsed shift interval")
      expect do
        TimekeepingShift.transaction(requires_new: true) { shift.reload.update_columns(invalid_completion) }
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_shifts_worked_seconds_within_interval/)
      expect(shift.reload).to be_working
      expect(TimekeepingPunch.count).to eq(1)

      travel_to(finish, with_usec: true) do
        headers = headers_for("user_clock_ana", link)
        post "/api/v1/employee/clock/out", params: { action_key: "duration-out" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(1)

        post "/api/v1/employee/clock/in", params: { action_key: "zero-in" }, headers: headers, as: :json
        expect(response).to have_http_status(:created)
        post "/api/v1/employee/clock/out", params: { action_key: "zero-out" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(0)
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
            company.id, ana_subject.id, coworker.id, ana_shift.id, switch.id, coworker_user.id,
            coworker_link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_punches_subject_employee/)

      # 4. Conflicting actor_user_id on timekeeping_punches (same company, Ana's link, coworker's user_id) rejected.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_punches
                (company_id, clock_subject_id, employee_id, shift_id, module_switch_id, actor_user_id,
                 employee_account_link_id, punch_type, capture_channel, occurred_at, work_date,
                 workweek_started_on, timezone, client_action_key, metadata, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'clock_out', 'phone', ?, '2026-12-05', '2026-11-29', 'Pacific/Guam', 'ck-bad-actor', '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, switch.id, coworker_user.id,
            link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_punches_employee_account_link/)

      # 5. Duplicate punch sharing (company_id, clock_subject_id, client_action_key) rejected.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_punches
                (company_id, clock_subject_id, employee_id, shift_id, module_switch_id, actor_user_id,
                 employee_account_link_id, punch_type, capture_channel, occurred_at, work_date,
                 workweek_started_on, timezone, client_action_key, metadata, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'clock_out', 'phone', ?, '2026-12-05', '2026-11-29', 'Pacific/Guam', 'ck-db-ana-1', '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, switch.id, worker.id,
            link.id, base + 1.hour, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_timekeeping_punches_scoped_action_key/)

      # Unbound punches let us specifically assert each composite FK (key, actor, link, type, worker)
      # before also asserting 1-to-1 punch uniqueness on already-bound punches.
      ana_out_punch = TimekeepingPunch.create!(
        company: company,
        clock_subject: ana_subject,
        employee: employee,
        shift: ana_shift,
        module_switch: switch,
        actor_user: worker,
        employee_account_link: link,
        punch_type: "clock_out",
        capture_channel: "phone",
        occurred_at: base + 2.hours,
        work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29),
        timezone: "Pacific/Guam",
        client_action_key: "ck-db-ana-out-exact",
        metadata: {}
      )
      ben_out_punch = TimekeepingPunch.create!(
        company: company,
        clock_subject: ben_subject,
        employee: coworker,
        shift: ben_shift,
        module_switch: switch,
        actor_user: coworker_user,
        employee_account_link: coworker_link,
        punch_type: "clock_out",
        capture_channel: "phone",
        occurred_at: base + 2.hours,
        work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29),
        timezone: "Pacific/Guam",
        client_action_key: "ck-db-ben-out-exact",
        metadata: {}
      )

      # 6. Same-tenant cross-worker punch_id rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ben-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ben_out_punch.id, worker.id,
            link.id, "a" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch/)

      # 7. Action pointing to punch with mismatched action_type vs punch_type rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_in', 'ck-db-ana-out-exact', ?, 'succeeded', 201, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            link.id, "b" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch/)

      # 8. Same-tenant cross-worker employee_account_link rejected on timekeeping_clock_actions.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            coworker_link.id, "c" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_employee_account_link/)

      # 9. Second action attempting to bind to already-owned ana_punch rejected by 1-to-1 punch unique index.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_in', 'ck-db-ana-wrong-key', ?, 'succeeded', 201, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_punch.id, worker.id,
            link.id, "d" * 64, base + 1.hour
          ]))
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_timekeeping_clock_actions_unique_punch/)

      # 10. Exact 1-to-1 binding checks on key, actor, and same-employee link against unbound ana_out_punch.
      ana_old_link = EmployeeAccountLink.create!(
        user: worker,
        company: company,
        employee: employee,
        status: "revoked",
        revoked_at: base - 1.day,
        revoked_reason: "Prior link replaced"
      )

      # 10a. Mismatched action_key against unbound punch rejected by fk_timekeeping_clock_actions_punch.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-WRONG', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            link.id, "e" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch/)

      # 10b. Mismatched actor_user_id against unbound punch rejected.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, coworker_user.id,
            link.id, "e" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_employee_account_link|fk_timekeeping_clock_actions_punch/)

      # 10c. Different employee_account_link belonging to the SAME worker/employee/company rejected by fk_timekeeping_clock_actions_punch_link.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            ana_old_link.id, "e" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_punch_link/)

      # 11. Nullable FK bypass attempts on phone actions and rejected outcome evidence checks.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, NULL, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            "f" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_clock_actions_phone_link_check/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, NULL, NULL, ?, ?, 'phone', 'clock_in', 'ck-succeeded-null-punch', ?, 'succeeded', 201, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, worker.id, link.id, "f" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_clock_actions_outcome_check/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'rejected', 409, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            link.id, "f" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_clock_actions_outcome_check/)

      # 12. Valid 1-to-1 action binding succeeds once, then a second action for the same punch_id is rejected.
      TimekeepingClockAction.create!(
        company: company,
        clock_subject: ana_subject,
        employee: employee,
        shift: ana_shift,
        punch: ana_out_punch,
        actor_user: worker,
        employee_account_link: link,
        capture_channel: "phone",
        action_type: "clock_out",
        action_key: "ck-db-ana-out-exact",
        request_fingerprint: "1" * 64,
        outcome_kind: "succeeded",
        response_status: 200,
        outcome_payload: { "saved" => true }
      )
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_out', 'ck-db-ana-out-exact', ?, 'succeeded', 200, '{}'::jsonb, ?)
            SQL
            company.id, ana_subject.id, employee.id, ana_shift.id, ana_out_punch.id, worker.id,
            link.id, "2" * 64, base + 2.hours
          ]))
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_timekeeping_clock_actions_(?:scoped_key|unique_punch)/)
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

    it "persists deterministic authorized state conflicts so lost conflicts replay as conflicts rather than mutating later state" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 9, 0, 0)
      travel_to(base) do
        # 1. Clock-in lost already_clocked_in conflict -> later clock-out -> same key stays 409 without creating a new shift.
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-det-in-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        first_shift_id = response.parsed_body.dig("shift", "id")

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-det-conflict-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        original_conflict = response.parsed_body
        expect(original_conflict["code"]).to eq("already_clocked_in")

        stored_conflict = TimekeepingClockAction.find_by!(action_key: "ck-det-conflict-in")
        expect(stored_conflict.outcome_kind).to eq("rejected")
        expect(stored_conflict.response_status).to eq(409)
        expect(stored_conflict.shift_id).to be_nil
        expect(stored_conflict.punch_id).to be_nil
        expect(TimekeepingPunch.count).to eq(1)

        # Intervening clock-out completes the shift with a new key.
        travel 2.hours
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-det-out-1", shift_id: first_shift_id }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)

        # Retrying the lost conflict key MUST replay the exact 409 conflict and NOT clock back in!
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-det-conflict-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(original_conflict)
        expect(TimekeepingShift.count).to eq(1)
        expect(TimekeepingPunch.count).to eq(2)

        # Reusing the conflict key for a different action returns clock_action_key_reused (never replays original).
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-det-conflict-in" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")

        # Intentionally new clock-in with a new key succeeds normally.
        travel 1.hour
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-det-in-2" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        second_shift_id = response.parsed_body.dig("shift", "id")

        # 2. Clock-out shift_mismatch conflict persists and replays cleanly; reusing same key with real shift_id fails.
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-det-mismatch-out", shift_id: first_shift_id }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        mismatch_body = response.parsed_body
        expect(mismatch_body["code"]).to eq("shift_mismatch")

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-det-mismatch-out", shift_id: first_shift_id }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(mismatch_body)

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-det-mismatch-out", shift_id: second_shift_id }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
        expect(TimekeepingShift.find(second_shift_id).status).to eq("working")
      end
    end

    it "persists a first-ever clock-out not_clocked_in rejection under a stable subject so a later retry cannot close a newer shift" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 11, 0, 0)
      travel_to(base) do
        expect(TimekeepingClockSubject.where(employee_id: coworker.id)).to be_empty

        # Coworker has never clocked in yet; first-ever clock-out persists rejected outcome under stable subject.
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-ben-first-out" }.to_json,
          headers: headers_for("user_clock_ben", coworker_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        expect(response.parsed_body["code"]).to eq("not_clocked_in")

        ben_subject = TimekeepingClockSubject.find_by!(company: company, employee: coworker)
        rejected = TimekeepingClockAction.find_by!(company: company, clock_subject: ben_subject, action_key: "ck-ben-first-out")
        expect(rejected.outcome_kind).to eq("rejected")
        expect(rejected.shift_id).to be_nil
        expect(rejected.punch_id).to be_nil
        expect(TimekeepingPunch.where(clock_subject: ben_subject).count).to eq(0)

        # Coworker clocks in with a new key.
        travel 5.minutes
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-ben-in-1" }.to_json,
          headers: headers_for("user_clock_ben", coworker_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)

        # Delayed retry of the original lost clock-out key MUST replay 409 not_clocked_in and leave the active shift open.
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-ben-first-out" }.to_json,
          headers: headers_for("user_clock_ben", coworker_link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:conflict)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body["code"]).to eq("not_clocked_in")
        expect(TimekeepingShift.where(clock_subject: ben_subject).sole.status).to eq("working")
        expect(TimekeepingPunch.where(clock_subject: ben_subject).count).to eq(1)
      end
    end

    it "does not cache malformed, unauthorized, or mid-transaction transient failures and rolls back partial writes" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 13, 0, 0)
      travel_to(base) do
        # Malformed input (422) does not create subject or action row.
        post "/api/v1/employee/clock/in",
          params: { action_key: "bad key with spaces" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:unprocessable_entity)
        expect(TimekeepingClockSubject.count).to eq(0)
        expect(TimekeepingClockAction.count).to eq(0)

        # Unauthorized attempt (coworker using Ana's link) does not persist an action row.
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-unauth-1" }.to_json,
          headers: headers_for("user_clock_ben", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:not_found)
        expect(TimekeepingClockAction.where(action_key: "ck-unauth-1")).to be_empty

        # Transient failure partway through transaction (after shift+punch+action insert, during audit) rolls back cleanly.
        failed_once = false
        allow(AuditLog).to receive(:record!).and_wrap_original do |original, *args, **kwargs|
          if !failed_once && kwargs[:action] == "timekeeping_phone_clock#clock_in"
            failed_once = true
            raise ActiveRecord::StatementInvalid, "Simulated transient audit failure"
          end
          original.call(*args, **kwargs)
        end

        expect do
          post "/api/v1/employee/clock/in",
            params: { action_key: "ck-transient-1" }.to_json,
            headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        end.to raise_error(ActiveRecord::StatementInvalid, /Simulated transient audit failure/)

        expect(TimekeepingShift.count).to eq(0)
        expect(TimekeepingPunch.count).to eq(0)
        expect(TimekeepingClockAction.count).to eq(0)

        # Retrying the same key after the transient error clears succeeds as a fresh (non-replayed) write.
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-transient-1" }.to_json,
          headers: headers_for("user_clock_ana", link, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        expect(TimekeepingShift.count).to eq(1)
        expect(TimekeepingPunch.count).to eq(1)
        expect(TimekeepingClockAction.count).to eq(1)
      end
    end

    it "rejects in-flight new actions and replays without calling Clerk when user is deactivated and reactivated before worker lock, while allowing an eligible fresh session" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 14, 0, 0)
      travel_to(base) do
        # First record a legitimate saved clock-in so we can test both replay and new action races.
        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-fence-saved" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_before_deact", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:created)

        # 1. Deterministic deactivation + reactivation AFTER authentication and BEFORE worker lock on a NEW action (clock_out).
        deactivation_time = base + 10.minutes
        triggered_new = false
        allow_any_instance_of(Timekeeping::PhoneClock).to receive(:with_fenced_write_locks).and_wrap_original do |original, **kwargs, &block|
          unless triggered_new
            triggered_new = true
            User.where(id: worker.id).update_all(active: false, deactivated_at: deactivation_time, deactivation_reason: "last_employee_link_closed")
            User.where(id: worker.id).update_all(active: true)
          end
          original.call(**kwargs, &block)
        end

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-fence-race-new" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_before_deact", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
        expect(clerk).not_to have_received(:fetch_session)
        expect(TimekeepingShift.sole.status).to eq("working")
        expect(TimekeepingClockAction.where(action_key: "ck-fence-race-new")).to be_empty

        # Reset deactivated_at back to nil to test the exact same in-flight race on a STORED REPLAY.
        User.where(id: worker.id).update_all(deactivated_at: nil, deactivation_reason: nil, active: true)
        second_deactivation_time = base + 20.minutes
        triggered_replay = false
        allow_any_instance_of(Timekeeping::PhoneClock).to receive(:with_fenced_write_locks).and_wrap_original do |original, **kwargs, &block|
          unless triggered_replay
            triggered_replay = true
            User.where(id: worker.id).update_all(active: false, deactivated_at: second_deactivation_time, deactivation_reason: "last_employee_link_closed")
            User.where(id: worker.id).update_all(active: true)
          end
          original.call(**kwargs, &block)
        end

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-fence-saved" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_before_deact", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
        expect(clerk).not_to have_received(:fetch_session)

        # Restore original hook and verify normal post-reactivation auth:
        # old session is refused at auth, while an eligible fresh session (> cutoff) succeeds on new action and replay.
        allow_any_instance_of(Timekeeping::PhoneClock).to receive(:with_fenced_write_locks).and_call_original
        clerk_session!("sess_before_deact", user_id: "user_clock_ana", created_at: base)
        clerk_session!("sess_after_react", user_id: "user_clock_ana", created_at: second_deactivation_time + 10.minutes)

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-fence-old-session" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_before_deact", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)

        travel 30.minutes
        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-fence-fresh-session" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_after_react", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil

        post "/api/v1/employee/clock/out",
          params: { action_key: "ck-fence-fresh-session" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: "sess_after_react", extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      end
    end

    it "preserves the assisted W-4 facilitator session fence on employee portal clock requests" do
      base = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 15, 0, 0)
      travel_to(base) do
        sid = "sess_w4_fenced"
        TenantScope.with_company(company.id) do
          EmployeeW4AssistedSession.create!(
            company: company,
            employee: coworker,
            form_kind: "w4",
            form_year: 2026,
            assisted_by_user: worker,
            assisted_by_role: "client_manager",
            launch_grant_digest: Digest::SHA256.hexdigest("grant-1"),
            launch_grant_expires_at: base + 10.minutes,
            redemption_attempted_at: base,
            assisted_id_type: EmployeeW4AssistedSession::ID_TYPES.keys.first,
            assisted_id_attested_at: base,
            manager_step_up_at: base,
            manager_auth_level: "second_factor",
            manager_session_ref_sha256: Digest::SHA256.hexdigest(sid),
            device_ip_address: "127.0.0.1",
            device_user_agent: "RSpec",
            status: "pending_handoff",
            started_at: base,
            expires_at: base + 30.minutes,
            visited_steps: {}
          )
        end

        post "/api/v1/employee/clock/in",
          params: { action_key: "ck-w4-fenced" }.to_json,
          headers: headers_for("user_clock_ana", link, sid: sid, extra: { "CONTENT_TYPE" => "application/json" })
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
        expect(TimekeepingShift.count).to eq(0)
      end
    end

    describe "cross-origin employee fetch CORS, X-Idempotent-Replay exposure, and M4 origin gate parity" do
      let(:demo_origin) { "https://harbor-clock-demo.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
      let(:other_demo_origin) { "https://other-clock-demo.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
      let(:evil_origin) { "https://evil.example" }
      let(:static_origin) { PayrollCors::STATIC_ORIGINS.first }

      before do
        # Remove the outer test stubs so real origin, azp, demo enforcement, and CORS rules run end-to-end.
        allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_call_original
        allow(EmployeeLinks).to receive(:demo_request_allowed?).and_call_original
        allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_call_original
        TenantSubdomainRegistry.invalidate!
      end

      [ ProcessRole::EMPLOYEE_WEB, ProcessRole::ALL ].each do |role|
        it "exposes X-Idempotent-Replay for allowlisted employee origins and rejects disallowed origins under APP_PROCESS_ROLE=#{role}" do
          allow(ProcessRole).to receive(:current).and_return(role)

          # Preflight from allowlisted demo tenant origin succeeds.
          options "/api/v1/employee/clock/in", headers: {
            "Origin" => demo_origin,
            "Access-Control-Request-Method" => "POST",
            "Access-Control-Request-Headers" => "Authorization, Content-Type, X-Employee-Link-Id"
          }
          expect(response).to have_http_status(:ok)
          expect(response.headers["Access-Control-Allow-Origin"]).to eq(demo_origin)
          expect(response.headers["Access-Control-Allow-Credentials"]).to eq("true")

          travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 16, 0, 0)) do
            # Initial clock-in from allowlisted tenant origin exposes X-Idempotent-Replay.
            post "/api/v1/employee/clock/in",
              params: { action_key: "ck-cors-#{role}" }.to_json,
              headers: headers_for("user_clock_ana", link, azp: demo_origin,
                extra: { "CONTENT_TYPE" => "application/json", "Origin" => demo_origin })
            expect(response).to have_http_status(:created)
            expect(response.headers["Access-Control-Allow-Origin"]).to eq(demo_origin)
            expect(response.headers["Access-Control-Expose-Headers"]).to include("X-Idempotent-Replay")
            expect(response.headers["X-Idempotent-Replay"]).to be_nil

            # Replayed clock-in sends X-Idempotent-Replay: true AND exposes it to cross-origin fetch.
            post "/api/v1/employee/clock/in",
              params: { action_key: "ck-cors-#{role}" }.to_json,
              headers: headers_for("user_clock_ana", link, azp: demo_origin,
                extra: { "CONTENT_TYPE" => "application/json", "Origin" => demo_origin })
            expect(response).to have_http_status(:created)
            expect(response.headers["Access-Control-Allow-Origin"]).to eq(demo_origin)
            expect(response.headers["Access-Control-Expose-Headers"]).to include("X-Idempotent-Replay")
            expect(response.headers["X-Idempotent-Replay"]).to eq("true")

            # Rejected origins receive no CORS headers and cannot bypass demo origin gates.
            [ evil_origin, other_demo_origin, "https://unregistered.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" ].each do |rejected|
              options "/api/v1/employee/clock/in", headers: {
                "Origin" => rejected,
                "Access-Control-Request-Method" => "POST"
              }
              expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
              expect(response.headers["Access-Control-Expose-Headers"]).to be_nil

              post "/api/v1/employee/clock/in",
                params: { action_key: "ck-cors-rejected-#{role}" }.to_json,
                headers: headers_for("user_clock_ana", link, azp: demo_origin,
                  extra: { "CONTENT_TYPE" => "application/json", "Origin" => rejected })
              expect(response).to have_http_status(:not_found)
              expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
              expect(response.headers["Access-Control-Expose-Headers"]).to be_nil
            end

            # Under employee_web, static staff/dev origins remain refused on CORS.
            if role == ProcessRole::EMPLOYEE_WEB
              options "/api/v1/employee/clock/in", headers: {
                "Origin" => static_origin,
                "Access-Control-Request-Method" => "POST"
              }
              expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
              expect(response.headers["Access-Control-Expose-Headers"]).to be_nil
            end

            # Tenant route isolation: allowlisted tenant origin gets no CORS on non-portal API routes.
            options "/api/v1/companies", headers: {
              "Origin" => demo_origin,
              "Access-Control-Request-Method" => "GET"
            }
            expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
            expect(response.headers["Access-Control-Expose-Headers"]).to be_nil
          end
        end
      end

      it "preserves M4 bearer/session and origin refusal parity with /api/v1/employee/context without loosening any gate" do
        # Baseline: allowlisted demo origin + matching azp passes both M4 context and phone clock.
        valid_headers = headers_for("user_clock_ana", link, azp: demo_origin,
          extra: { "CONTENT_TYPE" => "application/json", "Origin" => demo_origin })
        get "/api/v1/employee/context", headers: valid_headers
        expect(response).to have_http_status(:ok)

        get "/api/v1/employee/clock", headers: valid_headers
        expect(response).to have_http_status(:ok)

        # Every bearer/session/origin refusal on M4 context must also be refused identically on phone clock.
        denied_cases = {
          "missing bearer" => { "X-Employee-Link-Id" => link.id.to_s, "Origin" => demo_origin, "CONTENT_TYPE" => "application/json" },
          "wrong azp (staff origin)" => headers_for("user_clock_ana", link, azp: EmployeeLinkHelpers::PAYROLL_ORIGIN,
            extra: { "Origin" => demo_origin, "CONTENT_TYPE" => "application/json" }),
          "wrong azp (other demo origin)" => headers_for("user_clock_ana", link, azp: other_demo_origin,
            extra: { "Origin" => demo_origin, "CONTENT_TYPE" => "application/json" }),
          "wrong Origin (other demo origin)" => headers_for("user_clock_ana", link, azp: demo_origin,
            extra: { "Origin" => other_demo_origin, "CONTENT_TYPE" => "application/json" }),
          "wrong Origin (arbitrary origin)" => headers_for("user_clock_ana", link, azp: demo_origin,
            extra: { "Origin" => evil_origin, "CONTENT_TYPE" => "application/json" })
        }

        denied_cases.each do |label, case_headers|
          get "/api/v1/employee/context", headers: case_headers
          expect([ response.status, response.body ]).to eq([ 404, "" ]), "context unexpectedly allowed #{label}"

          post "/api/v1/employee/clock/in",
            params: { action_key: "ck-parity-#{label.parameterize}" }.to_json,
            headers: case_headers
          expect([ response.status, response.body ]).to eq([ 404, "" ]), "clock/in unexpectedly allowed #{label}"
        end

        expect(TimekeepingShift.count).to eq(0)
      end

      it "denies new writes and stored replays if EmployeeAppSwitch::Update turns off master switch after controller read access" do
        travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 17, 0, 0)) do
          valid_headers = headers_for("user_clock_ana", link, azp: demo_origin,
            extra: { "CONTENT_TYPE" => "application/json", "Origin" => demo_origin })

          post "/api/v1/employee/clock/in",
            params: { action_key: "ck-master-http-saved" }.to_json,
            headers: valid_headers
          expect(response).to have_http_status(:created)

          # Simulate master switch turned off AFTER BaseController/ClockController read access and BEFORE locked write check.
          turned_off = false
          allow_any_instance_of(Timekeeping::PhoneClock).to receive(:with_fenced_write_locks).and_wrap_original do |original, **kwargs, &block|
            unless turned_off
              turned_off = true
              EmployeeAppSwitch::Update.new(
                company: Company.find(company.id),
                actor: admin,
                changes: { EmployeeAppSwitch::MASTER => false },
                reason: "Turn off master switch before lock",
                session_claims: nil
              ).call
            end
            original.call(**kwargs, &block)
          end

          # Stored replay is denied even though controller read access succeeded before master switch turned off.
          post "/api/v1/employee/clock/in",
            params: { action_key: "ck-master-http-saved" }.to_json,
            headers: valid_headers
          expect([ response.status, response.body ]).to eq([ 404, "" ])
        end
      end
    end
  end
end
