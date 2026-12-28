# frozen_string_literal: true

require "rails_helper"

# p3.09 (#882): ordinary-shift auto-approval (off by default, max shift length,
# exceptions and shifts needing a different reviewer stay in review) and
# reversible bulk approval batches for staff and company-scoped time supervisors.
RSpec.describe "Timekeeping ordinary-shift auto-approval and reversible review batches", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Finch Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-p309-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-p309" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Client Co", demo: false) }

  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
      clerk_id: "user_p309_admin", email: "admin@p309.example")
  end
  let!(:staff_reviewer) do
    create(:user, role: :manager, organization: organization, company: company, name: "Rita Reviewer",
      clerk_id: "user_p309_staff", email: "staff@p309.example")
  end
  let(:supervisor_front) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      clerk_id: "user_p309_sup_front", email: "sup-front@p309.example")
  end
  let(:supervisor_back) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Bea BackSup",
      clerk_id: "user_p309_sup_back", email: "sup-back@p309.example")
  end

  def make_employee(first, last)
    TenantScope.with_company(company.id) do
      create(:employee, company: company, department: nil, first_name: first, last_name: last,
        email: "#{first.downcase}.#{last.downcase}@p309.example")
    end
  end

  let!(:ana) { make_employee("Ana", "Cruz") }
  let!(:ben) { make_employee("Ben", "Santos") }
  let!(:sam_emp) { make_employee("Sam", "Supervisor") }
  let!(:cara) { make_employee("Cara", "Diaz") }

  let(:demo_origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |key| ENV[key] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = (%w[sup-front@p309.example sup-back@p309.example] + [ ana, ben, sam_emp, cara ].map(&:email)).join(",")
    travel_to(guam.local(2026, 12, 7, 8, 0, 0))
    example.run
  ensure
    travel_back
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1),
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: 30.days.ago,
        notes: "Confirmed Sunday workweek"
      )
    end
    CompanyAssignment.create!(user: staff_reviewer, company: company)
    CompanyAssignment.create!(user: supervisor_front, company: company)
    CompanyAssignment.create!(user: supervisor_back, company: company)
  end

  def staff_headers(user, target_company: company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Company-Id" => target_company.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def impersonated_headers(user, target_company: company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" }).merge(
      "X-Company-Id" => target_company.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "Origin" => demo_origin,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def make_worker(employee, clerk_id, user: nil)
    account = user || create(:user, role: :portal_employee, organization: organization, company: company,
      clerk_id: clerk_id, email: employee.email)
    link = TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: account, status: "active", activated_at: 3.days.ago)
    end
    [ account, link ]
  end

  def setup_team!(flexible: [])
    TenantScope.with_company(company.id) do
      @front = TimekeepingReviewGroup.create!(company: company, name: "Front", status: "active", created_by_user: org_admin)
      @back = TimekeepingReviewGroup.create!(company: company, name: "Back", status: "active", created_by_user: org_admin)
      [
        [ @front, org_admin ], [ @front, staff_reviewer ], [ @front, supervisor_front ],
        [ @back, org_admin ], [ @back, supervisor_back ]
      ].each do |group, user|
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: user, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end

      @site = TimekeepingSite.create!(company: company, name: "Main Site", code: "MAIN", status: "active", created_by_user: org_admin)
      @category = TimekeepingWorkCategory.create!(company: company, name: "Service", code: "SVC", status: "active", created_by_user: org_admin)

      { ana => @front, cara => @front, sam_emp => @front, ben => @back }.each do |emp, group|
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: emp, subject_kind: "employee")
        assignment = TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: emp, review_group: group,
          flexible_hours: flexible.include?(emp), version: 1, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago
        )
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: @site, is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: @category)
        EmployeeWorkProfile.create!(
          company: company, employee: emp, effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly", overtime_status: "nonexempt", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: 30.days.ago, notes: "Confirmed hourly profile",
          standard_weekly_hours: 40
        )
      end
    end
  end

  def save_rules!(user: org_admin, **overrides)
    get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    body = {
      early_clock_in_minutes: response.parsed_body["early_clock_in_minutes"],
      schedule_required: response.parsed_body["schedule_required"],
      daily_alert_minutes: response.parsed_body["daily_alert_minutes"],
      weekly_alert_minutes: response.parsed_body["weekly_alert_minutes"],
      auto_approve_ordinary_shifts: response.parsed_body["auto_approve_ordinary_shifts"],
      auto_approve_max_minutes: response.parsed_body["auto_approve_max_minutes"],
      expected_lock_version: response.parsed_body["lock_version"]
    }.merge(overrides)
    put "/api/v1/admin/timekeeping_clock_rules", params: body.to_json, headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def schedule!(employee, date, start_min, end_min, early: 10)
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee.id ], work_dates: [ date ], start_time_minutes: start_min,
                end_time_minutes: end_min, early_clock_in_minutes: early }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created), response.body
  end

  def clock_in!(user, link, key)
    post "/api/v1/employee/clock/in",
      params: { action_key: key, site_id: @site.id, work_category_id: @category.id }.to_json,
      headers: worker_headers(user, link)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  def clock_out!(user, link, key)
    post "/api/v1/employee/clock/out", params: { action_key: key }.to_json, headers: worker_headers(user, link)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def shift_detail(shift_id, user: org_admin, base: "admin")
    get "/api/v1/#{base}/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body["shift"]
  end

  def bulk_item(shift_id, user: org_admin, base: "admin")
    rev = shift_detail(shift_id, user: user, base: base).fetch("source_revision")
    {
      shift_id: shift_id,
      expected_correction_revision: rev["correction_revision"],
      expected_decision_number: rev["decision_number"],
      expected_revision_token: rev["revision_token"]
    }
  end

  def iso(day, hour, minute = 0)
    guam.local(2026, 12, day, hour, minute, 0).iso8601
  end

  describe "ordinary-shift auto-approval settings" do
    it "is off by default, validates bounds and optimistic lock, logs audits, and blocks supervisors and impersonation" do
      setup_team!

      get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "auto_approve_ordinary_shifts" => false,
        "auto_approve_max_minutes" => nil,
        "saved" => false
      )
      expect(response.parsed_body["limits"]).to include("max_auto_approve_minutes" => 1440, "default_auto_approve_minutes" => 480)

      # Saving defaults leaves no row behind.
      put "/api/v1/admin/timekeeping_clock_rules",
        params: {
          early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
          auto_approve_ordinary_shifts: false, auto_approve_max_minutes: nil, expected_lock_version: 0
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(TimekeepingClockRule.unscoped.where(company_id: company.id).count).to eq(0)

      # Validation failures: enabling without max length, 0, >1440, non-boolean.
      [
        [ { auto_approve_ordinary_shifts: true, auto_approve_max_minutes: nil }, "invalid_auto_approve_max_minutes" ],
        [ { auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 0 }, "invalid_auto_approve_max_minutes" ],
        [ { auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 1441 }, "invalid_auto_approve_max_minutes" ],
        [ { auto_approve_ordinary_shifts: "yes", auto_approve_max_minutes: 480 }, "invalid_auto_approve_ordinary_shifts" ]
      ].each do |overrides, code|
        put "/api/v1/admin/timekeeping_clock_rules",
          params: {
            early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
            expected_lock_version: 0
          }.merge(overrides).to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:unprocessable_entity), overrides.inspect
        expect(response.parsed_body["code"]).to eq(code)
      end

      # Supervisor & impersonation cannot change auto-approval rules.
      put "/api/v1/admin/timekeeping_clock_rules",
        params: {
          early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
          auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480, expected_lock_version: 0
        }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden)

      put "/api/v1/admin/timekeeping_clock_rules",
        params: {
          early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
          auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480, expected_lock_version: 0
        }.to_json,
        headers: impersonated_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      # Authorized operator enables it and records an audit entry.
      saved = save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      expect(saved).to include("auto_approve_ordinary_shifts" => true, "auto_approve_max_minutes" => 480, "lock_version" => 1)

      audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").sole }
      expect(audit.metadata["before"]).to include("auto_approve_ordinary_shifts" => false, "auto_approve_max_minutes" => nil)
      expect(audit.metadata["after"]).to include("auto_approve_ordinary_shifts" => true, "auto_approve_max_minutes" => 480)

      # Turning it back off works and bumps lock_version.
      turned_off = save_rules!(auto_approve_ordinary_shifts: false, auto_approve_max_minutes: 480)
      expect(turned_off).to include("auto_approve_ordinary_shifts" => false, "auto_approve_max_minutes" => 480, "lock_version" => 2)
    end
  end

  describe "ordinary-shift auto-approval on clock-out" do
    it "auto-approves ordinary phone and kiosk shifts within max length and stays compatible with native day projection" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana")
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: org_admin)

      # Schedule Ana 09:00-13:00 (4h) on Dec 7, and Ben 09:00-13:00 (4h) on Dec 7.
      schedule!(ana, "2026-12-07", 540, 780)
      schedule!(ben, "2026-12-07", 540, 780)

      # While auto-approval is OFF (default), Ana's ordinary shift stays pending.
      travel_to(guam.local(2026, 12, 7, 9, 0)) { @off_shift = clock_in!(ana_user, ana_link, "ana-off-in") }
      travel_to(guam.local(2026, 12, 7, 13, 0)) { clock_out!(ana_user, ana_link, "ana-off-out") }
      expect(shift_detail(@off_shift)["current_review_status"]).to eq("pending")
      expect(shift_detail(@off_shift)["auto_approved"]).to be(false)

      # Turn auto-approval ON with max 4h (240 min).
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)

      # Schedule Ana on Dec 8 09:00-13:00 (exact 240 min boundary) -> auto-approved!
      schedule!(ana, "2026-12-08", 540, 780)
      travel_to(guam.local(2026, 12, 8, 9, 0)) { @phone_ok = clock_in!(ana_user, ana_link, "ana-on-in") }
      travel_to(guam.local(2026, 12, 8, 13, 0)) { clock_out!(ana_user, ana_link, "ana-on-out") }

      detail = shift_detail(@phone_ok)
      expect(detail["current_review_status"]).to eq("approved")
      expect(detail["auto_approved"]).to be(true)
      expect(detail["current_decision"]).to include(
        "decision_source" => "auto_approval",
        "actor_user_id" => nil,
        "actor_name" => "System (auto-approval)",
        "review_status" => "approved"
      )
      expect(detail["history"].last).to include("kind" => "decision", "actor" => "System", "channel" => "auto_approval")

      # AuditLog recorded for auto-approval.
      TenantScope.with_company(company.id) do
        audit = AuditLog.where(company_id: company.id, action: "timekeeping_shift_review#auto_approve").sole
        expect(audit.user_id).to be_nil
        expect(audit.metadata).to include("shift_id" => @phone_ok.to_i, "decision_source" => "auto_approval", "auto_approve_max_minutes" => 240)
      end

      # Compatible with NativeDayProjection (payroll preview accepts the auto-approved shift).
      projection = TenantScope.with_company(company.id) do
        subject_id = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id).id
        Timekeeping::NativeDayProjection.new.project_subject_days!(
          company: company, actor: org_admin, clock_subject_id: subject_id,
          start_date: Date.new(2026, 12, 8), end_date: Date.new(2026, 12, 8), persist: false
        )
      end
      expect(projection.held_days).to be_empty
      day_proj = projection.projected_days.fetch(Date.new(2026, 12, 8))
      expect(day_proj).to include(reported_seconds: 14_400, pending_projection: true)
      expect(day_proj[:actor_evidence]).to include("worked_hours_decimal" => "4.0")
      expect(day_proj[:actor_evidence].dig("contributing_shifts", 0)).to include(
        "review_status" => "approved", "reviewer_name" => "System (auto-approval)", "reviewer_user_id" => nil
      )

      # Kiosk ordinary shift within limit also auto-approves.
      put "/api/v1/admin/timekeeping_kiosks/workers/#{ben.id}/credential",
        params: { worker_code: "W201", pin: "2468" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: @site.id, name: "Front Kiosk" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      pairing_code = response.parsed_body.fetch("pairing_code")
      post "/api/v1/kiosk/pair", params: { pairing_code: pairing_code }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created), response.body
      device_token = response.parsed_body.fetch("device_token")
      kiosk_headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }

      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W201", pin: "2468" }.to_json, headers: kiosk_headers
        post "/api/v1/kiosk/clock/in", params: { action_key: "kiosk-in-ben" }.to_json,
          headers: kiosk_headers.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
        expect(response).to have_http_status(:created), response.body
        @kiosk_shift = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.local(2026, 12, 7, 13, 0)) do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W201", pin: "2468" }.to_json, headers: kiosk_headers
        post "/api/v1/kiosk/clock/out", params: { action_key: "kiosk-out-ben" }.to_json,
          headers: kiosk_headers.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
        expect(response).to have_http_status(:ok), response.body
        # The automatic approval is a recorded decision, which ends the worker's Undo window.
        expect(response.parsed_body["undo_available"]).to be(false)
      end

      kiosk_detail = shift_detail(@kiosk_shift)
      expect(kiosk_detail["current_review_status"]).to eq("approved")
      expect(kiosk_detail["auto_approved"]).to be(true)
    end

    # Go home on the tablet: one tap ends lunch and clocks out (Kiosk#end_break!
    # with clock_out: true). An automatic approval ends the Undo window there
    # too, and a replay of the same tap says so.
    it "offers no Undo after Go home on the tablet once automatic approval saved the decision, and keeps Undo when it is off" do
      setup_team!
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: org_admin)
      schedule!(ben, "2026-12-07", 540, 780)
      schedule!(ben, "2026-12-08", 540, 780)
      put "/api/v1/admin/timekeeping_kiosks/workers/#{ben.id}/credential",
        params: { worker_code: "W203", pin: "2468" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site.id, name: "Side Kiosk" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created), response.body
      kiosk_headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => response.parsed_body.fetch("device_token") }
      sign_in = lambda do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W203", pin: "2468" }.to_json, headers: kiosk_headers
        expect(response).to have_http_status(:created), response.body
        kiosk_headers.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
      end
      kiosk = lambda do |path, at, body = {}|
        travel_to(at) do
          post "/api/v1/kiosk/#{path}", params: { action_key: "go-home-#{SecureRandom.hex(4)}" }.merge(body).to_json,
            headers: sign_in.call
          expect(response).to have_http_status(:success), response.body
        end
        response.parsed_body
      end
      # Ends lunch and clocks out, then taps Undo 3 seconds later from the same session.
      go_home = lambda do |at, key|
        travel_to(at) do
          headers = sign_in.call
          post "/api/v1/kiosk/breaks/end", params: { action_key: key, clock_out: true }.to_json, headers: headers
          expect(response).to have_http_status(:ok), response.body
          body = response.parsed_body
          travel 3.seconds
          post "/api/v1/kiosk/actions/#{key}/undo", params: {}.to_json, headers: headers
          [ body, response ]
        end
      end
      punch_counts = -> { TenantScope.with_company(company.id) { TimekeepingPunch.where(company_id: company.id).count } }

      # Automatic approval off: Go home keeps Undo, and Undo works.
      off_shift = kiosk.call("clock/in", guam.local(2026, 12, 7, 9, 0)).dig("shift", "id")
      kiosk.call("breaks/start", guam.local(2026, 12, 7, 12, 40), { break_type: "unpaid_meal" })
      off_body, off_undo = go_home.call(guam.local(2026, 12, 7, 13, 0), "go-home-off")
      expect(off_body).to include("action" => "break_end_clock_out", "status" => "completed")
      expect(off_body).not_to have_key("undo_available")
      expect(off_undo).to have_http_status(:ok), off_undo.body
      expect(off_undo.parsed_body).to include("undone" => true, "undone_action" => "break_end_clock_out")
      # Undo put Ben back on lunch; he goes home again, and the shift waits for review.
      kiosk.call("breaks/end", guam.local(2026, 12, 7, 13, 1), { clock_out: true })
      expect(shift_detail(off_shift)["current_review_status"]).to eq("pending")

      # Automatic approval on: the same tap says no Undo, and the server refuses one.
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)
      on_shift = kiosk.call("clock/in", guam.local(2026, 12, 8, 9, 0)).dig("shift", "id")
      kiosk.call("breaks/start", guam.local(2026, 12, 8, 12, 40), { break_type: "unpaid_meal" })
      on_body, on_undo = go_home.call(guam.local(2026, 12, 8, 13, 0), "go-home-on")
      expect(on_body).to include("action" => "break_end_clock_out", "status" => "completed", "undo_available" => false)
      expect(on_body.dig("punch", "punch_type")).to eq("clock_out")
      expect(on_undo).to have_http_status(:conflict), on_undo.body
      expect(on_undo.parsed_body["code"]).to eq("undo_not_available")

      # The punch, hours and approval are what the tap saved.
      detail = shift_detail(on_shift)
      expect(detail).to include("current_review_status" => "approved", "auto_approved" => true)
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.find(on_shift)).to have_attributes(status: "completed",
          clocked_out_at: guam.local(2026, 12, 8, 13, 0), worked_seconds: on_body.dig("shift", "worked_seconds"))
      end

      # A replay of the saved tap carries the same answer, and saves nothing new.
      counts = punch_counts.call
      travel_to(guam.local(2026, 12, 8, 13, 1)) do
        post "/api/v1/kiosk/breaks/end", params: { action_key: "go-home-on", clock_out: true }.to_json, headers: sign_in.call
      end
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body).to include("undo_available" => false)
      expect(response.parsed_body).to eq(on_body)
      expect(punch_counts.call).to eq(counts)
    end

    it "auto-approves a shift with a short lunch, shows the note only to managers who see the worker, and never sends it to the phone or kiosk" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana_short")
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: org_admin)
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)
      schedule!(ana, "2026-12-08", 540, 780)
      schedule!(ben, "2026-12-08", 540, 780)

      phone = lambda do |path, at, body = {}|
        travel_to(at) do
          post "/api/v1/employee/clock/#{path}", params: { action_key: "short-#{SecureRandom.hex(4)}" }.merge(body).to_json,
            headers: worker_headers(ana_user, ana_link)
        end
        expect(response).to have_http_status(:success), response.body
        expect(response.body).not_to include("short_lunch")
        response.parsed_body
      end
      travel_to(guam.local(2026, 12, 8, 9, 0)) { @ana_shift = clock_in!(ana_user, ana_link, "short-ana-in") }
      phone.call("breaks/start", guam.local(2026, 12, 8, 10, 0), { break_type: "unpaid_meal" })
      phone.call("breaks/end", guam.local(2026, 12, 8, 10, 12))
      phone.call("out", guam.local(2026, 12, 8, 13, 0))
      travel_to(guam.local(2026, 12, 8, 13, 1)) { get "/api/v1/employee/clock", headers: worker_headers(ana_user, ana_link) }
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).not_to include("short_lunch")

      # Automatic approval of non-overtime hours still happens; the note rides along.
      ana_detail = shift_detail(@ana_shift)
      expect(ana_detail).to include("current_review_status" => "approved", "auto_approved" => true)
      expect(ana_detail["short_lunches"].sole).to include("duration_seconds" => 720)

      # Ben clocks on the kiosk, with a 10-minute lunch.
      put "/api/v1/admin/timekeeping_kiosks/workers/#{ben.id}/credential",
        params: { worker_code: "W202", pin: "2468" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site.id, name: "Back Kiosk" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created), response.body
      kiosk_headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => response.parsed_body.fetch("device_token") }
      kiosk = lambda do |path, at, body = {}|
        travel_to(at) do
          post "/api/v1/kiosk/sessions", params: { worker_code: "W202", pin: "2468" }.to_json, headers: kiosk_headers
          expect(response).to have_http_status(:success), response.body
          expect(response.body).not_to include("short_lunch")
          post "/api/v1/kiosk/#{path}", params: { action_key: "kiosk-short-#{SecureRandom.hex(4)}" }.merge(body).to_json,
            headers: kiosk_headers.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
          expect(response).to have_http_status(:success), response.body
          expect(response.body).not_to include("short_lunch")
        end
        response.parsed_body
      end
      ben_shift = kiosk.call("clock/in", guam.local(2026, 12, 8, 9, 0)).dig("shift", "id")
      kiosk.call("breaks/start", guam.local(2026, 12, 8, 10, 0), { break_type: "unpaid_meal" })
      kiosk.call("breaks/end", guam.local(2026, 12, 8, 10, 10))
      kiosk.call("clock/out", guam.local(2026, 12, 8, 13, 0))
      expect(shift_detail(ben_shift)["short_lunches"].sole).to include("duration_seconds" => 600)

      # A reviewer sees only the notes of workers in their own review groups.
      team_lunches = lambda do |user|
        travel_to(guam.local(2026, 12, 9, 9, 0)) do
          get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(user)
        end
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body["workers"].flat_map { |row| row["short_lunches"] }.map { |row| row["shift_id"] }
      end
      review_lunches = lambda do |user|
        travel_to(guam.local(2026, 12, 9, 9, 0)) { get "/api/v1/supervisor/timekeeping_reviews", headers: staff_headers(user) }
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body["shifts"].flat_map { |row| row["short_lunches"] }.map { |row| row["shift_id"] }
      end
      expect(team_lunches.call(staff_reviewer)).to eq([ @ana_shift.to_s ])
      expect(team_lunches.call(org_admin)).to contain_exactly(@ana_shift.to_s, ben_shift.to_s)
      expect(review_lunches.call(supervisor_front)).to eq([ @ana_shift.to_s ])
      expect(review_lunches.call(supervisor_back)).to eq([ ben_shift.to_s ])
    end

    it "keeps shifts pending for max-length excess, meal/overtime/hours-alert/schedule exceptions, missing work details, and shifts needing a different reviewer" do
      setup_team!(flexible: [ cara ])
      ana_user, ana_link = make_worker(ana, "user_p309_ana_exc")
      cara_user, cara_link = make_worker(cara, "user_p309_cara_exc")
      # Sam is BOTH a time_supervisor AND an employee -> Sam's shifts need a different reviewer!
      sam_user, sam_link = make_worker(sam_emp, "user_p309_sam_exc", user: supervisor_front)

      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)

      # 1. Exceeds max length (241 min > 240 min) -> stays pending.
      schedule!(ana, "2026-12-07", 540, 781)
      travel_to(guam.local(2026, 12, 7, 9, 0)) { @too_long = clock_in!(ana_user, ana_link, "exc-long-in") }
      travel_to(guam.local(2026, 12, 7, 13, 1)) { clock_out!(ana_user, ana_link, "exc-long-out") }
      expect(shift_detail(@too_long)["current_review_status"]).to eq("pending")

      # 2. Needs a different reviewer (Sam is a time_supervisor) -> ordinary scheduled 4h shift stays pending!
      schedule!(sam_emp, "2026-12-07", 540, 780)
      travel_to(guam.local(2026, 12, 7, 9, 0)) { @needs_other = clock_in!(sam_user, sam_link, "exc-sam-in") }
      travel_to(guam.local(2026, 12, 7, 13, 0)) { clock_out!(sam_user, sam_link, "exc-sam-out") }
      expect(shift_detail(@needs_other)["current_review_status"]).to eq("pending")

      # 3. Late clock-in (after 09:10 grace) -> stays pending.
      schedule!(ana, "2026-12-08", 540, 780, early: 10)
      travel_to(guam.local(2026, 12, 8, 9, 15)) { @late_in = clock_in!(ana_user, ana_link, "exc-late-in") }
      travel_to(guam.local(2026, 12, 8, 13, 0)) { clock_out!(ana_user, ana_link, "exc-late-out") }
      expect(shift_detail(@late_in)["current_review_status"]).to eq("pending")

      # 4. Early clock-out (leaves 30m before scheduled end) -> stays pending.
      schedule!(ana, "2026-12-09", 540, 780, early: 10)
      travel_to(guam.local(2026, 12, 9, 9, 0)) { @early_out = clock_in!(ana_user, ana_link, "exc-early-in") }
      travel_to(guam.local(2026, 12, 9, 12, 30)) { clock_out!(ana_user, ana_link, "exc-early-out") }
      expect(shift_detail(@early_out)["current_review_status"]).to eq("pending")

      # 5. Unscheduled shift for non-flexible worker -> stays pending.
      travel_to(guam.local(2026, 12, 10, 9, 0)) { @unsched = clock_in!(ana_user, ana_link, "exc-unsched-in") }
      travel_to(guam.local(2026, 12, 10, 12, 0)) { clock_out!(ana_user, ana_link, "exc-unsched-out") }
      expect(shift_detail(@unsched)["current_review_status"]).to eq("pending")

      # 6. Missed meal (> 5h without qualifying unpaid meal) even when max length allows 8h -> stays pending.
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      travel_to(guam.local(2026, 12, 7, 9, 0)) { @missed_meal = clock_in!(cara_user, cara_link, "exc-meal-in") }
      travel_to(guam.local(2026, 12, 7, 15, 0)) { clock_out!(cara_user, cara_link, "exc-meal-out") }
      expect(shift_detail(@missed_meal)["current_review_status"]).to eq("pending")

      # 7. Hours alert exceeded -> stays pending.
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480, daily_alert_minutes: 180)
      travel_to(guam.local(2026, 12, 8, 9, 0)) { @hours_alert_shift = clock_in!(cara_user, cara_link, "exc-alert-in") }
      travel_to(guam.local(2026, 12, 8, 13, 0)) { clock_out!(cara_user, cara_link, "exc-alert-out") }
      expect(shift_detail(@hours_alert_shift)["current_review_status"]).to eq("pending")

      # 8. Missing required work details -> stays pending.
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480, daily_alert_minutes: nil)
      TenantScope.with_company(company.id) do
        TimekeepingWorkDetailSetting.create!(company: company, required_from: Date.new(2026, 12, 1), updated_by_user: org_admin)
      end
      travel_to(guam.local(2026, 12, 9, 9, 0)) { @missing_details = clock_in!(cara_user, cara_link, "exc-details-in") }
      travel_to(guam.local(2026, 12, 9, 12, 0)) { clock_out!(cara_user, cara_link, "exc-details-out") }
      expect(shift_detail(@missing_details)["current_review_status"]).to eq("pending")

      # 9. Staff-assisted entry is never auto-approved.
      post "/api/v1/admin/timekeeping_team/staff_assisted_entries",
        params: {
          employee_id: cara.id, action_key: "exc-staff-entry",
          clocked_in_at: iso(6, 9), clocked_out_at: iso(6, 12),
          reason: "Paper timesheet", recovery_source: "missed_punch"
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(shift_detail(response.parsed_body.dig("shift", "id"))["current_review_status"]).to eq("pending")

      # 10. On-duty meal break keeps shift pending even within max length.
      TenantScope.with_company(company.id) do
        # New companies offer paid rest and unpaid meal only (p2.17c); this one also offers on-duty meals.
        TimekeepingKioskSetting.find_or_create_by!(company_id: company.id) { |row| row.break_types = TimekeepingBreak::BREAK_TYPES }
        setting = TimekeepingWorkDetailSetting.find_by!(company_id: company.id)
        setting.update!(required_from: nil, version: setting.version + 1)
      end
      travel_to(guam.local(2026, 12, 10, 9, 0)) { @on_duty_shift = clock_in!(cara_user, cara_link, "exc-odm-in") }
      travel_to(guam.local(2026, 12, 10, 10, 0)) do
        post "/api/v1/employee/clock/breaks/start",
          params: { action_key: "exc-odm-brk-start", break_type: "on_duty_meal" }.to_json,
          headers: worker_headers(cara_user, cara_link)
        expect(response).to have_http_status(:created), response.body
      end
      travel_to(guam.local(2026, 12, 10, 10, 30)) do
        post "/api/v1/employee/clock/breaks/end",
          params: { action_key: "exc-odm-brk-end", fully_relieved: false }.to_json,
          headers: worker_headers(cara_user, cara_link)
        expect(response).to have_http_status(:ok), response.body
      end
      travel_to(guam.local(2026, 12, 10, 12, 0)) { clock_out!(cara_user, cara_link, "exc-odm-out") }
      expect(shift_detail(@on_duty_shift)["current_review_status"]).to eq("pending")
    end

    it "never lets the early clock-in window stretch a late clock-out" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana_late_out")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)

      # Scheduled 09:00-13:00 with a 10 minute early window: leaving at 13:09 is a late clock-out.
      schedule!(ana, "2026-12-07", 540, 780, early: 10)
      travel_to(guam.local(2026, 12, 7, 9, 0)) { @late_out = clock_in!(ana_user, ana_link, "late-out-in") }
      travel_to(guam.local(2026, 12, 7, 13, 9)) { clock_out!(ana_user, ana_link, "late-out-out") }
      expect(shift_detail(@late_out)["current_review_status"]).to eq("pending")
      expect(shift_detail(@late_out)["auto_approved"]).to be(false)

      # Leaving on the scheduled end still auto-approves.
      schedule!(ana, "2026-12-08", 540, 780, early: 10)
      travel_to(guam.local(2026, 12, 8, 9, 0)) { @on_time = clock_in!(ana_user, ana_link, "on-time-in") }
      travel_to(guam.local(2026, 12, 8, 13, 0)) { clock_out!(ana_user, ana_link, "on-time-out") }
      expect(shift_detail(@on_time)["auto_approved"]).to be(true)
    end

    it "keeps a shift pending when the site location check let the clock-in through flagged" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana_flagged")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      put "/api/v1/admin/timekeeping_location_rules/sites/#{@site.id}/pin",
        params: { latitude: "13.474500", longitude: "144.750500", radius_meters: 150, label: "Main Site" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      put "/api/v1/admin/timekeeping_location_rules/policy",
        params: { enforcement: "flag", unavailable_action: "block" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body

      outside = { status: "captured", latitude: 13.4845, longitude: 144.7505, accuracy_meters: 10 }
      inside = { status: "captured", latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 }
      schedule!(ana, "2026-12-07", 540, 780)
      schedule!(ana, "2026-12-08", 540, 780)

      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "flag-in", site_id: @site.id, work_category_id: @category.id, location: outside }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("punch", "location_check")).to include("decision" => "allowed_flagged")
        @flagged = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.local(2026, 12, 7, 13, 0)) { clock_out!(ana_user, ana_link, "flag-out") }
      expect(shift_detail(@flagged)["current_review_status"]).to eq("pending")
      expect(shift_detail(@flagged)["auto_approved"]).to be(false)

      # The same shift with a clean in-range check is still ordinary.
      travel_to(guam.local(2026, 12, 8, 9, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "clean-in", site_id: @site.id, work_category_id: @category.id, location: inside }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
        @clean = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.local(2026, 12, 8, 13, 0)) { clock_out!(ana_user, ana_link, "clean-out") }
      expect(shift_detail(@clean)["auto_approved"]).to be(true)
    end

    it "keeps a shift pending when a punch carries a location check with no decision" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana_nodecision")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      put "/api/v1/admin/timekeeping_location_rules/sites/#{@site.id}/pin",
        params: { latitude: "13.474500", longitude: "144.750500", radius_meters: 150, label: "Main Site" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      put "/api/v1/admin/timekeeping_location_rules/policy",
        params: { enforcement: "flag", unavailable_action: "block" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      schedule!(ana, "2026-12-07", 540, 780)

      # The clock-in records a location check, but its decision is missing (punch evidence is append-only,
      # so the stored check is shaped at the source).
      allow(Timekeeping::Geofence).to receive(:evaluate).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).with(decision: nil)
      end
      inside = { status: "captured", latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 }
      travel_to(guam.local(2026, 12, 7, 9, 0)) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "nodec-in", site_id: @site.id, work_category_id: @category.id, location: inside }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
        @no_decision = response.parsed_body.dig("shift", "id")
      end
      TenantScope.with_company(company.id) do
        check = TimekeepingPunch.where(company_id: company.id, shift_id: @no_decision).first.metadata.fetch("location_check")
        expect(check).to include("decision" => nil)
      end
      travel_to(guam.local(2026, 12, 7, 13, 0)) { clock_out!(ana_user, ana_link, "nodec-out") }
      expect(shift_detail(@no_decision)["current_review_status"]).to eq("pending")
      expect(shift_detail(@no_decision)["auto_approved"]).to be(false)
    end

    it "keeps a linked client manager's shift pending, like any reviewer who needs another reviewer" do
      setup_team!
      ENV[DemoOutbound::ENV_KEY] = [ ENV[DemoOutbound::ENV_KEY], "cleo@p309.example" ].join(",")
      client_manager = create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
        name: "Cleo Client", clerk_id: "user_p309_client_mgr", email: "cleo@p309.example")
      CompanyAssignment.create!(user: client_manager, company: company)
      expect(Timekeeping::ClientAccess.manager?(client_manager, company)).to be(true)
      cleo_emp = make_employee("Cleo", "Client")
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: cleo_emp, subject_kind: "employee")
        assignment = TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: cleo_emp, review_group: @front,
          flexible_hours: true, version: 1, status: "active", assigned_by_user: org_admin, assigned_at: 10.days.ago)
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: @site, is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: @category)
        EmployeeWorkProfile.create!(company: company, employee: cleo_emp, effective_on: Date.new(2026, 1, 1), pay_basis: "hourly",
          overtime_status: "nonexempt", confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: 30.days.ago,
          notes: "Confirmed hourly profile", standard_weekly_hours: 40)
      end
      cleo_user, cleo_link = make_worker(cleo_emp, "user_p309_client_mgr_worker", user: client_manager)
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)

      travel_to(guam.local(2026, 12, 7, 9, 0)) { @cleo_shift = clock_in!(cleo_user, cleo_link, "cleo-in") }
      travel_to(guam.local(2026, 12, 7, 12, 0)) { clock_out!(cleo_user, cleo_link, "cleo-out") }
      expect(shift_detail(@cleo_shift)["current_review_status"]).to eq("pending")
      expect(shift_detail(@cleo_shift)["auto_approved"]).to be(false)
    end

    it "counts the elapsed shift, clock-in to clock-out including breaks, against the maximum (AIRE)" do
      setup_team!(flexible: [ cara ])
      cara_user, cara_link = make_worker(cara, "user_p309_cara_net")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)

      lunch = lambda do |day, key, out_h, out_m|
        travel_to(guam.local(2026, 12, day, 8, 0)) { @net = clock_in!(cara_user, cara_link, "#{key}-in") }
        travel_to(guam.local(2026, 12, day, 12, 0)) do
          post "/api/v1/employee/clock/breaks/start", params: { action_key: "#{key}-bs", break_type: "unpaid_meal" }.to_json,
            headers: worker_headers(cara_user, cara_link)
          expect(response).to have_http_status(:created), response.body
        end
        travel_to(guam.local(2026, 12, day, 12, 30)) do
          post "/api/v1/employee/clock/breaks/end", params: { action_key: "#{key}-be", fully_relieved: true }.to_json,
            headers: worker_headers(cara_user, cara_link)
          expect(response).to have_http_status(:ok), response.body
        end
        travel_to(guam.local(2026, 12, day, out_h, out_m)) { clock_out!(cara_user, cara_link, "#{key}-out") }
        @net
      end

      # 08:00-16:00 is exactly 8h elapsed (7h30m worked after the 30 minute unpaid meal): within 480 minutes.
      exactly = lunch.call(7, "net-ok", 16, 0)
      expect(shift_detail(exactly)["compensable_time"]["known_compensable_worked_seconds"]).to eq(27_000)
      expect(shift_detail(exactly)["auto_approved"]).to be(true)

      # 08:00-16:30 is 8h worked, under the maximum, but 8h30m elapsed with the lunch: it stays in review.
      over = lunch.call(8, "net-over", 16, 30)
      expect(shift_detail(over)["compensable_time"]["known_compensable_worked_seconds"]).to eq(28_800)
      expect(shift_detail(over)["auto_approved"]).to be(false)
      expect(shift_detail(over)["current_review_status"]).to eq("pending")

      # Net 7h46m worked, 8h16m elapsed: under the maximum by worked time, over it by the elapsed shift.
      net_under = lunch.call(9, "net-under", 16, 16)
      expect(shift_detail(net_under)["compensable_time"]["known_compensable_worked_seconds"]).to be < 28_800
      expect(shift_detail(net_under)["auto_approved"]).to be(false)
    end

    it "rounds the elapsed shift like every other interval, so a fraction of a second over the maximum stays in review" do
      setup_team!(flexible: [ cara ])
      cara_user, cara_link = make_worker(cara, "user_p309_cara_subsecond")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)

      shift_lasting = lambda do |day, seconds, key|
        start = guam.local(2026, 12, day, 8, 0)
        id = travel_to(start) { clock_in!(cara_user, cara_link, "#{key}-in") }
        travel_to(start + seconds, with_usec: true) { clock_out!(cara_user, cara_link, "#{key}-out") }
        TenantScope.with_company(company.id) do
          shift = TimekeepingShift.find(id)
          expect(shift.clocked_out_at.to_r - shift.clocked_in_at.to_r).to eq(seconds)
        end
        id
      end

      # 14,400.25 s rounds to exactly 240 minutes; 14,400.75 s rounds to one second over.
      expect(shift_detail(shift_lasting.call(7, 14_400.25r, "sub-ok"))["auto_approved"]).to be(true)
      over = shift_detail(shift_lasting.call(8, 14_400.75r, "sub-over"))
      expect(over["auto_approved"]).to be(false)
      expect(over["current_review_status"]).to eq("pending")
    end

    it "keeps auto-approval and review batches off for a legacy demo running as a migration rehearsal" do
      legacy = Company.create!(organization: organization, name: "Legacy Demo", payroll_environment: "migration_rehearsal",
        demo: false, test_workspace_purpose: "demo", migration_rehearsal_status: "ready",
        migration_rehearsal_created_by: org_admin, migration_rehearsal_created_at: 1.day.ago,
        migration_rehearsal_completed_at: 23.hours.ago,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p309-legacy" })
      expect(legacy.demo?).to be(true)
      TenantScope.with_company(legacy.id) do
        TimekeepingClockRule.create!(company: legacy, auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
        expect(Timekeeping::ClockRules.demo_gate?(legacy)).to be(false)
        expect(Timekeeping::ClockRules.available?(legacy)).to be(false)
        expect(Timekeeping::ClockRules.for(legacy)).to eq(Timekeeping::ClockRules::DEFAULT)
        expect(Timekeeping::ShiftReview.new.send(:review_batches_available?, legacy)).to be(false)
      end
      expect(Timekeeping::ClockRules.demo_gate?(company)).to be(true)
    end

    it "rolls back to a savepoint and leaves the shift pending when auto-approval raises an error during clock-out" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p309_ana_err")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 240)
      schedule!(ana, "2026-12-08", 540, 780)

      shift_id = nil
      travel_to(guam.local(2026, 12, 8, 9, 0)) { shift_id = clock_in!(ana_user, ana_link, "ana-err-in") }

      allow(AuditLog).to receive(:record!).and_wrap_original do |original, **kwargs|
        if kwargs[:action] == "timekeeping_shift_review#auto_approve"
          TimekeepingShiftReviewDecision.connection.execute("SELECT 1 / 0")
        else
          original.call(**kwargs)
        end
      end
      expect(Rails.error).to receive(:report).with(
        an_instance_of(ActiveRecord::StatementInvalid),
        handled: true,
        context: hash_including(company_id: company.id, shift_id: shift_id.to_i)
      )

      travel_to(guam.local(2026, 12, 8, 13, 0)) do
        out = clock_out!(ana_user, ana_link, "ana-err-out")
        expect(out["status"]).to eq("completed")
      end

      detail = shift_detail(shift_id)
      expect(detail["status"]).to eq("completed")
      expect(detail["current_review_status"]).to eq("pending")
      expect(detail["auto_approved"]).to be(false)
      expect(detail["decisions"]).to be_empty
    end
  end

  describe "reversible bulk approval batches (supervisor and admin)" do
    def create_shift!(employee, day, from_h, to_h)
      post "/api/v1/admin/timekeeping_team/staff_assisted_entries",
        params: {
          employee_id: employee.id, action_key: "entry-#{employee.id}-#{day}-#{SecureRandom.hex(4)}",
          clocked_in_at: iso(day, from_h), clocked_out_at: iso(day, to_h),
          reason: "Recorded shift", recovery_source: "missed_punch"
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.dig("shift", "id")
    end

    it "advertises batch undo only where review batches exist" do
      demo_roles = Timekeeping::RolesAccessGuide.payload(company: company, viewer: org_admin).fetch(:roles)
      real_roles = Timekeeping::RolesAccessGuide.payload(company: real_company, viewer: org_admin).fetch(:roles)
      supervisor_can = ->(roles) { roles.find { |role| role[:key] == "time_supervisor" }.fetch(:can) }
      expect(supervisor_can.call(demo_roles).join(" ")).to include("undo approval batches")
      expect(supervisor_can.call(real_roles).join(" ")).not_to include("undo approval batches")
      expect(supervisor_can.call(real_roles).join(" ")).to include("bulk approve")
    end

    it "does not append a second approval for a shift whose older approval still covers it by the legacy fingerprint" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      # A same-week neighbor makes the old every-neighbor hash differ from the current one.
      create_shift!(ana, 4, 9, 13)
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(s1)
        snapshot = Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: Time.current)
        expect(snapshot[:legacy_material_evidence_fingerprint]).not_to eq(snapshot[:material_evidence_fingerprint])
        TimekeepingShiftReviewDecision.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
          module_switch: shift.module_switch, review_group: @front, actor_user: org_admin, decision_number: 1, target_source_revision: 0,
          review_status: "approved", overtime_authorization_status: "not_applicable", compensable_worked_seconds: 14_400,
          reason: "Approved before this release", action_key: "legacy-approval-#{s1}", request_fingerprint: "a" * 64, decided_at: Time.current,
          metadata: { "material_evidence_fingerprint" => snapshot[:legacy_material_evidence_fingerprint] }
        )
      end
      expect(shift_detail(s1)["current_review_status"]).to eq("approved")

      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "legacy-fp-bulk", review_status: "approved", reason: "Again", items: [ bulk_item(s1) ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "bulk_review_refused", "saved" => 0)
      expect(response.parsed_body["refused"].sole).to include("shift_id" => s1.to_s, "code" => "shift_not_pending")
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: s1).count).to eq(1)
      end
    end

    it "replays a bulk request when the same numbers arrive as strings or with stray spaces" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      item = bulk_item(s1)
      first = { action_key: "canonical-bulk", review_status: "approved", reason: "Verified", items: [ item ] }
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: first.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["summary"]).to include("saved" => 1)
      batch_id = response.parsed_body.dig("batch", "id")

      retry_item = item.merge(
        expected_correction_revision: item[:expected_correction_revision].to_s,
        expected_decision_number: " #{item[:expected_decision_number]} ",
        expected_revision_token: " #{item[:expected_revision_token]} "
      )
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: first.merge(items: [ retry_item ]).to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("batch", "id")).to eq(batch_id)
      expect(response.parsed_body["summary"]).to include("saved" => 0, "replayed" => 1)
    end

    it "keeps a retry of a bulk action recorded before batches existed on the legacy path, with no linked batch" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      item = bulk_item(s1)
      payload = { action_key: "pre-upgrade-bulk", review_status: "approved", reason: "Verified", items: [ item ] }.to_json

      # Recorded the way the release before batches recorded it: one decision per shift, no batch.
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_return(false)
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("batch")
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_call_original

      post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("batch")
      expect(response.parsed_body["summary"]).to include("saved" => 0, "replayed" => 1, "refused" => 0)
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: s1).count).to eq(1)
      end
    end

    it "gives no batch to a shift a legacy bulk retry approves for the first time" do
      setup_team!
      items = [ bulk_item(create_shift!(ana, 3, 9, 13)), bulk_item(create_shift!(cara, 3, 9, 13)) ]
      bulk = lambda do |rows|
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "pre-upgrade-partial", review_status: "approved", reason: "Verified", items: rows }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).not_to have_key("batch")
        response.parsed_body["summary"]
      end

      # Only the first shift was saved before batches existed; the retry saves the second one.
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_return(false)
      expect(bulk.call(items.first(1))).to include("saved" => 1)
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_call_original
      expect(bulk.call(items)).to include("saved" => 1, "replayed" => 1, "refused" => 0)
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(company_id: company.id)).to be_empty
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id).pluck(:decision_source, :review_batch_id))
          .to eq([ [ "manual", nil ], [ "manual", nil ] ])
      end
    end

    it "saves a single send-back as a plain decision, with no batch" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions",
        params: bulk_item(s1).except(:shift_id).merge(action_key: "send-back-1", review_status: "needs_correction", reason: "Check the break").to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).not_to have_key("review_batch")
      expect(response.parsed_body["decision"]).to include("decision_source" => "manual", "review_status" => "needs_correction")
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(company_id: company.id)).to be_empty
      end
    end

    it "records the actor's current role on a bulk batch and its audit entry, not the role the request loaded" do
      setup_team!
      item = bulk_item(create_shift!(ana, 3, 9, 13))
      stale_actor = User.find(staff_reviewer.id)
      User.where(id: staff_reviewer.id).update_all(role: User.roles.fetch("org_admin"))
      expect(stale_actor.role).to eq("manager")

      TenantScope.with_company(company.id) do
        Timekeeping::ShiftReview.new.bulk_decide!(company: company, actor: stale_actor, action_key: "fresh-role",
          review_status: "approved", reason: "Verified", items: [ item ])
        batch = TimekeepingReviewBatch.where(company_id: company.id).sole
        expect(batch).to have_attributes(actor_user_id: staff_reviewer.id, actor_role: "org_admin")
        expect(AuditLog.where(action: "timekeeping_review_batch#create", record_id: batch.id).sole.metadata["actor_role"]).to eq("org_admin")
      end
    end

    it "saves nothing when one shift in a batch is stale, lists it without revision details, and saves the rest once it is unselected" do
      setup_team!
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: @back, user: supervisor_front, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      s_first = create_shift!(ana, 3, 9, 13)
      s_stale = create_shift!(ben, 3, 9, 13)
      first_item = bulk_item(s_first, user: supervisor_front, base: "supervisor")
      stale_item = bulk_item(s_stale, user: supervisor_front, base: "supervisor").merge(expected_revision_token: "0" * 64)
      payload = { action_key: "atomic-stale", review_status: "approved", reason: "Verified", items: [ first_item, stale_item ] }.to_json

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:conflict), response.body
      refusal_body = response.body
      expect(response.parsed_body).to include("code" => "bulk_review_refused", "requested" => 2, "saved" => 0)
      expect(response.parsed_body["refused"]).to match([
        { "shift_id" => s_stale.to_s, "code" => "stale_review_revision", "message" => a_string_including("Refresh") }
      ])
      # No edit or decision is newer, so it says the clock details changed, never "review evidence".
      expect(response.parsed_body["refused"].first["message"]).to eq(
        "This shift changed after you opened it: new clock, break or alert details came in. Refresh the list to see the latest before saving."
      )
      current_token = shift_detail(s_stale, user: org_admin)["source_revision"]["revision_token"]
      expect(refusal_body).not_to include(current_token)
      expect(refusal_body).not_to include("review_group_id")
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingReviewBatch.where(company_id: company.id).count).to eq(0)
        expect(AuditLog.where(company_id: company.id, action: [ "timekeeping_shift_review#decide", "timekeeping_review_batch#create" ])).to be_empty
      end
      expect(shift_detail(s_first)["current_review_status"]).to eq("pending")

      # Nothing was stored, so the same key re-checks and refuses again rather than replaying a half batch.
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.headers["X-Idempotent-Replay"]).to be_nil

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: { action_key: "atomic-stale-fixed", review_status: "approved", reason: "Verified", items: [ first_item ] }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["summary"]).to eq("requested" => 1, "saved" => 1, "replayed" => 0, "refused" => 0)
      expect(shift_detail(s_first)["current_review_status"]).to eq("approved")
      expect(shift_detail(s_stale)["current_review_status"]).to eq("pending")
    end

    it "saves a single approval as a 1-shift batch that can be undone for 15 minutes, never after" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      s2 = create_shift!(cara, 3, 9, 13)

      first_params = bulk_item(s1).except(:shift_id).merge(action_key: "single-1", review_status: "approved").to_json
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions", params: first_params, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      single = response.parsed_body
      expect(single.dig("decision", "decision_source")).to eq("bulk_batch")
      batch = single.fetch("review_batch")
      expect(batch).to include("requested_count" => 1, "saved_count" => 1, "refused_count" => 0, "reversible" => true,
        "status" => "active", "reason" => "Approved one shift in review.")
      expect(Time.iso8601(batch.fetch("undo_expires_at"))).to eq(Time.iso8601(batch.fetch("finalized_at")) + 15.minutes)
      # A single decision reads as a single review in the shift history, not a bulk one.
      expect(shift_detail(s1)["history"].select { |event| event["kind"] == "decision" }.sole)
        .to include("channel" => "review", "summary" => "Decision 1: approved")

      # A retry of the same request replays the decision and its batch.
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions", params: first_params, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("review_batch", "id")).to eq(batch["id"])
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(company_id: company.id).count).to eq(1)
      end

      # While clock rules are off the replay still returns the decision, but not its batch.
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_return(false)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions", params: first_params, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("decision", "id")).to eq(single.dig("decision", "id"))
      expect(response.parsed_body).not_to have_key("review_batch")
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_call_original

      travel 14.minutes
      post "/api/v1/admin/timekeeping_reviews/batches/#{batch['id']}/undo",
        params: { action_key: "undo-single-1", reason: "Approved the wrong shift" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["results"].sole).to include("shift_id" => s1.to_s, "outcome" => "reverted")
      expect(shift_detail(s1)["current_review_status"]).to eq("pending")

      # A reviewer still holding the pre-approval revision is told the approval was undone, not "already reviewed".
      stale_params = JSON.parse(first_params).merge("action_key" => "single-1-stale").to_json
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions", params: stale_params, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "stale_review_revision", "change" => "approval_undone", "changed_by" => org_admin.name)
      expect(response.parsed_body["error"]).to start_with("This shift changed after you opened it: #{org_admin.name} undid its approval at ")
      expect(response.parsed_body["error"]).to include("so it is back in Waiting")
      expect(response.parsed_body["error"]).not_to include("already reviewed")

      post "/api/v1/admin/timekeeping_reviews/shifts/#{s2}/decisions",
        params: bulk_item(s2).except(:shift_id).merge(action_key: "single-2", review_status: "approved").to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      late_batch_id = response.parsed_body.dig("review_batch", "id")

      travel 15.minutes + 1.second
      get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(org_admin)
      expect(response.parsed_body["batches"].find { |row| row["id"] == late_batch_id }).to include("reversible" => false)
      post "/api/v1/admin/timekeeping_reviews/batches/#{late_batch_id}/undo",
        params: { action_key: "undo-single-2", reason: "Too late" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "undo_window_expired")
      expect(response.parsed_body["error"]).to include("15 minutes")
      expect(shift_detail(s2)["current_review_status"]).to eq("approved")
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.find(late_batch_id)).to have_attributes(status: "active", undone_at: nil)
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: s2, decision_source: "batch_undo")).to be_empty
      end
    end

    it "never offers or allows undo for a batch converted from AIRE, and still says a missing batch is missing" do
      setup_team!
      converted = TenantScope.with_company(company.id) do
        TimekeepingReviewBatch.create!(
          company_id: company.id, module_switch: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::ShiftReview::SWITCH_KEY),
          actor_user_id: org_admin.id, actor_role: TimekeepingReviewBatch::CONVERTED_ACTOR_ROLE, review_status: "approved",
          reason: "Converted from AIRE review batch 1", action_key: "converted-batch-1", request_fingerprint: "c" * 64,
          status: "active", requested_count: 1, saved_count: 1, refused_count: 0, results_snapshot: [], finalized_at: Time.current,
          review_group_ids: Timekeeping::ShiftReview.assigned_review_group_ids_for(audience: :admin, company: company, actor: org_admin)
        )
      end
      expect(converted).not_to be_reversible

      get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["batches"].find { |row| row["id"] == converted.id.to_s }).to include("reversible" => false)

      post "/api/v1/admin/timekeeping_reviews/batches/#{converted.id}/undo",
        params: { action_key: "converted-undo", reason: "Try to undo AIRE's approval" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["code"]).to eq("batch_not_reversible")
      expect(TenantScope.with_company(company.id) { converted.reload.status }).to eq("active")

      post "/api/v1/admin/timekeeping_reviews/batches/#{converted.id + 1000}/undo",
        params: { action_key: "missing-undo", reason: "No such batch" }.to_json, headers: staff_headers(org_admin)
      expect(response.parsed_body["code"]).to eq("batch_not_found")
    end

    it "gives a reviewer outside a converted batch's groups the same answer as for a missing batch" do
      setup_team!
      converted = TenantScope.with_company(company.id) do
        TimekeepingReviewBatch.create!(
          company_id: company.id, module_switch: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::ShiftReview::SWITCH_KEY),
          actor_user_id: org_admin.id, actor_role: TimekeepingReviewBatch::CONVERTED_ACTOR_ROLE, review_status: "approved",
          reason: "Converted from AIRE review batch 2", action_key: "converted-batch-2", request_fingerprint: "d" * 64,
          status: "active", requested_count: 1, saved_count: 1, refused_count: 0, results_snapshot: [], finalized_at: Time.current,
          review_group_ids: [ @front.id ]
        )
      end
      answer = lambda do |user, batch_id, key|
        post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
          params: { action_key: key, reason: "Try to undo it" }.to_json, headers: staff_headers(user)
        [ response.status, response.parsed_body["code"], response.parsed_body["error"] ]
      end

      # Back group only: the converted batch covers Front.
      outside = answer.call(supervisor_back, converted.id, "outside-converted")
      missing = answer.call(supervisor_back, converted.id + 1000, "outside-missing")
      expect(outside).to eq(missing)
      expect(outside.second).to eq("batch_not_found")

      # In the batch's group: told plainly that it can't be undone.
      expect(answer.call(supervisor_front, converted.id, "inside-converted").second).to eq("batch_not_reversible")
      expect(TenantScope.with_company(company.id) { converted.reload.status }).to eq("active")
    end

    it "refuses to undo a bulk approval batch more than 15 minutes after it was saved" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 13)
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "late-bulk", review_status: "approved", reason: "Verified", items: [ bulk_item(s1) ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      batch_id = response.parsed_body.dig("batch", "id")

      travel 16.minutes
      post "/api/v1/admin/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "late-bulk-undo", reason: "Too late" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["code"]).to eq("undo_window_expired")
      expect(shift_detail(s1)["current_review_status"]).to eq("approved")
    end

    it "approves a full batch of 100 shifts in one transaction and refuses 101" do
      setup_team!
      shift_ids = (0...100).map do |index|
        day = 1 + (index / 2) / 10
        hour = 1 + ((index / 2) % 10) * 2
        create_shift!(index.even? ? ana : cara, day, hour, hour + 1)
      end
      items = shift_ids.map { |id| bulk_item(id) }
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "atomic-100", review_status: "approved", reason: "Verified all", items: items }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["summary"]).to eq("requested" => 100, "saved" => 100, "replayed" => 0, "refused" => 0)
      expect(response.parsed_body["batch"]).to include("saved_count" => 100, "refused_count" => 0, "reversible" => true)
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, decision_source: "bulk_batch").count).to eq(100)
      end

      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "atomic-101", review_status: "approved", reason: "Too many", items: items + [ bulk_item(shift_ids.first).merge(shift_id: "999999") ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "invalid_bulk_items", "error" => "Select between 1 and 100 shifts.")
    end

    it "redacts a refused row's revision details on replay once the reviewer has lost that row's review group" do
      setup_team!
      # Refused rows are stored only by a batch an earlier request left unfinished, which resumes row
      # by row; run this one on that path.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: @back, user: supervisor_front, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      s_front = create_shift!(ana, 3, 9, 13)
      s_back = create_shift!(ben, 3, 9, 13)
      stale_back = bulk_item(s_back, user: supervisor_front, base: "supervisor").merge(expected_revision_token: "0" * 64)
      payload = {
        action_key: "sup-refused-redact", review_status: "approved", reason: "Front team verified",
        items: [ bulk_item(s_front, user: supervisor_front, base: "supervisor"), stale_back ]
      }.to_json

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      refused = response.parsed_body["results"].find { |row| row["shift_id"] == s_back.to_s }
      expect(refused).to include("outcome" => "refused", "code" => "stale_review_revision")
      expect(refused.dig("details", "current_revision_token")).to be_present
      expect(response.parsed_body["results"].to_json).not_to include("review_group_id")

      # Still covering both groups: the replay shows the same refusal and its details.
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["results"].find { |row| row["shift_id"] == s_back.to_s }.dig("details", "current_revision_token")).to be_present

      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.find_by!(company_id: company.id, review_group_id: @back.id, user_id: supervisor_front.id)
          .update!(status: "revoked", revoked_at: Time.current, revoked_by_user: org_admin)
      end
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      redacted = response.parsed_body["results"].find { |row| row["shift_id"] == s_back.to_s }
      expect(redacted).to include("outcome" => "refused", "code" => "stale_review_revision", "details" => {})
      replay_body = response.body
      replay_results = response.parsed_body["results"]
      current_token = shift_detail(s_back, user: org_admin)["source_revision"]["revision_token"]
      expect(replay_body).not_to include(current_token)
      expect(replay_results.find { |row| row["shift_id"] == s_front.to_s }).to include("outcome" => "replayed")
    end

    it "refuses to replay a stored batch once the supervisor has lost a review group it covered" do
      setup_team!
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: @back, user: supervisor_front, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      get "/api/v1/supervisor/timekeeping_reviews", headers: staff_headers(supervisor_front)
      expect(response.parsed_body["review_batches_available"]).to be(true)

      s1 = create_shift!(ana, 3, 9, 13)
      payload = {
        action_key: "sup-replay-scope", review_status: "approved", reason: "Front team verified",
        items: [ bulk_item(s1, user: supervisor_front, base: "supervisor") ]
      }.to_json

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("summary", "saved")).to eq(1)
      batch_id = response.parsed_body.dig("batch", "id")

      # Still covered: the replay returns the stored batch without a second decision.
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")

      # Group A (Front) is taken away; group B (Back) stays.
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.find_by!(company_id: company.id, review_group_id: @front.id, user_id: supervisor_front.id)
          .update!(status: "revoked", revoked_at: Time.current, revoked_by_user: org_admin)
      end
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
      expect(response.body).not_to include("Front team verified")
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(id: batch_id).count).to eq(1)
        expect(TimekeepingShiftReviewDecision.where(shift_id: s1, decision_source: "bulk_batch").count).to eq(1)
      end
    end

    it "catches a revocation made outside the replaying request's query cache, with no write in that request" do
      setup_team!
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: @back, user: supervisor_front, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      s1 = create_shift!(ana, 3, 9, 13)
      payload = {
        action_key: "sup-cached-replay", review_status: "approved", reason: "Front team verified",
        items: [ bulk_item(s1, user: supervisor_front, base: "supervisor") ]
      }.to_json
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body

      # The revocation arrives on a path that leaves Active Record's query cache alone (raw SQL, as a
      # second connection's commit would), after the replaying request has already read its assignments.
      revoke_without_cache_invalidation = lambda do
        quoted = ActiveRecord::Base.connection
        quoted.raw_connection.exec(<<~SQL)
          UPDATE timekeeping_review_group_reviewers
          SET status = 'revoked', revoked_at = now(), revoked_by_user_id = #{org_admin.id}
          WHERE company_id = #{company.id} AND review_group_id = #{@front.id} AND user_id = #{supervisor_front.id}
        SQL
      end
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:replay_bulk_result).and_wrap_original do |original, *args, **kwargs|
        # The same read, cached for the rest of this request, as the one the replay would reuse.
        ActiveRecord::Base.cache do
          Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: supervisor_front)
          revoke_without_cache_invalidation.call
          expect(Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: supervisor_front)).to include(@front.id)
        end
        original.call(*args, **kwargs)
      end

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
    end

    it "checks current review groups when another request finalized the batch first" do
      setup_team!
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: @back, user: supervisor_front, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      s1 = create_shift!(ana, 3, 9, 13)
      payload = {
        action_key: "sup-concurrent-replay", review_status: "approved", reason: "Front team verified",
        items: [ bulk_item(s1, user: supervisor_front, base: "supervisor") ]
      }.to_json

      # Only a batch an earlier request left unfinished still runs row by row (an atomic batch commits
      # in one transaction, so no other request can finalize it first): run this one on that path.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      # Group A (Front) is taken away after this request approved the shift but before it
      # finalizes, and a concurrent request has finalized the same batch.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:finalize_review_batch!).and_wrap_original do |original, *args, **kwargs|
        TenantScope.with_company(company.id) do
          TimekeepingReviewGroupReviewer.find_by!(company_id: company.id, review_group_id: @front.id, user_id: supervisor_front.id)
            .update!(status: "revoked", revoked_at: Time.current, revoked_by_user: org_admin)
        end
        batch, = original.call(*args, **kwargs)
        [ batch, true ]
      end

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
      expect(response.body).not_to include("Front team verified")
    end

    it "lets a supervisor bulk approve eligible shifts, repeat idempotently, undo untouched shifts while preserving newer decisions/corrections/locks, and enforces group, self-review, pay-redaction, and impersonation rules" do
      setup_team!
      # Link Sam Supervisor to sam_emp so self-review exclusion is tested.
      make_worker(sam_emp, "user_p309_sam_batch", user: supervisor_front)

      s1 = create_shift!(ana, 3, 9, 13)
      s2 = create_shift!(cara, 3, 9, 13)
      # Use Dec 6 (next Sunday workweek) for s3 so correcting s3 does not invalidate s1's workweek fingerprint.
      s3 = create_shift!(ana, 6, 9, 13)
      s_self = create_shift!(sam_emp, 4, 9, 13)
      s_other_group = create_shift!(ben, 4, 9, 13)
      s_already_approved = create_shift!(cara, 4, 9, 13)

      # Pre-approve s_already_approved so bulk approval skips it cleanly.
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s_already_approved}/decisions",
        params: bulk_item(s_already_approved).except(:shift_id).merge(
          action_key: "pre-approve", review_status: "approved", reason: "Pre-approved"
        ).to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)

      # The supervisor workspace refuses Sign in as and View as sessions outright.
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: { action_key: "sup-imp-1", review_status: "approved", reason: "No", items: [ bulk_item(s1, user: supervisor_front, base: "supervisor") ] }.to_json,
        headers: impersonated_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")

      # A Sign in as staff session can read batches but never bulk approve or undo one.
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "admin-imp-1", review_status: "approved", reason: "No", items: [ bulk_item(s1) ] }.to_json,
        headers: impersonated_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
      post "/api/v1/admin/timekeeping_reviews/batches/1/undo",
        params: { action_key: "admin-imp-undo-1", reason: "No" }.to_json,
        headers: impersonated_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
      # The list names reviewers and reasons, so Sign in as is refused there too.
      get "/api/v1/admin/timekeeping_reviews/batches", headers: impersonated_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      # Supervisor bulk approves 3 eligible shifts + 3 ineligible (self, out-of-group, already approved):
      # the batch is all or nothing, so nothing is saved and the 3 refusals are listed.
      eligible_items = [
        bulk_item(s1, user: supervisor_front, base: "supervisor"),
        bulk_item(s2, user: supervisor_front, base: "supervisor"),
        bulk_item(s3, user: supervisor_front, base: "supervisor")
      ]
      mixed_items = eligible_items + [
        bulk_item(s_self, user: supervisor_front, base: "supervisor"),
        bulk_item(s_other_group, user: org_admin, base: "admin"),
        bulk_item(s_already_approved, user: supervisor_front, base: "supervisor")
      ]
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: { action_key: "sup-batch-mixed", review_status: "approved", reason: "Front team shifts verified", items: mixed_items }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:conflict), response.body
      refusal = response.parsed_body
      expect(refusal).to include("code" => "bulk_review_refused", "requested" => 6, "saved" => 0)
      refused_codes = refusal["refused"].to_h { |r| [ r["shift_id"], r["code"] ] }
      expect(refused_codes).to eq(
        s_self => "self_review_forbidden", s_other_group => "review_group_unauthorized", s_already_approved => "shift_not_pending"
      )
      TenantScope.with_company(company.id) do
        expect(TimekeepingReviewBatch.where(company_id: company.id, action_key: "sup-batch-mixed")).to be_empty
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: [ s1, s2, s3 ])).to be_empty
      end

      bulk_payload = {
        action_key: "sup-batch-1",
        review_status: "approved",
        reason: "Front team shifts verified",
        items: eligible_items
      }
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: bulk_payload.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body

      body = response.parsed_body
      expect(body["summary"]).to eq("requested" => 3, "saved" => 3, "replayed" => 0, "refused" => 0)
      outcomes = body["results"].index_by { |r| r["shift_id"] }
      expect(outcomes[s1]).to include("outcome" => "saved", "review_status" => "approved")
      expect(outcomes[s2]).to include("outcome" => "saved", "review_status" => "approved")
      expect(outcomes[s3]).to include("outcome" => "saved", "review_status" => "approved")

      # Zero pay/wage fields leaked in supervisor batch payload.
      expect(response.body).not_to include("pay_basis", "overtime_status", "standard_weekly_hours")

      batch_id = body.dig("batch", "id")
      expect(batch_id).to be_present
      expect(body["batch"]).to include(
        "status" => "active",
        "reversible" => true,
        "actor_name" => "Sam Supervisor",
        "saved_count" => 3,
        "refused_count" => 0
      )

      # Newer evidence arrives on s2 (newer decision by Rita) and s3 (newer correction by Rosa).
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s2}/decisions",
        params: bulk_item(s2, user: staff_reviewer).except(:shift_id).merge(
          action_key: "newer-dec-s2", review_status: "denied", reason: "Duplicate shift reported"
        ).to_json,
        headers: staff_headers(staff_reviewer)
      expect(response).to have_http_status(:created), response.body

      post "/api/v1/admin/timekeeping_reviews/shifts/#{s3}/corrections",
        params: bulk_item(s3, user: org_admin).except(:shift_id).merge(
          action_key: "newer-corr-s3", corrected_clocked_in_at: iso(6, 9), corrected_clocked_out_at: iso(6, 12, 30),
          reason: "Left 30m early"
        ).to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body

      # Repeating the same bulk approve with the same idempotency key returns the original batch
      # result as replayed WITHOUT creating duplicate decisions or overwriting s2/s3!
      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: bulk_payload.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body["summary"]).to eq("requested" => 3, "saved" => 0, "replayed" => 3, "refused" => 0)
      expect(shift_detail(s2)["current_review_status"]).to eq("denied")
      expect(shift_detail(s3)["source_revision"]["correction_revision"]).to eq(1)

      # Out-of-group supervisor (Back only) cannot see or undo Front's batch!
      get "/api/v1/supervisor/timekeeping_reviews/batches", headers: staff_headers(supervisor_back)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["batches"]).to be_empty

      post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "back-undo", reason: "Not my group" }.to_json,
        headers: staff_headers(supervisor_back)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

      # Front supervisor sees the batch in list, after the 1-shift batch the admin's single pre-approval saved.
      get "/api/v1/supervisor/timekeeping_reviews/batches", headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok)
      listed = response.parsed_body["batches"]
      expect(listed.first["id"]).to eq(batch_id)
      expect(listed.drop(1).map { |b| [ b["requested_count"], b["actor_name"] ] }).to eq([ [ 1, "Rosa Admin" ] ])

      # Sign in as is refused on undo too.
      post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "imp-undo", reason: "No" }.to_json,
        headers: impersonated_headers(supervisor_front)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")

      # Front supervisor undoes the batch:
      # - s1 (untouched) returns to pending via append-only batch_undo decision.
      # - s2 (newer decision by Rita Reviewer) is preserved untouched.
      # - s3 (newer correction by Rosa Admin) is preserved untouched.
      post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "undo-batch-1", reason: "Need to verify meal breaks first" }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body

      undo_body = response.parsed_body
      expect(undo_body["already_undone"]).to be(false)
      expect(undo_body["summary"]).to eq("total" => 3, "reverted" => 1, "preserved" => 2)
      undo_outcomes = undo_body["results"].index_by { |r| r["shift_id"] }
      expect(undo_outcomes[s1]).to include("outcome" => "reverted", "review_status" => "pending", "decision_number" => 2)
      expect(undo_outcomes[s2]).to include("outcome" => "preserved", "code" => "newer_decision_exists")
      expect(undo_outcomes[s2]["newer_decision"]).to include("actor_name" => "Rita Reviewer", "review_status" => "denied")
      expect(undo_outcomes[s3]).to include("outcome" => "preserved", "code" => "newer_correction_exists")
      expect(undo_outcomes[s3]["newer_correction"]).to include("actor_name" => "Rosa Admin", "revision_number" => 1)

      # Original batch decision on s1 is NEVER deleted/mutated; decision #2 is append-only batch_undo!
      s1_detail = shift_detail(s1, user: supervisor_front, base: "supervisor")
      expect(s1_detail["current_review_status"]).to eq("pending")
      expect(s1_detail["current_decision"]).to be_nil
      expect(s1_detail["decisions"].map { |d| [ d["decision_number"], d["review_status"], d["decision_source"], d["actor_name"] ] }).to eq([
        [ 1, "approved", "bulk_batch", "Sam Supervisor" ],
        [ 2, "pending", "batch_undo", "Sam Supervisor" ]
      ])
      expect(s1_detail["history"].last).to include("kind" => "decision", "channel" => "batch_undo", "actor" => "Sam Supervisor")

      # Undone shift s1 is cleanly held by NativeDayProjection (pending, NOT approved and NOT denied).
      s1_projection = TenantScope.with_company(company.id) do
        subject_id = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id).id
        Timekeeping::NativeDayProjection.new.project_subject_days!(
          company: company, actor: org_admin, clock_subject_id: subject_id,
          start_date: Date.new(2026, 12, 3), end_date: Date.new(2026, 12, 3), persist: false
        )
      end
      expect(s1_projection.projected_days).to be_empty
      expect(s1_projection.held_days.fetch(Date.new(2026, 12, 3))).to include(work_date: Date.new(2026, 12, 3), status: "held_unapproved", hold_reasons: [ "pending" ])

      # Newer decision on s1 AFTER undo is preserved if undo is repeated!
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/decisions",
        params: bulk_item(s1, user: org_admin).except(:shift_id).merge(
          action_key: "after-undo-approve", review_status: "approved", reason: "Re-verified after undo"
        ).to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)

      # Repeating undo with SAME action_key replays cleanly without touching s1's decision #3.
      post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "undo-batch-1", reason: "Need to verify meal breaks first" }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(shift_detail(s1)["current_review_status"]).to eq("approved")
      expect(shift_detail(s1)["decisions"].size).to eq(3)

      # Repeating undo with a NEW action_key is also idempotent and preserves decision #3.
      post "/api/v1/supervisor/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "undo-batch-1-again", reason: "Retry" }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["already_undone"]).to be(true)
      expect(shift_detail(s1)["current_review_status"]).to eq("approved")
      expect(shift_detail(s1)["decisions"].size).to eq(3)

      # Audit logs captured batch creation and batch undo.
      TenantScope.with_company(company.id) do
        create_audit = AuditLog.where(company_id: company.id, action: "timekeeping_review_batch#create", record_id: batch_id.to_i).sole
        expect(create_audit.metadata).to include("batch_id" => batch_id.to_i, "saved_count" => 3, "refused_count" => 0)
        undo_audit = AuditLog.where(company_id: company.id, action: "timekeeping_review_batch#undo").sole
        expect(undo_audit.metadata).to include("batch_id" => batch_id.to_i, "reverted_count" => 1, "preserved_count" => 2)
      end
    end

    it "preserves shifts in a locked period when undoing an admin bulk approval batch and returns 404 when Phone clock is off" do
      setup_team!
      s_locked = create_shift!(ana, 3, 9, 13)
      s_open_period = create_shift!(ana, 6, 9, 13)

      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: {
          action_key: "admin-batch-lock-test",
          review_status: "approved",
          reason: "Batch approve",
          items: [ bulk_item(s_locked), bulk_item(s_open_period) ]
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      batch_id = response.parsed_body.dig("batch", "id")

      # Lock Dec 1..Dec 4 after the batch was created.
      post "/api/v1/admin/timekeeping_period_locks",
        params: { action_key: "lock-dec-1-4", starts_on: "2026-12-01", ends_on: "2026-12-04", reason: "Closed for payroll" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body

      post "/api/v1/admin/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "undo-locked-batch", reason: "Reopen unlocked shifts" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body

      outcomes = response.parsed_body["results"].index_by { |r| r["shift_id"] }
      expect(outcomes[s_locked]).to include("outcome" => "preserved", "code" => "period_locked")
      expect(outcomes[s_open_period]).to include("outcome" => "reverted", "review_status" => "pending")
      expect(shift_detail(s_locked)["current_review_status"]).to eq("approved")
      expect(shift_detail(s_open_period)["current_review_status"]).to eq("pending")

      # Dark-gated 404 when Phone clock is off.
      get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end

    it "filters supervisor batch history in SQL past 60 newer out-of-group batches and exposes distinct created_at and finalized_at" do
      setup_team!
      s_front = create_shift!(ana, 3, 9, 13)

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: {
          action_key: "front-batch-visible",
          review_status: "approved",
          reason: "Front team shift verified",
          items: [ bulk_item(s_front, user: supervisor_front, base: "supervisor") ]
        }.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      front_batch_id = response.parsed_body.dig("batch", "id")

      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        # Create 65 newer batches in Back (past RECENT_BATCHES_LIMIT * 3 = 60) plus 1 mixed-group batch.
        65.times do |idx|
          created = guam.local(2026, 12, 7, 10, 0, 0) + idx.seconds
          TimekeepingReviewBatch.create!(
            company: company,
            module_switch: activation,
            actor_user: supervisor_back,
            actor_role: supervisor_back.role,
            review_status: "approved",
            reason: "Back batch #{idx}",
            action_key: "back-batch-#{idx}",
            request_fingerprint: Digest::SHA256.hexdigest("back-batch-#{idx}"),
            status: "active",
            requested_count: 1,
            saved_count: 1,
            refused_count: 0,
            review_group_ids: [ @back.id ],
            results_snapshot: [],
            created_at: created,
            updated_at: created,
            finalized_at: created + 5.seconds
          )
        end

        mixed_created = guam.local(2026, 12, 7, 12, 0, 0)
        TimekeepingReviewBatch.create!(
          company: company,
          module_switch: activation,
          actor_user: org_admin,
          actor_role: org_admin.role,
          review_status: "approved",
          reason: "Mixed batch",
          action_key: "mixed-batch",
          request_fingerprint: Digest::SHA256.hexdigest("mixed-batch"),
          status: "active",
          requested_count: 2,
          saved_count: 2,
          refused_count: 0,
          review_group_ids: [ @front.id, @back.id ].sort,
          results_snapshot: [],
          created_at: mixed_created,
          updated_at: mixed_created,
          finalized_at: mixed_created + 5.seconds
        )
      end

      get "/api/v1/supervisor/timekeeping_reviews/batches", headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      front_batches = response.parsed_body["batches"]
      expect(front_batches.map { |b| b["id"] }).to eq([ front_batch_id ])
      expect(front_batches.first["created_at"]).to be_present
      expect(front_batches.first["finalized_at"]).to be_present

      get "/api/v1/supervisor/timekeeping_reviews/batches", headers: staff_headers(supervisor_back)
      expect(response).to have_http_status(:ok), response.body
      back_batches = response.parsed_body["batches"]
      expect(back_batches.size).to eq(Timekeeping::ShiftReview::RECENT_BATCHES_LIMIT)
      expect(back_batches.all? { |b| b["review_group_ids"] == [ @back.id ] }).to be(true)
      newest_back = back_batches.first
      expect(newest_back["created_at"]).to eq(guam.local(2026, 12, 7, 10, 1, 4).iso8601)
      expect(newest_back["finalized_at"]).to eq(guam.local(2026, 12, 7, 10, 1, 9).iso8601)
    end

    it "returns a replayed snapshot with X-Idempotent-Replay when a duplicate bulk request collides on RecordNotUnique" do
      setup_team!
      s_dup = create_shift!(ana, 3, 9, 13)
      payload = {
        action_key: "dup-collision-batch-1",
        review_status: "approved",
        reason: "Approve shift",
        items: [ bulk_item(s_dup, user: supervisor_front, base: "supervisor") ]
      }

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: payload.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to be_nil
      batch_id = response.parsed_body.dig("batch", "id")

      # Simulate a concurrent duplicate whose pre-insert SELECT missed the row
      # and whose INSERT collided on the unique (company_id, action_key) index.
      allow(TimekeepingReviewBatch).to receive(:where).and_wrap_original do |original, *args, **kwargs|
        rel = original.call(*args, **kwargs)
        if kwargs[:action_key] == "dup-collision-batch-1" && !@collision_injected
          @collision_injected = true
          TimekeepingReviewBatch.none
        else
          rel
        end
      end
      expect_any_instance_of(Timekeeping::ShiftReview).not_to receive(:decide_shift!)

      post "/api/v1/supervisor/timekeeping_reviews/bulk_decisions",
        params: payload.to_json,
        headers: staff_headers(supervisor_front)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("batch", "id")).to eq(batch_id)
      expect(response.parsed_body["summary"]).to eq("requested" => 1, "saved" => 0, "replayed" => 1, "refused" => 0)
    end
  end

  # W-B3: Guam minors rule (19 GCA § 11106(d)) and the confirmed-exempt lift of
  # the adult 5-hour meal flag (22 GCA § 3107(c)) reach auto-approval and the
  # review list. Synthetic workers only.
  describe "Guam minors break rule and confirmed exempt meal rule" do
    def flexible_worker!(first, last, traits: [], dob: nil, profile: nil)
      employee = TenantScope.with_company(company.id) do
        create(:employee, *traits, company: company, department: nil, first_name: first, last_name: last,
          email: "#{first.downcase}.#{last.downcase}@p309.example", date_of_birth: dob)
      end
      ENV[DemoOutbound::ENV_KEY] = [ ENV[DemoOutbound::ENV_KEY], employee.email ].join(",")
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: employee, subject_kind: "employee")
        assignment = TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: employee, review_group: @front,
          flexible_hours: true, version: 1, status: "active", assigned_by_user: org_admin, assigned_at: 10.days.ago
        )
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: @site, is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: @category)
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 1, 1), confirmed_by: org_admin, **profile) if profile
      end
      user, link = make_worker(employee, "user_wb3_#{first.downcase}")
      [ employee, user, link ]
    end

    def worked_shift!(user, link, key, from, to, meal: nil)
      shift_id = nil
      travel_to(from) { shift_id = clock_in!(user, link, "#{key}-in") }
      if meal
        travel_to(meal.first) do
          post "/api/v1/employee/clock/breaks/start", params: { action_key: "#{key}-bs", break_type: "unpaid_meal" }.to_json,
            headers: worker_headers(user, link)
          expect(response).to have_http_status(:created), response.body
        end
        travel_to(meal.last) do
          post "/api/v1/employee/clock/breaks/end", params: { action_key: "#{key}-be", fully_relieved: true }.to_json,
            headers: worker_headers(user, link)
          expect(response).to have_http_status(:ok), response.body
        end
      end
      travel_to(to) { clock_out!(user, link, "#{key}-out") }
      shift_detail(shift_id)
    end

    it "auto-approves a confirmed exempt worker's long day without a meal and keeps every other profile flagged" do
      setup_team!
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600)

      _, exempt_user, exempt_link = flexible_worker!("Ezra", "Exempt", traits: [ :salary ], profile: {})
      exempt = worked_shift!(exempt_user, exempt_link, "wb3-exempt", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 16, 30))
      expect(exempt).to include("current_review_status" => "approved", "auto_approved" => true, "has_exceptions" => false)
      expect(exempt["policy_summary"]).to include("meal_required" => false, "meal_rule_exempt" => true, "minor_break_missing" => false)

      flagged = {
        "unconfirmed exempt" => [ "Uma", [ :salary ], { confirmation_status: "needs_confirmation" } ],
        "needs review" => [ "Nia", [ :salary ], { overtime_status: "needs_review", exemption_category: nil, exemption_reason: nil } ],
        "hourly nonexempt" => [ "Hale", [], {} ],
        "no work profile" => [ "Moe", [], nil ]
      }
      flagged.each_with_index do |(label, (first, traits, profile)), index|
        _, user, link = flexible_worker!(first, "Worker", traits: traits, profile: profile)
        day = 8 + index
        detail = worked_shift!(user, link, "wb3-#{first.downcase}", guam.local(2026, 12, day, 8, 0), guam.local(2026, 12, day, 14, 0))
        expect(detail).to include("current_review_status" => "pending", "auto_approved" => false, "has_exceptions" => true), label
        expect(detail["policy_summary"]).to include("meal_required" => true, "meal_rule_exempt" => false), label
      end
    end

    it "keeps a minor past 4 continuous hours in review, and approves 4 hours exactly or a day split by a 30-minute meal" do
      setup_team!
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600)
      _, user, link = flexible_worker!("Kai", "Minor", dob: Date.new(2010, 3, 1), profile: {})

      exact = worked_shift!(user, link, "wb3-kai-4h", guam.local(2026, 12, 7, 9, 0, 0), guam.local(2026, 12, 7, 13, 0, 0))
      expect(exact).to include("auto_approved" => true, "has_exceptions" => false)
      expect(exact["policy_summary"]).to include("minor_rule_applies" => true, "minor_break_missing" => false)

      over = worked_shift!(user, link, "wb3-kai-over", guam.local(2026, 12, 9, 9, 0, 0), guam.local(2026, 12, 9, 13, 0, 1))
      expect(over).to include("current_review_status" => "pending", "auto_approved" => false, "has_exceptions" => true)
      expect(over["policy_summary"]).to include("minor_break_required" => true, "minor_break_missing" => true,
        "meal_required" => false)

      # Days apart, so no two shifts form a split shift.
      split = worked_shift!(user, link, "wb3-kai-split", guam.local(2026, 12, 11, 8, 0), guam.local(2026, 12, 11, 16, 30),
        meal: [ guam.local(2026, 12, 11, 12, 0), guam.local(2026, 12, 11, 12, 30) ])
      expect(split).to include("auto_approved" => true, "has_exceptions" => false)
      expect(split["policy_summary"]).to include("minor_break_required" => true, "minor_break_missing" => false)

      # The review list carries the same flag the supervisor page reads.
      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body["shifts"].find { |item| item["id"] == over["id"] }
      expect(row).to include("has_exceptions" => true)
      expect(row["policy_summary"]).to include("minor_break_missing" => true)
    end

    it "keeps the minors rule for a minor with a confirmed exempt profile" do
      setup_team!
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600)
      _, user, link = flexible_worker!("Ivy", "Young", traits: [ :salary ], dob: Date.new(2010, 3, 1), profile: {})

      detail = worked_shift!(user, link, "wb3-ivy", guam.local(2026, 12, 7, 8, 0), guam.local(2026, 12, 7, 14, 0))
      expect(detail).to include("current_review_status" => "pending", "has_exceptions" => true)
      expect(detail["policy_summary"]).to include("minor_break_missing" => true, "meal_required" => true, "meal_rule_exempt" => false)
    end
  end

  # Piece 1c: the server refuses to approve a shift with a long break nobody
  # settled, or one the system closed that nobody corrected, on every path.
  describe "approving a shift with something unsettled" do
    def create_shift!(employee, day, from_h, to_h)
      post "/api/v1/admin/timekeeping_team/staff_assisted_entries",
        params: {
          employee_id: employee.id, action_key: "entry-#{employee.id}-#{day}-#{SecureRandom.hex(4)}",
          clocked_in_at: iso(day, from_h), clocked_out_at: iso(day, to_h),
          reason: "Recorded shift", recovery_source: "missed_punch"
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.dig("shift", "id")
    end

    # A lunch that ran past its limit, saved paid with its long-break flag, as LongBreakRule saves it.
    def add_long_break!(shift_id, day, from, to, flagged_at: nil)
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        started_at = guam.local(2026, 12, day, *from)
        ended_at = guam.local(2026, 12, day, *to)
        brk = TimekeepingBreak.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
          module_switch: shift.module_switch, actor_user: org_admin, capture_channel: "manual_recovery",
          break_type: "unpaid_meal", status: "completed", paid: true, qualifying_unpaid_meal: false, fully_relieved: nil,
          started_at: started_at, ended_at: ended_at, start_work_date: shift.clock_in_work_date, end_work_date: shift.clock_in_work_date,
          workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam", minimum_unpaid_meal_seconds: 1800,
          start_action_key: "p1c-brk-s-#{SecureRandom.hex(4)}", end_action_key: "p1c-brk-e-#{SecureRandom.hex(4)}",
          duration_seconds: TimekeepingBreak.actual_interval_seconds(started_at, ended_at)
        )
        TimekeepingShiftException.new(
          company: company, clock_subject: shift.clock_subject, employee_id: brk.employee_id, shift: shift,
          module_switch: shift.module_switch, actor_user: org_admin, exception_type: "long_break_review",
          authority_kind: "worker_report", capture_channel: "manual_recovery",
          work_date: brk.start_work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
          reason: "Break was longer than its limit", evidence_summary: "Long-break rule",
          recorded_at: flagged_at || ended_at, client_action_key: "p1c-lbr-#{brk.id}",
          metadata: { "break_id" => brk.id, "open_seconds" => brk.duration_seconds, "threshold_seconds" => 5400,
                      "worker_answer" => "none", "worker_said_relieved" => false }
        ).save!(validate: false)
        brk
      end
    end

    def close_automatically!(shift_id)
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        TimekeepingShiftAutoClosure.create!(company: company, clock_subject: shift.clock_subject, shift: shift, prior_status: "working",
          threshold_seconds: 12 * 3600, original_clocked_in_at: shift.clocked_in_at, closed_at: shift.clocked_out_at,
          detected_at: Time.current, worked_seconds: shift.worked_seconds, reason: "Open 12 hours without a clock-out")
      end
    end

    def decide!(shift_id, status:, key:, reason: "Checked the shift")
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
        params: bulk_item(shift_id).except(:shift_id).merge(action_key: key, review_status: status, reason: reason).to_json,
        headers: staff_headers(org_admin)
    end

    def correct!(shift_id, day, from_h, to_h, key:, status: :created, user: org_admin, base: "admin", **extra)
      post "/api/v1/#{base}/timekeeping_reviews/shifts/#{shift_id}/corrections",
        params: bulk_item(shift_id, user: user, base: base).except(:shift_id).merge(
          action_key: key, corrected_clocked_in_at: iso(day, from_h), corrected_clocked_out_at: iso(day, to_h),
          reason: "Checked with the worker"
        ).merge(extra).to_json,
        headers: staff_headers(user)
      expect(response).to have_http_status(status), response.body
    end

    def bulk!(key, shift_ids)
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: key, review_status: "approved", reason: "Verified", items: shift_ids.map { |id| bulk_item(id) } }.to_json,
        headers: staff_headers(org_admin)
    end

    def saved_for(shift_id)
      TenantScope.with_company(company.id) do
        { decisions: TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift_id).count,
          batches: TimekeepingReviewBatch.where(company_id: company.id).count }
      end
    end

    let(:long_break_words) do
      "This shift has a long break nobody has settled. Open the shift and either enter the real lunch time " \
        "or choose Keep this break paid, then approve it."
    end

    it "refuses a single approval with a long break nobody settled, saves nothing, and still lets it be sent back or denied" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 15)
      brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])

      decide!(s1, status: "approved", key: "p1c-single")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "unsettled_long_break", "error" => long_break_words)
      expect(response.parsed_body["unsettled_break_ids"]).to eq([ brk.id.to_s ])
      expect(saved_for(s1)).to eq(decisions: 0, batches: 0)
      expect(shift_detail(s1)).to include("current_review_status" => "pending")
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.find(s1).worked_seconds).to eq(6 * 3600)
        expect(brk.reload).to have_attributes(paid: true, status: "completed")
      end

      decide!(s1, status: "needs_correction", key: "p1c-send-back", reason: "Tell me the real lunch")
      expect(response).to have_http_status(:created), response.body
      decide!(s1, status: "denied", key: "p1c-deny", reason: "Not a real shift")
      expect(response).to have_http_status(:created), response.body
      expect(shift_detail(s1)["current_review_status"]).to eq("denied")
    end

    it "approves once a real lunch time is saved inside the break" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 15)
      brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
      correct!(s1, 3, 9, 15, key: "p1c-real-lunch", unpaid_meal_intervals: [
        { started_at: guam.local(2026, 12, 3, 11, 0).iso8601(6), ended_at: guam.local(2026, 12, 3, 11, 30).iso8601(6),
          source_break_id: brk.id, relief_basis: "confirmed_with_worker" }
      ])
      decide!(s1, status: "approved", key: "p1c-after-lunch")
      expect(response).to have_http_status(:created), response.body
      expect(shift_detail(s1)["current_review_status"]).to eq("approved")
    end

    # A correction saved before "Keep this break paid" answers were recorded has no
    # kept_paid_break_ids in its metadata: the old one-break rule reads only those.
    def save_correction_before_answers_were_recorded!(...)
      RSpec::Mocks.with_temporary_scope do
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:kept_paid_correction_metadata).and_return({})
        correct!(...)
      end
    end

    it "approves the only flagged break once a correction saved after the flag, before answers were recorded, keeps it paid, but not two flagged breaks" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 15)
      add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
      save_correction_before_answers_were_recorded!(s1, 3, 9, 15, key: "p1c-keep-paid")
      decide!(s1, status: "approved", key: "p1c-kept-paid")
      expect(response).to have_http_status(:created), response.body

      s2 = create_shift!(cara, 3, 8, 18)
      add_long_break!(s2, 3, [ 10, 0 ], [ 11, 45 ])
      add_long_break!(s2, 3, [ 14, 0 ], [ 15, 45 ])
      correct!(s2, 3, 8, 18, key: "p1c-keep-paid-two")
      decide!(s2, status: "approved", key: "p1c-two-breaks")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "unsettled_long_break")
      expect(response.parsed_body["error"]).to eq(
        "This shift has 2 long breaks nobody has settled. Open the shift and, for each one, " \
        "enter the real lunch time or keep it paid, then approve it."
      )
      expect(saved_for(s2)[:decisions]).to eq(0)
    end

    it "refuses a single approval of a shift the system closed until someone enters the real clock-out" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 21)
      close_automatically!(s1)

      decide!(s1, status: "approved", key: "p1c-auto-close")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include(
        "code" => "uncorrected_auto_closure",
        "error" => "Nobody clocked this shift out, so the system closed it at the 12-hour mark. " \
                   "Open the shift, enter the real clock-out time, then approve it."
      )
      expect(saved_for(s1)).to eq(decisions: 0, batches: 0)

      correct!(s1, 3, 9, 17, key: "p1c-real-out")
      decide!(s1, status: "approved", key: "p1c-auto-close-fixed")
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses a whole bulk approval when one shift is unsettled, as it refuses any other shift, and saves none of it" do
      setup_team!
      clean = create_shift!(ana, 3, 9, 13)
      unsettled = create_shift!(cara, 3, 9, 15)
      add_long_break!(unsettled, 3, [ 11, 0 ], [ 12, 45 ])
      closed = create_shift!(sam_emp, 3, 9, 21)
      close_automatically!(closed)

      bulk!("p1c-bulk", [ clean, unsettled, closed ])
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "bulk_review_refused", "requested" => 3, "saved" => 0)
      expect(response.parsed_body["refused"]).to contain_exactly(
        { "shift_id" => unsettled.to_s, "code" => "unsettled_long_break", "message" => long_break_words },
        a_hash_including("shift_id" => closed.to_s, "code" => "uncorrected_auto_closure")
      )
      expect(saved_for(clean)).to eq(decisions: 0, batches: 0)
      expect(saved_for(unsettled)[:decisions]).to eq(0)
    end

    it "refuses the unsettled row of a resumed batch and saves the others" do
      setup_team!
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      clean = create_shift!(ana, 3, 9, 13)
      unsettled = create_shift!(cara, 3, 9, 15)
      add_long_break!(unsettled, 3, [ 11, 0 ], [ 12, 45 ])

      bulk!("p1c-resume", [ clean, unsettled ])
      expect(response).to have_http_status(:ok), response.body
      rows = response.parsed_body["results"].index_by { |row| row["shift_id"] }
      expect(rows[clean.to_s]).to include("outcome" => "saved")
      expect(rows[unsettled.to_s]).to include("outcome" => "refused", "code" => "unsettled_long_break", "message" => long_break_words)
      expect(saved_for(unsettled)[:decisions]).to eq(0)
      expect(shift_detail(clean)["current_review_status"]).to eq("approved")
    end

    it "refuses the unsettled row of the older bulk approval and saves the others" do
      setup_team!
      allow(Timekeeping::ClockRules).to receive(:demo_gate?).and_return(false)
      clean = create_shift!(ana, 3, 9, 13)
      unsettled = create_shift!(cara, 3, 9, 15)
      add_long_break!(unsettled, 3, [ 11, 0 ], [ 12, 45 ])

      bulk!("p1c-legacy", [ clean, unsettled ])
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("batch")
      expect(response.parsed_body["summary"]).to include("saved" => 1, "refused" => 1)
      refused = response.parsed_body["results"].find { |row| row["shift_id"] == unsettled.to_s }
      expect(refused).to include("outcome" => "refused", "code" => "unsettled_long_break", "message" => long_break_words)
      expect(saved_for(unsettled)[:decisions]).to eq(0)
    end

    it "leaves a shift that was already approved approved" do
      setup_team!
      s1 = create_shift!(ana, 3, 9, 15)
      add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(s1)
        snapshot = Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: Time.current)
        TimekeepingShiftReviewDecision.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
          module_switch: shift.module_switch, review_group: @front, actor_user: org_admin, decision_number: 1, target_source_revision: 0,
          review_status: "approved", overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
          reason: "Approved before this release", action_key: "p1c-earlier-#{s1}", request_fingerprint: "b" * 64, decided_at: Time.current,
          metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] }
        )
      end
      expect(shift_detail(s1)).to include("current_review_status" => "approved")
    end

    describe "Keep this break paid" do
      def totals(shift_id)
        detail = shift_detail(shift_id)
        detail["effective"].slice("clocked_in_at", "clocked_out_at", "worked_seconds", "paid_break_seconds", "unpaid_break_seconds")
          .merge("known_compensable_worked_seconds" => detail.dig("compensable_time", "known_compensable_worked_seconds"))
      end

      def corrections_for(shift_id)
        TenantScope.with_company(company.id) { TimekeepingShiftCorrection.where(company_id: company.id, shift_id: shift_id).order(:revision_number).to_a }
      end

      it "keeps the only flagged break paid with no time changed, changes no hours, then approves" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        before = totals(s1)

        correct!(s1, 3, 9, 15, key: "p1c-kp-one", kept_paid_break_ids: [ brk.id ])
        saved = response.parsed_body.dig("correction", "kept_paid_breaks")
        expect(saved).to match([ { "break_id" => brk.id.to_s, "answered_at" => be_present } ])
        expect(totals(s1)).to eq(before)
        correction = corrections_for(s1).last
        expect(correction.metadata).to include("kept_paid_break_ids" => [ brk.id.to_s ], "kept_paid_break_ids_source" => "request")
        TenantScope.with_company(company.id) do
          expect(correction.corrected_worked_seconds).to eq(TimekeepingShift.find(s1).worked_seconds)
          expect(brk.reload).to have_attributes(paid: true, status: "completed")
        end

        decide!(s1, status: "approved", key: "p1c-kp-one-approve")
        expect(response).to have_http_status(:created), response.body
        expect(shift_detail(s1)["current_review_status"]).to eq("approved")
        expect(totals(s1)).to eq(before)
      end

      it "approves two flagged breaks when one has a real lunch and the other is kept paid" do
        setup_team!
        s1 = create_shift!(cara, 3, 8, 18)
        lunch = add_long_break!(s1, 3, [ 10, 0 ], [ 11, 45 ])
        kept = add_long_break!(s1, 3, [ 14, 0 ], [ 15, 45 ])
        correct!(s1, 3, 8, 18, key: "p1c-kp-mixed", kept_paid_break_ids: [ kept.id ], unpaid_meal_intervals: [
          { started_at: guam.local(2026, 12, 3, 10, 0).iso8601(6), ended_at: guam.local(2026, 12, 3, 10, 30).iso8601(6),
            source_break_id: lunch.id, relief_basis: "confirmed_with_worker" }
        ])
        decide!(s1, status: "approved", key: "p1c-kp-mixed-approve")
        expect(response).to have_http_status(:created), response.body
      end

      it "approves two flagged breaks both kept paid, with hours unchanged" do
        setup_team!
        s1 = create_shift!(cara, 3, 8, 18)
        first = add_long_break!(s1, 3, [ 10, 0 ], [ 11, 45 ])
        second = add_long_break!(s1, 3, [ 14, 0 ], [ 15, 45 ])
        before = totals(s1)
        correct!(s1, 3, 8, 18, key: "p1c-kp-both", kept_paid_break_ids: [ second.id, first.id ])
        expect(totals(s1)).to eq(before)
        decide!(s1, status: "approved", key: "p1c-kp-both-approve")
        expect(response).to have_http_status(:created), response.body
      end

      it "refuses when one of two flagged breaks is kept paid and the other has no answer" do
        setup_team!
        s1 = create_shift!(cara, 3, 8, 18)
        first = add_long_break!(s1, 3, [ 10, 0 ], [ 11, 45 ])
        second = add_long_break!(s1, 3, [ 14, 0 ], [ 15, 45 ])
        correct!(s1, 3, 8, 18, key: "p1c-kp-half", kept_paid_break_ids: [ first.id ])
        decide!(s1, status: "approved", key: "p1c-kp-half-approve")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "unsettled_long_break", "error" => long_break_words,
          "unsettled_break_ids" => [ second.id.to_s ])
        expect(saved_for(s1)[:decisions]).to eq(0)
      end

      # A break holds one append-only flag, so an answer can only be older than its flag when the
      # flag's recorded time is later than the answer: here the flag is recorded an hour from now.
      it "doesn't count an answer given before the break's flag, even carried forward, and a fresh answer settles it" do
        setup_team!
        s1 = create_shift!(cara, 3, 8, 18)
        first = add_long_break!(s1, 3, [ 10, 0 ], [ 11, 45 ], flagged_at: 1.hour.from_now)
        second = add_long_break!(s1, 3, [ 14, 0 ], [ 15, 45 ])
        correct!(s1, 3, 8, 18, key: "p1c-kp-early", kept_paid_break_ids: [ first.id, second.id ])

        decide!(s1, status: "approved", key: "p1c-kp-early-approve")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["unsettled_break_ids"]).to eq([ first.id.to_s ])

        travel 2.hours
        # A later correction that leaves the answers out carries them forward with their own time.
        correct!(s1, 3, 8, 18, key: "p1c-kp-carry")
        # Only the answer that still stands carries forward: the drawer shows the first one unticked.
        expect(corrections_for(s1).last.metadata).to include("kept_paid_break_ids_source" => "carried_forward",
          "kept_paid_break_ids" => [ second.id.to_s ])
        decide!(s1, status: "approved", key: "p1c-kp-carried-approve")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["unsettled_break_ids"]).to eq([ first.id.to_s ])

        correct!(s1, 3, 8, 18, key: "p1c-kp-again", kept_paid_break_ids: [ first.id, second.id ])
        decide!(s1, status: "approved", key: "p1c-kp-fresh-approve")
        expect(response).to have_http_status(:created), response.body
      ensure
        travel_back
      end

      it "doesn't count an answer given before the only flagged break's flag" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ], flagged_at: 1.hour.from_now)
        correct!(s1, 3, 9, 15, key: "p1c-kp-one-early", kept_paid_break_ids: [ brk.id ])
        decide!(s1, status: "approved", key: "p1c-kp-one-stale")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("unsettled_long_break")
      end

      it "refuses an answer for a break that isn't one of this shift's flagged long breaks, or one given both answers" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        s2 = create_shift!(cara, 3, 9, 15)
        other = add_long_break!(s2, 3, [ 11, 0 ], [ 12, 45 ])

        [ [ 999_999_999, "p1c-kp-missing" ], [ other.id, "p1c-kp-other-shift" ] ].each do |id, key|
          correct!(s1, 3, 9, 15, key: key, status: :unprocessable_content, kept_paid_break_ids: [ id ])
          expect(response.parsed_body).to include("code" => "kept_paid_break_invalid",
            "error" => "Only a flagged long break of this shift can be kept paid.")
        end
        correct!(s1, 3, 9, 15, key: "p1c-kp-not-a-list", status: :unprocessable_content, kept_paid_break_ids: brk.id)
        expect(response.parsed_body["code"]).to eq("invalid_kept_paid_break_ids")

        correct!(s1, 3, 9, 15, key: "p1c-kp-both-answers", status: :unprocessable_content, kept_paid_break_ids: [ brk.id ],
          unpaid_meal_intervals: [
            { started_at: guam.local(2026, 12, 3, 11, 0).iso8601(6), ended_at: guam.local(2026, 12, 3, 11, 30).iso8601(6),
              source_break_id: brk.id, relief_basis: "confirmed_with_worker" }
          ])
        expect(response.parsed_body).to include("code" => "kept_paid_break_invalid",
          "error" => "A break can't both get a real lunch time and be kept paid. Choose one.")
        expect(corrections_for(s1)).to be_empty
      end

      it "saves a replayed answer once" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        params = bulk_item(s1).except(:shift_id).merge(
          action_key: "p1c-kp-replay", corrected_clocked_in_at: iso(3, 9), corrected_clocked_out_at: iso(3, 15),
          reason: "Worked through the break", kept_paid_break_ids: [ brk.id ]
        ).to_json
        2.times do |attempt|
          post "/api/v1/admin/timekeeping_reviews/shifts/#{s1}/corrections", params: params, headers: staff_headers(org_admin)
          expect(response).to have_http_status(attempt.zero? ? :created : :ok), response.body
        end
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(corrections_for(s1).size).to eq(1)
      end

      it "lets a supervisor keep a break paid and approve it" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        correct!(s1, 3, 9, 15, key: "p1c-kp-sup", user: supervisor_front, base: "supervisor", kept_paid_break_ids: [ brk.id ])
        expect(response.parsed_body.dig("shift", "corrections", 0, "kept_paid_breaks", 0, "break_id")).to eq(brk.id.to_s)
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{s1}/decisions",
          params: bulk_item(s1, user: supervisor_front, base: "supervisor").except(:shift_id)
            .merge(action_key: "p1c-kp-sup-approve", review_status: "approved", reason: "Checked").to_json,
          headers: staff_headers(supervisor_front)
        expect(response).to have_http_status(:created), response.body
      end
    end

    describe "only what the drawer shows settles a break" do
      def kept_paid_metadata(shift_id)
        TenantScope.with_company(company.id) do
          TimekeepingShiftCorrection.where(company_id: company.id, shift_id: shift_id).order(:revision_number).last
            .metadata.slice("kept_paid_break_ids", "kept_paid_break_answered_at", "kept_paid_break_ids_source")
        end
      end

      def expect_refused(shift_id, key)
        decide!(shift_id, status: "approved", key: key)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "unsettled_long_break", "error" => long_break_words)
        expect(saved_for(shift_id)[:decisions]).to eq(0)
      end

      it "leaves the only flagged break unsettled after the answer is unticked and saved" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        correct!(s1, 3, 9, 15, key: "p1c-r3-tick", kept_paid_break_ids: [ brk.id ])
        correct!(s1, 3, 9, 15, key: "p1c-r3-untick", kept_paid_break_ids: [])
        expect(kept_paid_metadata(s1)).to eq("kept_paid_break_ids" => [], "kept_paid_break_answered_at" => {},
          "kept_paid_break_ids_source" => "request")
        expect_refused(s1, "p1c-r3-untick-approve")
      end

      it "records no answer, and settles nothing, when a correction only moves the clock-out" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        correct!(s1, 3, 9, 16, key: "p1c-r3-clock-out")
        expect(kept_paid_metadata(s1)).to eq("kept_paid_break_ids" => [], "kept_paid_break_answered_at" => {},
          "kept_paid_break_ids_source" => "carried_forward")
        expect_refused(s1, "p1c-r3-clock-out-approve")
      end

      it "leaves the only flagged break unsettled when its real lunch is cleared without another answer" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        correct!(s1, 3, 9, 15, key: "p1c-r3-lunch", unpaid_meal_intervals: [
          { started_at: guam.local(2026, 12, 3, 11, 0).iso8601(6), ended_at: guam.local(2026, 12, 3, 11, 30).iso8601(6),
            source_break_id: brk.id, relief_basis: "confirmed_with_worker" }
        ])
        correct!(s1, 3, 9, 15, key: "p1c-r3-lunch-cleared", unpaid_meal_intervals: [])
        expect_refused(s1, "p1c-r3-lunch-cleared-approve")
      end

      it "asks again when a real lunch saved before answers were recorded is cleared, with or without an empty answer list" do
        setup_team!
        [ [ ana, {} ], [ cara, { kept_paid_break_ids: [] } ] ].each_with_index do |(worker, extra), index|
          s1 = create_shift!(worker, 3, 9, 15)
          brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
          save_correction_before_answers_were_recorded!(s1, 3, 9, 15, key: "p1c-r4-old-lunch-#{index}", unpaid_meal_intervals: [
            { started_at: guam.local(2026, 12, 3, 11, 0).iso8601(6), ended_at: guam.local(2026, 12, 3, 11, 30).iso8601(6),
              source_break_id: brk.id, relief_basis: "confirmed_with_worker" }
          ])
          expect(shift_detail(s1)["corrections"].sole["kept_paid_breaks"]).to be_nil
          correct!(s1, 3, 9, 15, key: "p1c-r4-old-lunch-cleared-#{index}", unpaid_meal_intervals: [], **extra)
          expect(kept_paid_metadata(s1)).to include("kept_paid_break_ids" => [], "kept_paid_break_answered_at" => {})
          expect_refused(s1, "p1c-r4-old-lunch-approve-#{index}")
        end
      end

      it "doesn't settle the only flagged break with a stale answer carried past its flag" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ], flagged_at: 1.hour.from_now)
        correct!(s1, 3, 9, 15, key: "p1c-r3-stale", kept_paid_break_ids: [ brk.id ])
        travel 2.hours
        correct!(s1, 3, 9, 15, key: "p1c-r3-stale-carried")
        expect(kept_paid_metadata(s1)["kept_paid_break_ids"]).to eq([])
        expect_refused(s1, "p1c-r3-stale-approve")
      ensure
        travel_back
      end

      it "keeps the first time an answer was given when it is sent again, and dates a new one now" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        correct!(s1, 3, 9, 15, key: "p1c-r3-first", kept_paid_break_ids: [ brk.id ])
        first_at = kept_paid_metadata(s1).dig("kept_paid_break_answered_at", brk.id.to_s)
        travel 1.hour
        correct!(s1, 3, 9, 16, key: "p1c-r3-resend", kept_paid_break_ids: [ brk.id ])
        expect(kept_paid_metadata(s1).dig("kept_paid_break_answered_at", brk.id.to_s)).to eq(first_at)
        correct!(s1, 3, 9, 16, key: "p1c-r3-cleared", kept_paid_break_ids: [])
        correct!(s1, 3, 9, 16, key: "p1c-r3-new", kept_paid_break_ids: [ brk.id ])
        expect(Time.iso8601(kept_paid_metadata(s1).dig("kept_paid_break_answered_at", brk.id.to_s)))
          .to be_within(1.second).of(Time.current)
        decide!(s1, status: "approved", key: "p1c-r3-new-approve")
        expect(response).to have_http_status(:created), response.body
      ensure
        travel_back
      end

      it "keeps an old correction's answer standing, shows it, and carries it forward dated when that correction was saved" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        brk = add_long_break!(s1, 3, [ 11, 0 ], [ 12, 45 ])
        before = shift_detail(s1)["effective"].slice("worked_seconds", "paid_break_seconds", "unpaid_break_seconds")
        save_correction_before_answers_were_recorded!(s1, 3, 9, 15, key: "p1c-r3-old")
        old = shift_detail(s1)["corrections"].sole
        expect(old["kept_paid_breaks"]).to be_nil

        travel 1.hour
        correct!(s1, 3, 9, 15, key: "p1c-r3-after-old", reason: "Checked the clock-out")
        expect(kept_paid_metadata(s1)).to eq(
          "kept_paid_break_ids" => [ brk.id.to_s ],
          "kept_paid_break_answered_at" => { brk.id.to_s => old["recorded_at"] },
          "kept_paid_break_ids_source" => "carried_forward"
        )
        expect(shift_detail(s1)["effective"].slice("worked_seconds", "paid_break_seconds", "unpaid_break_seconds")).to eq(before)
        decide!(s1, status: "approved", key: "p1c-r3-old-approve")
        expect(response).to have_http_status(:created), response.body
      ensure
        travel_back
      end

      it "writes no answers on a shift with no flagged long break" do
        setup_team!
        s1 = create_shift!(ana, 3, 9, 15)
        correct!(s1, 3, 9, 16, key: "p1c-r3-no-flag")
        expect(kept_paid_metadata(s1)).to eq({})
      end
    end

    it "never approves a shift with a flagged long break automatically" do
      setup_team!
      ana_user, ana_link = make_worker(ana, "user_p1c_ana")
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 300)
      schedule!(ana, "2026-12-08", 540, 780)
      phone = lambda do |path, at, body = {}|
        travel_to(at) do
          post "/api/v1/employee/clock/#{path}", params: { action_key: "p1c-#{SecureRandom.hex(4)}" }.merge(body).to_json,
            headers: worker_headers(ana_user, ana_link)
        end
        expect(response).to have_http_status(:success), response.body
      end
      travel_to(guam.local(2026, 12, 8, 9, 0)) { @shift = clock_in!(ana_user, ana_link, "p1c-ana-in") }
      phone.call("breaks/start", guam.local(2026, 12, 8, 10, 0), { break_type: "unpaid_meal" })
      phone.call("breaks/end", guam.local(2026, 12, 8, 11, 45))
      phone.call("out", guam.local(2026, 12, 8, 13, 0))

      detail = shift_detail(@shift)
      expect(detail["long_break_corrections"].size).to eq(1)
      expect(detail).to include("current_review_status" => "pending", "auto_approved" => false)
      expect(saved_for(@shift)[:decisions]).to eq(0)
    end
  end
end
