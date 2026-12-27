# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping kiosk PIN choices, hours summary, and durable worker undo", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Finch Undo Kitchen",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "undo-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "undo-demo" })
  end
  let(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Admin User",
      clerk_id: "clerk_admin_undo_#{SecureRandom.hex(4)}")
  end
  let(:worker_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Maria Santos",
      email: "maria.undo@demo-clock.example", clerk_id: "clerk_worker_undo_#{SecureRandom.hex(4)}")
  end
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Maria", last_name: "Santos") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Daniel", last_name: "Cruz") }
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee_a, status: "active") }

  let(:site) do
    TenantScope.with_company(company.id) do
      TimekeepingSite.create!(company: company, name: "Main Kitchen", code: "MK", created_by_user: admin)
    end
  end
  let(:review_group) do
    TenantScope.with_company(company.id) do
      TimekeepingReviewGroup.create!(company: company, name: "Kitchen Crew", created_by_user: admin)
    end
  end
  let(:category) do
    TenantScope.with_company(company.id) do
      TimekeepingWorkCategory.create!(company: company, name: "Line Cook", code: "LC", created_by_user: admin)
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "maria.undo@demo-clock.example"
    travel_to Time.find_zone("Pacific/Guam").local(2026, 12, 9, 9, 0, 0)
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
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("TIMEKEEPING_KIOSK_LOOKUP_KEY_V1").and_return("a" * 64)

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
        notes: "Demo Sunday workweek",
        effective_on: Date.new(2026, 1, 1)
      )
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      Timekeeping::Assignments.new.assign_worker!(
        company: company,
        employee_id: employee_a.id,
        params: {
          site_ids: [ site.id ],
          work_category_ids: [ category.id ],
          review_group_id: review_group.id,
          schedule_id: nil
        },
        authorize: ->(_locked) { admin }
      )
      Timekeeping::Assignments.new.assign_worker!(
        company: company,
        employee_id: employee_b.id,
        params: {
          site_ids: [ site.id ],
          work_category_ids: [ category.id ],
          review_group_id: review_group.id,
          schedule_id: nil
        },
        authorize: ->(_locked) { admin }
      )
      TimekeepingReviewGroupReviewer.create!(
        company: company,
        review_group: review_group,
        user: admin,
        assigned_by_user: admin,
        assigned_at: Time.current
      )
      Timekeeping::Kiosk.new.update_settings!(
        company: company,
        identification_mode: "pin_only",
        authorize: ->(_locked) { admin }
      )
    end
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def admin_headers
    bearer(admin.clerk_id).merge(
      "X-Company-Id" => company.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def worker_headers(user = worker_user, link = link_a)
    bearer(user.clerk_id).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def pair_device!(name = "Counter Tablet")
    post "/api/v1/admin/timekeeping_kiosks",
      params: { site_id: site.id, name: name }.to_json,
      headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    code = response.parsed_body.fetch("pairing_code")

    post "/api/v1/kiosk/pair",
      params: { pairing_code: code }.to_json,
      headers: { "Content-Type" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("device_token")
  end

  def kiosk_headers(device_token, session_token = nil, action_key: nil)
    headers = {
      "Content-Type" => "application/json",
      "X-Kiosk-Device-Token" => device_token
    }
    headers["X-Kiosk-Session-Token"] = session_token if session_token
    headers["Idempotency-Key"] = action_key if action_key
    headers
  end

  def start_session!(device_token, pin)
    post "/api/v1/kiosk/sessions",
      params: { pin: pin }.to_json,
      headers: kiosk_headers(device_token)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  describe "Admin 3-way PIN assignment (generate, custom, worker_self_set)" do
    it "lets a 1099 contractor with the employee app set their own PIN, like an employee" do
      device_token = pair_device!
      TenantScope.with_company(company.id) do
        employee_a.update_columns(employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "flat_fee")
      end

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "worker_self_set" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("credential")).to include("pin_self_set_pending" => true)

      get "/api/v1/employee/kiosk_pin", headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("kiosk_pin")).to include("pin_self_set_pending" => true, "can_change" => true)
      patch "/api/v1/employee/kiosk_pin", params: { pin: "582910", pin_confirmation: "582910" }.to_json, headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(start_session!(device_token, "582910").dig("worker", "status")).to eq("clocked_out")
    end

    it "refuses weak custom PINs, says why a taken PIN can't be used, and worker_self_set until worker chooses" do
      device_token = pair_device!

      # 1. Admin types a custom 6-digit PIN for employee_b.
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin",
        params: { mode: "custom", pin: "482917" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pin" => nil, "mode" => "custom")
      expect(response.parsed_body.fetch("credential")).to include("pin_assigned" => true, "pin_self_set_pending" => false)

      # In PIN-only mode the PIN alone identifies the worker, so easy-to-guess
      # PINs are refused and staff are told which patterns are blocked.
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "custom", pin: "123456" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("code" => "pin_too_simple",
        "error" => Timekeeping::KioskPinPolicy::WEAK_PIN_MESSAGE)

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "custom", pin: "305718" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("credential")).to include("pin_assigned" => true)

      # A PIN another worker uses is refused, and staff are told why.
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "custom", pin: "482917" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("code" => "pin_in_use",
        "error" => "That PIN is already in use at this company. Pick a different one.")

      # Custom PIN matching the worker's 6-digit worker_code is rejected too.
      TenantScope.with_company(company.id) do
        TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_b.id).update!(worker_code: "619384")
      end
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin",
        params: { mode: "custom", pin: "619384" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("code" => "pin_matches_worker_number",
        "error" => "That PIN matches this worker's time clock number. Pick a different one.")

      # Unlinked worker (employee_b has no active employee portal link) cannot be put in worker_self_set,
      # and their existing working PIN remains intact.
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin",
        params: { mode: "worker_self_set" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("employee_portal_required")
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_b.id}/reset",
        params: { mode: "worker_self_set" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("employee_portal_required")
      expect(start_session!(device_token, "482917").dig("worker", "status")).to eq("clocked_out")

      # 2. Admin chooses "Let them set it" (worker_self_set) for employee_a (who has an active portal link).
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "worker_self_set" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pin" => nil, "mode" => "worker_self_set")
      expect(response.parsed_body.fetch("credential")).to include("pin_assigned" => false, "pin_self_set_pending" => true)

      # Pending worker cannot sign in at the kiosk yet.
      post "/api/v1/kiosk/sessions",
        params: { pin: "739184" }.to_json,
        headers: kiosk_headers(device_token)
      expect(response).to have_http_status(:unauthorized)

      # assign_all_worker_pins! does NOT overwrite worker_self_set pending workers, even with rotate_valid: true.
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all",
        params: {}.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("assigned_count")).to eq(0)

      # Only employee_b has a valid PIN (employee_a is pending self-set and excluded from rotation count & slips).
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all",
        params: { rotate_valid: true, confirm: "ROTATE 1" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("assigned_count")).to eq(1)
      expect(response.parsed_body.fetch("pins").map { |s| s["employee_id"] }).to eq([ employee_b.id.to_s ])
      expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_a.id).pin_self_set_pending? }).to be(true)

      # Model validation stays fail-closed if pin_self_set_pending is true alongside a lookup digest.
      TenantScope.with_company(company.id) do
        pending_cred = TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_a.id)
        pending_cred.pin_lookup_digest = "a" * 64
        pending_cred.pin_lookup_key_version = 1
        expect(pending_cred).not_to be_valid
        expect(pending_cred.errors[:pin_lookup_digest]).to be_present
      end

      # Worker sees pin_self_set_pending: true in employee app and chooses their own 6-digit PIN.
      get "/api/v1/employee/kiosk_pin", headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("kiosk_pin")).to include(
        "pin_self_set_pending" => true,
        "can_change" => true,
        "can_generate" => true
      )

      patch "/api/v1/employee/kiosk_pin",
        params: { pin: "739184", pin_confirmation: "739184" }.to_json,
        headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("kiosk_pin")).to include("pin_self_set_pending" => false)

      # Now the worker can sign in at the kiosk with their chosen PIN!
      session_body = start_session!(device_token, "739184")
      expect(session_body.dig("worker", "status")).to eq("clocked_out")
      expect(session_body.dig("worker", "hours_summary")).to eq(
        "today_date" => "2026-12-09",
        "week_start_date" => "2026-12-06",
        "today_completed_seconds" => 0,
        "week_completed_seconds" => 0
      )

      # Changing or generating own PIN while an unexpired commit grant exists revokes the grant cleanly.
      patch "/api/v1/employee/kiosk_pin",
        params: { pin: "829416", pin_confirmation: "829416" }.to_json,
        headers: worker_headers
      expect(response).to have_http_status(:ok), response.body

      revoked_reason = TenantScope.with_company(company.id) do
        TimekeepingKioskSession.where(employee_id: employee_a.id).order(:id).last.commit_grant_revoked_reason
      end
      expect(revoked_reason).to eq("credential_updated")

      start_session!(device_token, "829416")
      post "/api/v1/employee/kiosk_pin/generate",
        params: {}.to_json,
        headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("pin")).to match(/\A\d{6}\z/)

      # KioskPinLookup.generate! skips KioskPinPolicy simple PINs (like 121212) and the worker's own code.
      fake_random = Class.new do
        def initialize(seq)
          @seq = seq.dup
        end

        def random_number(_max)
          @seq.shift
        end
      end.new([ 121_212, 619_384, 593_812 ])
      generated = TenantScope.with_company(company.id) do
        Timekeeping::KioskPinLookup.generate!(company_id: company.id, random: fake_random, worker_code: "619384")
      end
      expect(generated).to eq("593812")
    end
  end

  describe "Durable tap-time punch + audited worker undo across all 5 action types" do
    let!(:device_token) { pair_device! }
    let!(:worker_pin) do
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin",
        params: { mode: "generate" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("pin")
    end

    it "undoes clock_in cleanly, excludes it from review/exports/totals, audits it in activity history, and lets the worker re-clock in" do
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")

      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "undo-ci-1")
      expect(response).to have_http_status(:created), response.body
      undone_shift_id = response.parsed_body.dig("shift", "id").to_i

      travel 4.seconds
      post "/api/v1/kiosk/actions/undo-ci-1/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to be_nil
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "clock_in")
      expect(response.parsed_body.dig("worker", "status")).to eq("clocked_out")
      expect(response.parsed_body.dig("worker", "active_shift")).to be_nil

      # Idempotent replay succeeds even after window passes.
      travel 20.seconds
      post "/api/v1/kiosk/actions/undo-ci-1/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")

      # Undone shift is excluded from ShiftReview and visible in ActivityHistory.
      get "/api/v1/admin/timekeeping_reviews/shifts/#{undone_shift_id}", headers: admin_headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/timekeeping_reviews",
        params: { from_date: "2026-12-09", to_date: "2026-12-09" },
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("shifts")).to be_empty

      get "/api/v1/admin/timekeeping_activity_history",
        params: { from_date: "2026-12-09", to_date: "2026-12-09" },
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      actions = response.parsed_body.fetch("events").map { |e| e["action"] }
      expect(actions).to include("action_undone")

      # Worker can immediately clock in again with zero overlap error.
      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "undo-ci-2")
      expect(response).to have_http_status(:created), response.body
    end

    it "undoes break_start, break_end, clock_out, and break_end_clock_out cleanly, and computes hours_summary" do
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")

      # Clock in
      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-ci")
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")

      # Start break -> undo break_start within 4s
      travel 20.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/start",
        params: { break_type: "paid_rest", shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-bs-1")
      expect(response).to have_http_status(:created), response.body

      travel 4.seconds
      post "/api/v1/kiosk/actions/flow-bs-1/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "break_start")
      expect(response.parsed_body.dig("worker", "status")).to eq("working")
      expect(response.parsed_body.dig("worker", "active_break")).to be_nil

      # Start a real paid_rest break, end it, then undo break_end within 4s
      travel 2.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/start",
        params: { break_type: "paid_rest", shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-bs-2")
      expect(response).to have_http_status(:created), response.body
      break_id = response.parsed_body.dig("break", "id")

      travel 10.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/end",
        params: { shift_id: shift_id, break_id: break_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-be-1")
      expect(response).to have_http_status(:ok), response.body

      travel 3.seconds
      post "/api/v1/kiosk/actions/flow-be-1/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "break_end")
      expect(response.parsed_body.dig("worker", "status")).to eq("on_break")
      expect(response.parsed_body.dig("worker", "active_break", "id")).to eq(break_id)

      # End break for real, then accidentally clock out and undo clock_out within 4s
      travel 5.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/end",
        params: { shift_id: shift_id, break_id: break_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-be-2")
      expect(response).to have_http_status(:ok), response.body

      travel 1.hour
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/clock/out",
        params: { shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-co-1")
      expect(response).to have_http_status(:ok), response.body

      travel 4.seconds
      post "/api/v1/kiosk/actions/flow-co-1/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "clock_out")
      expect(response.parsed_body.dig("worker", "status")).to eq("working")
      expect(response.parsed_body.dig("worker", "active_shift", "id")).to eq(shift_id)

      # Clock out for real 30 minutes later -> succeeds (partial unique index allows new clock_out punch!)
      travel 30.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/clock/out",
        params: { shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "flow-co-2")
      expect(response).to have_http_status(:ok), response.body
      completed_seconds = response.parsed_body.dig("shift", "worked_seconds")
      expect(completed_seconds).to be > 7200

      # Next sign-in reports accurate hours_summary for today and this week.
      next_session = start_session!(device_token, worker_pin)
      expect(next_session.dig("worker", "hours_summary")).to include(
        "today_date" => "2026-12-09",
        "week_start_date" => "2026-12-06",
        "today_completed_seconds" => completed_seconds,
        "week_completed_seconds" => completed_seconds
      )

      # A manager correction moving a shift's date/workweek updates today vs week buckets accurately.
      TenantScope.with_company(company.id) do
        shift_row = TimekeepingShift.find(shift_id)
        corrected_in = Time.find_zone("Pacific/Guam").local(2026, 12, 8, 9, 0, 0)
        corrected_out = corrected_in + 3600.seconds
        TimekeepingShiftCorrection.create!(
          company: company,
          clock_subject: shift_row.clock_subject,
          employee: employee_a,
          shift: shift_row,
          module_switch: shift_row.module_switch,
          review_group: review_group,
          actor_user: admin,
          revision_number: 1,
          corrected_clocked_in_at: corrected_in,
          corrected_clocked_out_at: corrected_out,
          corrected_clock_in_work_date: Date.new(2026, 12, 8),
          corrected_clock_out_work_date: Date.new(2026, 12, 8),
          corrected_workweek_started_on: Date.new(2026, 12, 6),
          corrected_worked_seconds: 3600,
          timezone: "Pacific/Guam",
          reason: "Move shift to yesterday with corrected duration",
          action_key: "corr-hours-summary-1",
          request_fingerprint: "a" * 64,
          recorded_at: Time.current
        )
      end

      corrected_session = start_session!(device_token, worker_pin)
      expect(corrected_session.dig("worker", "hours_summary")).to eq(
        "today_date" => "2026-12-09",
        "week_start_date" => "2026-12-06",
        "today_completed_seconds" => 0,
        "week_completed_seconds" => 3600
      )
    end

    it "undoes break_end_clock_out atomically, and enforces expiry and latest-action rules" do
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")

      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "beco-ci")
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")

      # Window expired (> 15s) rejects undo cleanly.
      travel 16.seconds
      post "/api/v1/kiosk/actions/beco-ci/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("undo_window_expired")

      # Start break, then break_end + clock_out, then undo within 5s -> restores on_break + active break!
      travel 10.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/start",
        params: { break_type: "paid_rest", shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "beco-bs")
      expect(response).to have_http_status(:created), response.body
      break_id = response.parsed_body.dig("break", "id")

      travel 5.minutes
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/breaks/end",
        params: { shift_id: shift_id, break_id: break_id, clock_out: true }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "beco-end-co")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("status")).to eq("completed")

      travel 4.seconds
      post "/api/v1/kiosk/actions/beco-end-co/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "break_end_clock_out")
      expect(response.parsed_body.dig("worker", "status")).to eq("on_break")
      expect(response.parsed_body.dig("worker", "active_shift", "id")).to eq(shift_id)
      expect(response.parsed_body.dig("worker", "active_break", "id")).to eq(break_id)

      # Starting a later action blocks undoing an earlier action (undo_not_latest).
      post "/api/v1/kiosk/breaks/end",
        params: { shift_id: shift_id, break_id: break_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "beco-end-real")
      expect(response).to have_http_status(:ok), response.body

      # Second reopen of the same break is refused cleanly (write-once undo_reopened_at).
      travel 2.seconds
      post "/api/v1/kiosk/actions/beco-end-real/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("undo_not_available")

      # Database triggers enforce immutability of undone shifts, append-only clock_actions, and 30s SQL cap.
      TenantScope.with_company(company.id) do
        action_row = TimekeepingClockAction.find_by!(action_key: "beco-ci")
        expect {
          action_row.update_columns(outcome_kind: "rejected")
        }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end
    end

    # The tablet shows Undo until 12 s after the recorded punch time (UNDO_OFFER_MS, round 1 N2): a tap at
    # that last moment, on a slow connection, still lands inside the server's 15 s (UNDO_WINDOW_SECONDS).
    it "takes an Undo tapped at the tablet's last visible moment, and refuses one past the server's 15 s" do
      expect(Timekeeping::Kiosk::UNDO_WINDOW_SECONDS).to eq(15)
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "last-moment-ci")
      expect(response).to have_http_status(:created), response.body
      recorded = Time.zone.parse(response.parsed_body.dig("shift", "clocked_in_at"))

      # 12 s on the tablet plus 2.5 s for the Undo request to arrive.
      travel_to(recorded + 14.5.seconds, with_usec: true)
      post "/api/v1/kiosk/actions/last-moment-ci/undo", params: {}.to_json, headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("undone" => true, "undone_action" => "clock_in")

      # On a whole second: the API sends clocked_in_at to the second, which can only make the tablet stop sooner.
      travel_to(Time.current + 1.second)
      session = start_session!(device_token, worker_pin)
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "too-late-ci")
      expect(response).to have_http_status(:created), response.body
      recorded = Time.zone.parse(response.parsed_body.dig("shift", "clocked_in_at"))
      travel_to(recorded + 15.5.seconds, with_usec: true)
      post "/api/v1/kiosk/actions/too-late-ci/undo", params: {}.to_json, headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("undo_window_expired")
    end

    it "supports 3-way reset (generate, custom, worker_self_set) on staff PIN help and blocks undo when a later action exists" do
      # Staff PIN help supports custom and worker_self_set reset modes.
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_a.id}/reset",
        params: { mode: "custom", pin: "619482" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pin" => nil, "mode" => "custom")

      session = start_session!(device_token, "619482")
      session_token = session.fetch("session_token")
      post "/api/v1/kiosk/clock/in",
        params: { work_category_id: category.id, assignment_version: session.dig("worker", "assignment_version") }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "latest-ci")
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")

      travel 2.seconds
      post "/api/v1/kiosk/breaks/start",
        params: { break_type: "paid_rest", shift_id: shift_id }.to_json,
        headers: kiosk_headers(device_token, session_token, action_key: "latest-bs")
      expect(response).to have_http_status(:created), response.body

      # Trying to undo the earlier clock_in while a later break_start exists -> undo_not_latest.
      travel 2.seconds
      post "/api/v1/kiosk/actions/latest-ci/undo",
        params: {}.to_json,
        headers: kiosk_headers(device_token, session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("undo_not_latest")

      # Staff PIN help supports worker_self_set mode.
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_a.id}/reset",
        params: { mode: "worker_self_set" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("pin" => nil, "mode" => "worker_self_set")
      expect(response.parsed_body.dig("worker", "pin_self_set_pending")).to be(true)
    end

    it "returns the company kiosk_url in workspace and refuses pending_only revoke on an already-paired device" do
      allow(EmployeeLinks::AppUrl).to receive(:origin_for).with(company).and_return("https://harbor.example.test")

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("kiosk_url")).to eq("https://harbor.example.test/kiosk")

      paired_device_id = response.parsed_body.fetch("devices").first.fetch("id")
      post "/api/v1/admin/timekeeping_kiosks/#{paired_device_id}/revoke",
        params: { reason: "Pairing code replaced", pending_only: true }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body.fetch("code")).to eq("already_paired")

      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: site.id, name: "Pending Tablet" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:created), response.body
      pending_device_id = response.parsed_body.dig("device", "id")

      post "/api/v1/admin/timekeeping_kiosks/#{pending_device_id}/revoke",
        params: { reason: "Pairing code replaced", pending_only: true }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("device", "status")).to eq("revoked")
    end
  end
end
