# frozen_string_literal: true

require "rails_helper"

# docs/TIMEKEEPING_PHONE_CLOCK_GA.md: a real (non-demo) company with Phone
# clock off keeps every timekeeping surface dark; once it goes through the
# go-live gates the kiosk, phone clock, shift review, staff time and hours
# preview work for it, and the Phase 3 and native pay apply surfaces stay dark.
RSpec.describe "Phone clock general availability for a real company", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Real Phone Clock Co", payroll_environment: "live", subdomain_slug: "ga-real-co")
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ga_owner") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Dana", last_name: "Lim") }
  let!(:worker_user) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ga_dana") }
  let!(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee, status: "active") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24), status: "draft")
  end
  let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" } }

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
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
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

  # Staff time history is the organization's practice company only (Cornerstone Tax's own company at p4.08).
  def make_practice_company!
    setting = ClientProfitabilitySetting.for(organization)
    setting.practice_company = company
    setting.save!
  end

  def go_live!
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
      )
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
        checks: readiness, session_claims: session_claims)
    end
  end

  # Staff surfaces that answer 404 module_switched_off until Phone clock is on.
  def staff_paths
    [
      "/api/v1/admin/timekeeping_kiosks",
      "/api/v1/admin/timekeeping_reviews",
      "/api/v1/admin/timekeeping_assignments",
      "/api/v1/admin/timekeeping_schedule_board",
      "/api/v1/admin/timekeeping_team/whos_working",
      "/api/v1/admin/timekeeping_staff_time_history",
      "/api/v1/admin/timekeeping_practice_choices",
      "/api/v1/admin/timekeeping_hours_report",
      "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview"
    ]
  end

  # The surfaces that stay demo-only: Phase 3 and native pay apply.
  def still_dark_paths
    [
      "/api/v1/admin/timekeeping_cutoff",
      "/api/v1/admin/external_workforce_history",
      "/api/v1/admin/pay_periods/#{pay_period.id}/native_time_pay"
    ]
  end

  def expect_dark(paths)
    paths.each do |path|
      get path, headers: staff_headers
      expect(response).to have_http_status(:not_found), "#{path} answered #{response.status}: #{response.body}"
    end
  end

  describe "while Phone clock is off (the default)" do
    it "answers 404 on every staff, phone and kiosk endpoint and writes nothing" do
      make_practice_company!
      expect_dark(staff_paths + still_dark_paths)

      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      post "/api/v1/employee/clock/in", params: { action_key: "ga-off-1" }.to_json, headers: phone_headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/employee/context", headers: phone_headers
      expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

      post "/api/v1/kiosk/pair", params: { pairing_code: "ABCD-EFGH" }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:not_found).or have_http_status(:unauthorized).or have_http_status(:unprocessable_content)

      expect(TimekeepingShift.count).to eq(0)
      expect(TimekeepingPunch.count).to eq(0)
      expect(CompanyModuleSwitch.where(company_id: company.id)).to be_empty
    end
  end

  describe "refused turn-ons leave the company dark" do
    it "stays dark without the client's wording approval" do
      expect do
        TenantScope.with_company(company.id) do
          ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
            checks: readiness, session_claims: session_claims)
        end
      end.to raise_error(ModuleSwitch::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      make_practice_company!
      expect_dark(staff_paths)
    end

    it "stays dark while an AIRE-shaped external source is active" do
      TenantScope.with_company(company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE")
        expect do
          ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
            checks: readiness, session_claims: session_claims)
        end.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      end
      make_practice_company!
      expect_dark(staff_paths)
      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "once the company has gone live" do
    before { go_live! }

    it "opens every staff surface" do
      make_practice_company!
      manager = create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_ga_manager")
      CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Front Office", code: "FRONT" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
      group_id = response.parsed_body.dig("review_group", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers", params: { user_id: manager.id }.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}", params: { review_group_id: group_id }.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      staff_paths.each do |path|
        get path, headers: staff_headers
        expect(response).not_to have_http_status(:not_found), "#{path} answered #{response.status}: #{response.body}"
        expect(response.status).to be < 500, "#{path} answered #{response.status}: #{response.body}"
      end
      get "/api/v1/admin/timekeeping_kiosks", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("preview_only" => true, "payable" => false, "demo_only" => false)

      # The pay period says the hours preview is open, while paying from it stays off
      # until cutoff notices are turned on: the model and ownership service both refuse
      # a pay authorization for a phone-clock-only real company.
      get "/api/v1/admin/pay_periods/#{pay_period.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("pay_period")).to include("native_hours_preview_available" => true, "native_time_pay_available" => false)
      authorization = NativeTimePayAuthorization.new(company: company, starts_on: pay_period.start_date, ends_on: pay_period.end_date,
        reason: "Spec authorization for the pay period", authorized_by: org_admin, authorized_at: Time.current)
      expect(authorization).not_to be_valid
      expect(authorization.errors[:company]).to include(/cutoff notices/)
      expect(NativeTimePayAuthorization.where(company_id: company.id)).to be_empty
    end

    it "refuses connecting an external time source over HTTP while it is on, and allows it once it is off" do
      source_params = { time_tracking_source: { name: "AIRE", source_type: "aire_services", base_url: "https://aire.example.com", shared_secret: "secret" } }
      post "/api/v1/admin/time_tracking_sources", params: source_params.to_json, headers: staff_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to eq([ ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER ])
      expect(TimeTrackingSource.where(company_id: company.id)).to be_empty

      activation = CompanyModuleSwitch.open.find_by!(company: company, key: ModuleSwitch::PHONE_CLOCK_KEY)
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: activation.id, reason: "Cut back to AIRE")
      end
      post "/api/v1/admin/time_tracking_sources", params: source_params.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
    end

    it "keeps the Phase 3 and native pay apply surfaces dark" do
      expect_dark(still_dark_paths)

      expect(Timekeeping::Cutoff.enabled?(company)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(company)).to be(false)
      expect(WorkerStatements.available?(company)).to be(false)
      expect(Timekeeping::NativePayApply.availability(pay_period)).to eq("enabled" => false, "reason" => "phone_clock_off")
      expect do
        Timekeeping::NativePayOwnership.new(actor: org_admin)
          .authorize!(company: company, expected_company_name: company.name, starts_on: "2026-12-20", reason: "Go live")
      end.to raise_error(Timekeeping::NativePayOwnership::Error, /Turn on cutoff notices/)
      expect(NativeTimePayAuthorization.where(company_id: company.id)).to be_empty
      expect(Timekeeping::LeaveRequests.available?(company)).to be(false)
      expect(ModuleSwitch.on?(company, ModuleSwitch::CUTOFF_CONTROLS_KEY)).to be(false)
      expect { ModuleSwitch.turn_on!(company, ModuleSwitch::CERTIFIED_PAYROLL_KEY, actor: org_admin, expected_id: nil) }
        .to raise_error(ModuleSwitch::Invalid, ModuleSwitch.demo_only_blocker(ModuleSwitch::CERTIFIED_PAYROLL_KEY))
    end

    it "lets the worker clock in, take a break and clock out from the phone" do
      get "/api/v1/employee/context", headers: phone_headers
      expect(response.parsed_body.dig("features", "phone_clock")).to eq(true)

      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("status" => "clocked_out", "can_clock" => true)

      post "/api/v1/employee/clock/in", params: { action_key: "ga-in-1" }.to_json, headers: phone_headers
      expect(response).to have_http_status(:created), response.body
      shift = TimekeepingShift.find(response.parsed_body.dig("shift", "id"))
      expect(shift).to have_attributes(company_id: company.id, status: "working")

      travel_to(guam.local(2026, 12, 15, 11, 0)) do
        post "/api/v1/employee/clock/breaks/start", params: { action_key: "ga-brk-1", break_type: "paid_rest" }.to_json, headers: phone_headers
        expect(response).to have_http_status(:created), response.body
      end
      travel_to(guam.local(2026, 12, 15, 11, 10)) do
        post "/api/v1/employee/clock/breaks/end", params: { action_key: "ga-brk-2" }.to_json, headers: phone_headers
        expect(response).to have_http_status(:ok), response.body
      end
      travel_to(guam.local(2026, 12, 15, 17, 0)) do
        post "/api/v1/employee/clock/out", params: { action_key: "ga-out-1" }.to_json, headers: phone_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect(shift.reload.status).not_to eq("working")
    end

    it "refuses a worker's first clock-in while payroll committed before anyone clocked has no time seal" do
      # Scenario A: the switch went on with no payroll; a run was then committed
      # before any worker had a clock subject, so it carries no seal.
      create(:pay_period, company: company, status: "committed", committed_at: Time.current,
        start_date: Date.new(2026, 11, 22), end_date: Date.new(2026, 12, 5), pay_date: Date.new(2026, 12, 11))

      post "/api/v1/employee/clock/in", params: { action_key: "ga-guard-in" }.to_json, headers: phone_headers
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "earlier_payroll_unsealed", "error" => Timekeeping::GoLiveGuard::WORKER_MESSAGE)
      expect(response.body).not_to match(/Dec 11|2026-12-11|regular payroll|committed|pay run/i)
      expect(TimekeepingClockSubject.where(company_id: company.id)).to be_empty
      expect(TimekeepingShift.where(company_id: company.id)).to be_empty
    end

    it "lets the worker use the shared site kiosk, breaks included" do
      TenantScope.with_company(company.id) do
        assignments = Timekeeping::Assignments.new
        auth = ->(_locked) { org_admin }
        site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Front Office", code: "FO" }, authorize: auth)[:id])
        category = TimekeepingWorkCategory.find(
          assignments.create_work_category!(company: company, params: { name: "Desk", code: "DK" }, authorize: auth)[:id]
        )
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ site.id ], primary_site_id: site.id, work_category_ids: [ category.id ] }, authorize: auth)
        @site_id = site.id
      end
      put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_id, name: "Front Tablet" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created), response.body
      device_token = response.parsed_body.fetch("device_token")
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      pin = response.parsed_body.fetch("pin")

      # Kiosk sessions last two minutes, so each step signs in again at its own time.
      sign_in = lambda do
        kiosk_post("/api/v1/kiosk/sessions", device_token, { pin: pin })
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.fetch("session_token")
      end

      kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "ga-k-in" }, session_token: sign_in.call)
      expect(response).to have_http_status(:created), response.body
      travel_to(guam.local(2026, 12, 15, 11, 0)) do
        kiosk_post("/api/v1/kiosk/breaks/start", device_token, { action_key: "ga-k-b1", break_type: "paid_rest" }, session_token: sign_in.call)
        expect(response).to have_http_status(:created), response.body
      end
      travel_to(guam.local(2026, 12, 15, 11, 10)) do
        kiosk_post("/api/v1/kiosk/breaks/end", device_token, { action_key: "ga-k-b2" }, session_token: sign_in.call)
        expect(response).to have_http_status(:ok), response.body
      end
      travel_to(guam.local(2026, 12, 15, 17, 0)) do
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "ga-k-out" }, session_token: sign_in.call)
        expect(response).to have_http_status(:ok), response.body
      end

      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
        expect(TimekeepingBreak.where(company_id: company.id).count).to eq(1)
      end
    end

    it "stops every surface the moment it is turned off" do
      activation = CompanyModuleSwitch.open.find_by!(company: company, key: ModuleSwitch::PHONE_CLOCK_KEY)
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: activation.id, reason: "Pause go-live")
      end

      make_practice_company!
      # Staff can still list kiosks while paused, so staff can revoke them; the module is closed.
      expect_dark(staff_paths - [ "/api/v1/admin/timekeeping_kiosks" ])
      get "/api/v1/admin/timekeeping_kiosks", headers: staff_headers
      expect(response.parsed_body).to include("module_open" => false)
      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:not_found)
    end
  end
end
