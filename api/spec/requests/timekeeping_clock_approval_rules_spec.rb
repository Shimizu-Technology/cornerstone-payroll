# frozen_string_literal: true

require "rails_helper"

# Leon's clock approval rules (Dec 22, 2026), for any company that turns on
# "Automatically approve ordinary shifts":
#
# 1. A shift clocked in and out on the kiosk or in the employee app is
#    approved automatically, unless it includes overtime.
# 2. These always wait for a person: overtime; hours entered by hand (Log
#    completed work, Record work); and a worker's own edit of their hours (a
#    missed clock-out recovery, "I stopped earlier", or a change request).
# 3. Shifts that cross midnight count each part on the Guam day, and in the
#    workweek, it was worked, and never straddle the native-clock boundary.
#
# Dec 7, 2026 is a Monday; the confirmed workweek starts on Sunday, so
# Saturday Dec 12 ends one workweek and Sunday Dec 13 starts the next.
RSpec.describe "Timekeeping clock approval rules", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include PeriodOwnershipFenceHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Approval Rules Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "approval-rules-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "approval-rules" })
  end
  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
      clerk_id: "user_rules_admin", email: "admin@rules.example")
  end

  def make_employee(first, last)
    TenantScope.with_company(company.id) do
      create(:employee, company: company, department: nil, first_name: first, last_name: last,
        email: "#{first.downcase}.#{last.downcase}@rules.example")
    end
  end

  let!(:ana) { make_employee("Ana", "Cruz") }
  let!(:ben) { make_employee("Ben", "Santos") }
  let!(:cara) { make_employee("Cara", "Diaz") }

  let(:demo_origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |key| ENV[key] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = [ ana, ben, cara ].map(&:email).join(",")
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
      @workweek = CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1),
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: 30.days.ago,
        notes: "Confirmed Sunday workweek"
      )
      # Pay periods Dec 1-15 and Dec 16-31, with no pay period rows yet.
      create(:company_pay_schedule, company: company, effective_on: Date.new(2026, 1, 1), confirmed_by: org_admin)
      @group = TimekeepingReviewGroup.create!(company: company, name: "Crew", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: @group, user: org_admin, status: "active",
        assigned_by_user: org_admin, assigned_at: 10.days.ago)
      @site = TimekeepingSite.create!(company: company, name: "Main Site", code: "MAIN", status: "active", created_by_user: org_admin)
      @category = TimekeepingWorkCategory.create!(company: company, name: "Service", code: "SVC", status: "active", created_by_user: org_admin)

      # Flexible hours: no schedule, so only the approval rules under test decide.
      [ ana, ben, cara ].each do |emp|
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: emp, subject_kind: "employee")
        assignment = TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: emp, review_group: @group,
          flexible_hours: true, version: 1, status: "active", assigned_by_user: org_admin, assigned_at: 10.days.ago
        )
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: @site, is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: @category)
        EmployeeWorkProfile.create!(
          company: company, employee: emp, effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly", overtime_status: "nonexempt", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: 30.days.ago, notes: "Confirmed hourly profile", standard_weekly_hours: 40
        )
      end
    end
  end

  def staff_headers(user = org_admin)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json"
    )
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s, "Origin" => demo_origin, "CONTENT_TYPE" => "application/json"
    )
  end

  def ben_user_link
    @ben_user_link ||= make_worker(ben)
  end

  def make_worker(employee)
    account = create(:user, role: :portal_employee, organization: organization, company: company,
      clerk_id: "user_rules_#{employee.first_name.downcase}", email: employee.email)
    link = TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: account, status: "active", activated_at: 3.days.ago)
    end
    [ account, link ]
  end

  def save_rules!(**overrides)
    get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    current = response.parsed_body
    body = current.slice(
      "early_clock_in_minutes", "schedule_required", "daily_alert_minutes", "weekly_alert_minutes",
      "auto_approve_ordinary_shifts", "auto_approve_max_minutes"
    ).merge("expected_lock_version" => current["lock_version"]).merge(overrides.stringify_keys)
    put "/api/v1/admin/timekeeping_clock_rules", params: body.to_json, headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def thresholds!(weekly: 40, daily: nil)
    TenantScope.with_company(company.id) do
      @workweek.update!(weekly_overtime_threshold_hours: weekly, daily_overtime_threshold_hours: daily)
    end
  end

  def at(day, hour, minute = 0, &block)
    travel_to(guam.local(2026, 12, day, hour, minute, 0), &block)
  end

  def iso(day, hour, minute = 0)
    guam.local(2026, 12, day, hour, minute, 0).iso8601
  end

  def phone_in!(user, link, key)
    post "/api/v1/employee/clock/in",
      params: { action_key: key, site_id: @site.id, work_category_id: @category.id }.to_json,
      headers: worker_headers(user, link)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  def phone_out!(user, link, key)
    post "/api/v1/employee/clock/out", params: { action_key: key }.to_json, headers: worker_headers(user, link)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # A phone shift clocked in at (in_day, in_hour) and out at (out_day, out_hour).
  def phone_shift!(user, link, in_at:, out_at:)
    key = "s-#{SecureRandom.hex(4)}"
    shift_id = at(*in_at) { phone_in!(user, link, "#{key}-in") }
    at(*out_at) { phone_out!(user, link, "#{key}-out") }
    shift_id
  end

  def schedule!(employee, date, start_min, end_min, early: 10)
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee.id ], work_dates: [ date ], start_time_minutes: start_min,
                end_time_minutes: end_min, early_clock_in_minutes: early }.to_json,
      headers: staff_headers
    expect(response).to have_http_status(:created), response.body
  end

  def shift_detail(shift_id)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body["shift"]
  end

  def decisions_for(shift_id)
    TenantScope.with_company(company.id) { TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift_id).to_a }
  end

  def expect_auto_approved(shift_id)
    detail = shift_detail(shift_id)
    expect(detail["current_review_status"]).to eq("approved")
    expect(detail["auto_approved"]).to be(true)
    detail
  end

  def expect_waiting_for_a_person(shift_id)
    detail = shift_detail(shift_id)
    expect(detail["current_review_status"]).to eq("pending")
    expect(detail["auto_approved"]).to be(false)
    expect(decisions_for(shift_id).map(&:decision_source)).not_to include("auto_approval")
    detail
  end

  def kiosk_device!
    KioskSpecHelpers.use_worker_code_and_pin!(company, actor: org_admin)
    put "/api/v1/admin/timekeeping_kiosks/workers/#{ben.id}/credential",
      params: { worker_code: "W301", pin: "2468" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site.id, name: "Front Kiosk" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => response.parsed_body.fetch("device_token") }
  end

  def kiosk_punch!(kiosk_headers, path, key, status)
    post "/api/v1/kiosk/sessions", params: { worker_code: "W301", pin: "2468" }.to_json, headers: kiosk_headers
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/#{path}", params: { action_key: key }.to_json,
      headers: kiosk_headers.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
    expect(response).to have_http_status(status), response.body
    response.parsed_body
  end

  describe "rule 1 and overtime: kiosk and app shifts" do
    before { save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600) }

    it "approves an ordinary app shift and sends an app shift with weekly overtime to a person" do
      thresholds!(weekly: 6)
      ana_user, ana_link = make_worker(ana)

      ordinary = phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 13 ])
      detail = expect_auto_approved(ordinary)
      expect(detail.dig("current_decision", "decision_source")).to eq("auto_approval")

      # 4h + 4h passes the 6h weekly threshold: two hours of overtime.
      overtime = phone_shift!(ana_user, ana_link, in_at: [ 8, 9 ], out_at: [ 8, 13 ])
      expect_waiting_for_a_person(overtime)
      expect(shift_detail(overtime).dig("compensable_time", "overtime_flagged")).to be(true)
    end

    it "sends an app shift with daily overtime to a person" do
      thresholds!(daily: 3)
      ana_user, ana_link = make_worker(ana)

      overtime = phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 13 ])
      expect_waiting_for_a_person(overtime)
      expect(shift_detail(overtime).dig("compensable_time", "overtime_flagged")).to be(true)
    end

    # Frozen file: Timekeeping::ShiftReview#compute_pay_policy_facts sets overtime_flagged
    # when any day of the shift's workweek has overtime, so after one day of
    # daily overtime every later shift that week waits for a person, though
    # it has none of its own. Safe (it only holds more), but stricter than
    # "approved unless it includes overtime". Proposed fix, once the freeze
    # lifts: flag a shift only when the days it touches carry overtime
    # (allocation days[date][:exact_overtime] for the shift's own dates),
    # keeping the workweek flag for weekly overtime, which reaches every
    # later hour anyway. See the PR's Merge Danger notes.
    it "approves a later shift with no overtime of its own in a week that already had daily overtime" do
      pending "ShiftReview (frozen until the cutover) flags the whole workweek"
      thresholds!(daily: 3)
      ana_user, ana_link = make_worker(ana)

      expect_waiting_for_a_person(phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 13 ]))
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 8, 9 ], out_at: [ 8, 12 ]))
    end

    it "approves an ordinary kiosk shift and sends a kiosk shift with overtime to a person" do
      thresholds!(weekly: 6)
      kiosk = kiosk_device!

      at(7, 9) { @ordinary = kiosk_punch!(kiosk, "clock/in", "k-in-1", :created).dig("shift", "id") }
      at(7, 13) { kiosk_punch!(kiosk, "clock/out", "k-out-1", :ok) }
      expect_auto_approved(@ordinary)

      at(8, 9) { @overtime = kiosk_punch!(kiosk, "clock/in", "k-in-2", :created).dig("shift", "id") }
      at(8, 13) { kiosk_punch!(kiosk, "clock/out", "k-out-2", :ok) }
      expect_waiting_for_a_person(@overtime)
    end

    it "clocks the kiosk without a location check, even when phone clock-ins must be on site" do
      TenantScope.with_company(company.id) do
        @site.update!(latitude: BigDecimal("13.4745"), longitude: BigDecimal("144.7505"), geofence_radius_meters: 75,
          location_set_at: Time.current, location_set_by_user: org_admin)
        TimekeepingLocationPolicy.create!(company: company, enforcement: "require", unavailable_action: "block", updated_by_user: org_admin)
      end
      kiosk = kiosk_device!

      at(7, 9) { @shift = kiosk_punch!(kiosk, "clock/in", "k-loc-in", :created).dig("shift", "id") }
      at(7, 13) { kiosk_punch!(kiosk, "clock/out", "k-loc-out", :ok) }
      expect_auto_approved(@shift)
      punches = TenantScope.with_company(company.id) { TimekeepingPunch.where(company_id: company.id, shift_id: @shift).to_a }
      expect(punches.map { |punch| punch.metadata["location_check"] }).to all(be_nil)
    end

    # A 12h elapsed cap as a guard, with 8h a day and 40h a week
    # overtime. The cap counts the lunch, so it must sit well above an
    # ordinary day; overtime is what holds a shift.
    it "approves an ordinary 8-hour day with an unpaid lunch under a 12-hour cap, and holds the next one with overtime" do
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 720)
      thresholds!(weekly: 40, daily: 8)
      ana_user, ana_link = make_worker(ana)

      lunch_day = lambda do |day, out_hour, out_minute|
        key = "lunch-#{day}"
        shift_id = at(day, 8) { phone_in!(ana_user, ana_link, "#{key}-in") }
        at(day, 12) do
          post "/api/v1/employee/clock/breaks/start", params: { action_key: "#{key}-bs", break_type: "unpaid_meal" }.to_json,
            headers: worker_headers(ana_user, ana_link)
          expect(response).to have_http_status(:created), response.body
        end
        at(day, 12, 30) do
          post "/api/v1/employee/clock/breaks/end", params: { action_key: "#{key}-be", fully_relieved: true }.to_json,
            headers: worker_headers(ana_user, ana_link)
          expect(response).to have_http_status(:ok), response.body
        end
        at(day, out_hour, out_minute) { phone_out!(ana_user, ana_link, "#{key}-out") }
        shift_id
      end

      # 08:00-16:30 is 8.5h elapsed, 8h worked: no overtime.
      ordinary = lunch_day.call(7, 16, 30)
      expect_auto_approved(ordinary)
      expect(shift_detail(ordinary).dig("compensable_time", "overtime_flagged")).to be(false)

      # 08:00-17:30 is 9h worked: an hour of daily overtime.
      expect_waiting_for_a_person(lunch_day.call(8, 17, 30))
    end

    describe "clock-out grace for scheduled shifts" do
      # Scheduled 09:00-13:00 each day; clocked in on time.
      def scheduled_shift!(user, link, day, out_hour, out_minute)
        schedule!(ana, "2026-12-#{format('%02d', day)}", 540, 780)
        phone_shift!(user, link, in_at: [ day, 9 ], out_at: [ day, out_hour, out_minute ])
      end

      it "holds any clock-out off the scheduled end while grace is blank, as before" do
        ana_user, ana_link = make_worker(ana)
        expect(save_rules!["auto_approve_clock_out_grace_minutes"]).to be_nil
        expect_auto_approved(scheduled_shift!(ana_user, ana_link, 7, 13, 0))
        expect_waiting_for_a_person(scheduled_shift!(ana_user, ana_link, 8, 13, 1))
        expect_waiting_for_a_person(scheduled_shift!(ana_user, ana_link, 9, 12, 59))
      end

      it "approves a clock-out within the grace either side of the scheduled end, and holds one past it" do
        save_rules!(auto_approve_clock_out_grace_minutes: 5)
        ana_user, ana_link = make_worker(ana)
        expect_auto_approved(scheduled_shift!(ana_user, ana_link, 7, 13, 5))
        expect_auto_approved(scheduled_shift!(ana_user, ana_link, 8, 12, 55))
        expect_waiting_for_a_person(scheduled_shift!(ana_user, ana_link, 9, 13, 6))
        expect_waiting_for_a_person(scheduled_shift!(ana_user, ana_link, 10, 12, 54))
      end

      it "still holds a shift that the grace carries into overtime" do
        save_rules!(auto_approve_clock_out_grace_minutes: 5)
        thresholds!(daily: 4)
        ana_user, ana_link = make_worker(ana)
        # Within the 5-minute grace, but 4h04m worked passes the 4h daily threshold.
        overtime = scheduled_shift!(ana_user, ana_link, 7, 13, 4)
        expect_waiting_for_a_person(overtime)
        expect(shift_detail(overtime).dig("compensable_time", "overtime_flagged")).to be(true)
      end

      it "refuses a grace outside 0 to 30 minutes, and keeps the saved grace when a save leaves it out" do
        get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
        expect(response.parsed_body.dig("limits", "max_clock_out_grace_minutes")).to eq(30)
        [ 31, -1, "5m" ].each do |bad|
          current = response.parsed_body
          put "/api/v1/admin/timekeeping_clock_rules",
            params: current.slice("early_clock_in_minutes", "schedule_required", "daily_alert_minutes", "weekly_alert_minutes",
              "auto_approve_ordinary_shifts", "auto_approve_max_minutes")
              .merge("auto_approve_clock_out_grace_minutes" => bad, "expected_lock_version" => current["lock_version"]).to_json,
            headers: staff_headers
          expect(response).to have_http_status(:unprocessable_entity), bad.inspect
          expect(response.parsed_body["code"]).to eq("invalid_auto_approve_clock_out_grace_minutes")
          get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
        end

        expect(save_rules!(auto_approve_clock_out_grace_minutes: 30)["auto_approve_clock_out_grace_minutes"]).to eq(30)
        audit = TenantScope.with_company(company.id) do
          AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").order(:id).last
        end
        expect(audit.metadata.dig("after", "auto_approve_clock_out_grace_minutes")).to eq(30)

        get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
        current = response.parsed_body
        put "/api/v1/admin/timekeeping_clock_rules",
          params: current.slice("early_clock_in_minutes", "schedule_required", "daily_alert_minutes", "weekly_alert_minutes",
            "auto_approve_ordinary_shifts", "auto_approve_max_minutes").merge("expected_lock_version" => current["lock_version"]).to_json,
          headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["auto_approve_clock_out_grace_minutes"]).to eq(30)
      end
    end

    it "records the kiosk's stale and late-delivery reviews before deciding auto-approval on End break & clock out" do
      kiosk = kiosk_device!
      calls = []
      allow(Timekeeping::AutoApproval).to receive(:evaluate_and_approve!).and_wrap_original do |original, **kwargs|
        calls << :auto_approval
        original.call(**kwargs)
      end
      %i[record_automatic_stale_review! record_late_delivery_review!].each do |name|
        allow_any_instance_of(Timekeeping::Kiosk).to receive(name).and_wrap_original do |original, *args, **kwargs|
          calls << name
          original.call(*args, **kwargs)
        end
      end

      at(7, 9) { kiosk_punch!(kiosk, "clock/in", "k-be-in", :created) }
      at(7, 11) do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W301", pin: "2468" }.to_json, headers: kiosk
        token = response.parsed_body.fetch("session_token")
        post "/api/v1/kiosk/breaks/start", params: { action_key: "k-be-bs", break_type: "unpaid_meal" }.to_json,
          headers: kiosk.merge("X-Kiosk-Session-Token" => token)
        expect(response).to have_http_status(:created), response.body
      end
      calls.clear
      at(7, 11, 45) do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W301", pin: "2468" }.to_json, headers: kiosk
        post "/api/v1/kiosk/breaks/end", params: { action_key: "k-be-out", clock_out: true, fully_relieved: true }.to_json,
          headers: kiosk.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
        expect(response).to have_http_status(:ok), response.body
      end
      expect(calls).to eq(%i[record_automatic_stale_review! record_late_delivery_review! auto_approval])
    end

    it "leaves every app and kiosk shift for a person while auto-approval is off" do
      save_rules!(auto_approve_ordinary_shifts: false)
      ana_user, ana_link = make_worker(ana)
      expect_waiting_for_a_person(phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 13 ]))
    end
  end

  describe "rule 2: hours entered by hand" do
    before { save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600) }

    it "never auto-approves Log completed work, even a short shift with no overtime" do
      ana_user, ana_link = make_worker(ana)
      at(8, 18) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "log-completed", recovery_kind: "outage_shift", recovery_source: "missed_punch",
            reason: "Forgot to clock in", clocked_in_at: iso(8, 9), clocked_out_at: iso(8, 12)
          }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
      end
      expect_waiting_for_a_person(response.parsed_body.dig("shift", "id"))
    end

    it "never auto-approves Record work entered by staff" do
      at(8, 18) do
        post "/api/v1/admin/timekeeping_team/staff_assisted_entries",
          params: {
            employee_id: cara.id, action_key: "record-work", clocked_in_at: iso(8, 9), clocked_out_at: iso(8, 12),
            reason: "Paper timesheet", recovery_source: "missed_punch"
          }.to_json,
          headers: staff_headers
        expect(response).to have_http_status(:created), response.body
      end
      expect_waiting_for_a_person(response.parsed_body.dig("shift", "id"))
    end
  end

  describe "rule 2: a worker's own edit of their hours" do
    before { save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600) }

    it "never auto-approves a missed clock-out the worker recovers, with no overtime" do
      ana_user, ana_link = make_worker(ana)
      shift_id = at(8, 9) { phone_in!(ana_user, ana_link, "mco-in") }
      at(8, 18) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "mco-recover", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
            shift_id: shift_id, clocked_out_at: iso(8, 12), reason: "Forgot to clock out"
          }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:ok), response.body
      end
      expect_waiting_for_a_person(shift_id)
    end

    it "keeps a change request for a person, and refuses one on a shift already approved automatically" do
      ana_user, ana_link = make_worker(ana)
      save_rules!(auto_approve_ordinary_shifts: false)
      pending_shift = phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 12 ])
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600)
      approved_shift = phone_shift!(ana_user, ana_link, in_at: [ 8, 9 ], out_at: [ 8, 12 ])
      expect_auto_approved(approved_shift)

      at(8, 18) do
        post "/api/v1/employee/clock/entry_changes/change_requests",
          params: { action_key: "cr-1", shift_id: pending_shift, clocked_in_at: iso(7, 8, 30), clocked_out_at: iso(7, 12),
                    reason: "I started at 8:30" }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
        @request_id = response.parsed_body.dig("change_request", "id")

        post "/api/v1/employee/clock/entry_changes/change_requests",
          params: { action_key: "cr-2", shift_id: approved_shift, clocked_in_at: iso(8, 8, 30), clocked_out_at: iso(8, 12),
                    reason: "I started at 8:30" }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("change_not_allowed")
      end

      # The request changes nothing until a person decides it.
      expect_waiting_for_a_person(pending_shift)
      expect(shift_detail(pending_shift)["correction_revision"].to_i).to eq(0) if shift_detail(pending_shift).key?("correction_revision")

      # A person approves the change: the shift carries a reviewer's correction,
      # never an automatic approval.
      revision = shift_detail(pending_shift).fetch("source_revision")
      at(8, 19) do
        post "/api/v1/admin/timekeeping_shift_change_requests/#{@request_id}/approve",
          params: { action_key: "cr-approve-1", expected_correction_revision: revision["correction_revision"],
                    expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] }.to_json,
          headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect(decisions_for(pending_shift).map(&:decision_source)).not_to include("auto_approval")
      expect(shift_detail(pending_shift)["auto_approved"]).to be(false)
    end
  end

  describe "the rule in one place" do
    before { save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600) }

    def reevaluate(shift_id)
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        subject = TimekeepingClockSubject.find(shift.clock_subject_id)
        activation = shift.module_switch
        Timekeeping::AutoApproval.evaluate_and_approve!(
          company: company, activation: activation, subject: subject, shift: shift,
          occurred_at: shift.clocked_out_at, capture_channel: "phone"
        )
      end
    end

    it "holds a shift with a worker-stated end time or a change request, and approves the same shift without one" do
      ana_user, ana_link = make_worker(ana)
      kiosk = kiosk_device!
      save_rules!(auto_approve_ordinary_shifts: false)
      # Ben tells the kiosk he stopped at 12:00 ("I stopped earlier").
      at(7, 9) { @stated = kiosk_punch!(kiosk, "clock/in", "k-stated-in", :created).dig("shift", "id") }
      at(7, 13) do
        post "/api/v1/kiosk/sessions", params: { worker_code: "W301", pin: "2468" }.to_json, headers: kiosk
        post "/api/v1/kiosk/shifts/#{@stated}/stopped_earlier", params: { action_key: "k-stated-out", clocked_out_at: iso(7, 12) }.to_json,
          headers: kiosk.merge("X-Kiosk-Session-Token" => response.parsed_body.fetch("session_token"))
        expect(response).to have_http_status(:ok), response.body
      end
      stated = @stated
      asked = phone_shift!(ana_user, ana_link, in_at: [ 8, 9 ], out_at: [ 8, 12 ])
      plain = phone_shift!(ana_user, ana_link, in_at: [ 9, 9 ], out_at: [ 9, 12 ])
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600)

      at(9, 18) do
        post "/api/v1/employee/clock/entry_changes/change_requests",
          params: { action_key: "cr-guard", shift_id: asked, clocked_in_at: iso(8, 8, 30), clocked_out_at: iso(8, 12), reason: "Early start" }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:created), response.body
      end

      at(9, 18) do
        expect(reevaluate(stated)).to be_nil
        expect(reevaluate(asked)).to be_nil
        expect(reevaluate(plain)).to be_a(TimekeepingShiftReviewDecision)
      end
    end

    it "does not count a back-to-back shift as an overlap" do
      ana_user, ana_link = make_worker(ana)
      phone_shift!(ana_user, ana_link, in_at: [ 7, 9 ], out_at: [ 7, 11 ])
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 7, 11 ], out_at: [ 7, 13 ]))
    end
  end

  describe "rule 3: shifts that cross midnight" do
    before { save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 600) }

    # Short shifts keep Guam's meal (over 5h a day) and 14-hour split-shift
    # rules out of the way, so only overtime decides.
    it "counts the hours after midnight Saturday in the new workweek, so no overtime is invented" do
      thresholds!(weekly: 5)
      ana_user, ana_link = make_worker(ana)

      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 11, 13 ], out_at: [ 11, 15 ]))
      # Sat 21:00 to Sun 02:00: 3h on Saturday makes exactly 5h in the old
      # week, and 2h starts the new one. Counted all on the clock-in week it
      # would be 7h, with 2h of overtime.
      overnight = phone_shift!(ana_user, ana_link, in_at: [ 12, 21 ], out_at: [ 13, 2 ])
      expect_auto_approved(overnight)

      shift = TenantScope.with_company(company.id) { TimekeepingShift.find(overnight) }
      expect([ shift.clock_in_work_date, shift.clock_out_work_date ]).to eq([ Date.new(2026, 12, 12), Date.new(2026, 12, 13) ])
      facts = TenantScope.with_company(company.id) do
        Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: Time.current)[:policy_facts]
      end
      expect(facts[:workweek_breakdown]).to include(
        "2026-12-06" => include("worked_seconds" => 5 * 3600, "overtime_seconds" => 0),
        "2026-12-13" => include("worked_seconds" => 2 * 3600, "overtime_seconds" => 0)
      )
    end

    it "sends an overnight shift to a person when its part before midnight passes the old workweek's threshold" do
      thresholds!(weekly: 5)
      ana_user, ana_link = make_worker(ana)

      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 11, 13 ], out_at: [ 11, 15 ]))
      # Sat 19:30 to Sun 00:30: 4.5h on Saturday makes 6.5h in the old week.
      overnight = phone_shift!(ana_user, ana_link, in_at: [ 12, 19, 30 ], out_at: [ 13, 0, 30 ])
      expect_waiting_for_a_person(overnight)
      expect(shift_detail(overnight).dig("compensable_time", "overtime_flagged")).to be(true)
    end

    it "counts daily overtime on the Guam day each part was worked" do
      thresholds!(daily: 4)
      ana_user, ana_link = make_worker(ana)

      # Tue 21:00 to Wed 02:00: 3h Tuesday, 2h Wednesday. Neither day passes 4h.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 8, 21 ], out_at: [ 9, 2 ]))
      # Thu 19:30 to Fri 00:30: 4.5h on Thursday passes 4h.
      overtime = phone_shift!(ana_user, ana_link, in_at: [ 10, 19, 30 ], out_at: [ 11, 0, 30 ])
      expect_waiting_for_a_person(overtime)
      expect(shift_detail(overtime).dig("compensable_time", "overtime_flagged")).to be(true)
    end

    it "projects each part of an overnight shift onto its own Guam day for pay" do
      ana_user, ana_link = make_worker(ana)
      overnight = phone_shift!(ana_user, ana_link, in_at: [ 12, 21 ], out_at: [ 13, 2 ])
      expect_auto_approved(overnight)

      projection = TenantScope.with_company(company.id) do
        subject_id = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id).id
        Timekeeping::NativeDayProjection.new.project_subject_days!(
          company: company, actor: org_admin, clock_subject_id: subject_id,
          start_date: Date.new(2026, 12, 12), end_date: Date.new(2026, 12, 13), persist: false
        )
      end
      expect(projection.held_days).to be_empty
      expect(projection.projected_days.fetch(Date.new(2026, 12, 12))[:reported_seconds]).to eq(3 * 3600)
      expect(projection.projected_days.fetch(Date.new(2026, 12, 13))[:reported_seconds]).to eq(2 * 3600)

      # A pay period ending Saturday sees only Saturday's 3 hours.
      saturday_only = TenantScope.with_company(company.id) do
        subject_id = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id).id
        Timekeeping::NativeDayProjection.new.project_subject_days!(
          company: company, actor: org_admin, clock_subject_id: subject_id,
          start_date: Date.new(2026, 12, 12), end_date: Date.new(2026, 12, 12), persist: false
        )
      end
      expect(saturday_only.projected_days.keys).to eq([ Date.new(2026, 12, 12) ])
      expect(saturday_only.projected_days.fetch(Date.new(2026, 12, 12))[:reported_seconds]).to eq(3 * 3600)
    end

    it "refuses to clock an overnight shift out into a locked day, and approves nothing" do
      ana_user, ana_link = make_worker(ana)
      shift_id = at(12, 21) { phone_in!(ana_user, ana_link, "lock-in") }
      TenantScope.with_company(company.id) do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 13), ends_on: Date.new(2026, 12, 13),
          status: "locked", lock_reason: "Reviewed", locked_by_user: org_admin, locked_at: Time.current,
          action_key: "lock-13", request_fingerprint: SecureRandom.hex(32))
      end
      at(13, 2) do
        post "/api/v1/employee/clock/out", params: { action_key: "lock-out" }.to_json, headers: worker_headers(ana_user, ana_link)
      end
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("period_locked")
      expect(decisions_for(shift_id).map(&:decision_source)).not_to include("auto_approval")
    end

    it "sends a shift that crosses from one pay period into the next to a person" do
      TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18))
      end
      ana_user, ana_link = make_worker(ana)

      # Inside the period, overnight: approved.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 10, 21 ], out_at: [ 11, 1 ]))
      # Sat 21:00 to Sun 01:00 runs past the period's last day (the next isn't created yet).
      expect_waiting_for_a_person(phone_shift!(ana_user, ana_link, in_at: [ 12, 21 ], out_at: [ 13, 1 ]))

      TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 13), end_date: Date.new(2026, 12, 26), pay_date: Date.new(2027, 1, 1))
      end
      # Same again, with both periods created: still a person's call.
      expect_waiting_for_a_person(phone_shift!(ben_user_link.first, ben_user_link.last, in_at: [ 12, 21 ], out_at: [ 13, 1 ]))
      # A same-day shift in the new period is ordinary.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 14, 9 ], out_at: [ 14, 12 ]))
    end

    it "without pay period rows, splits periods where the confirmed pay schedule does" do
      ana_user, ana_link = make_worker(ana)
      # Dec 1-15 and Dec 16-31: an overnight shift inside the first period is ordinary.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 10, 21 ], out_at: [ 11, 1 ]))
      # Tue Dec 15 21:00 to Wed Dec 16 01:00 crosses the schedule's period end.
      expect_waiting_for_a_person(phone_shift!(ana_user, ana_link, in_at: [ 15, 21 ], out_at: [ 16, 1 ]))
    end

    it "holds every overnight shift when there is neither a pay period nor a confirmed pay schedule" do
      TenantScope.with_company(company.id) { CompanyPaySchedule.where(company_id: company.id).delete_all }
      ana_user, ana_link = make_worker(ana)
      expect_waiting_for_a_person(phone_shift!(ana_user, ana_link, in_at: [ 10, 21 ], out_at: [ 11, 1 ]))
      # A same-day shift doesn't cross anything.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 12, 9 ], out_at: [ 12, 12 ]))
    end

    it "never lets a native shift straddle the switch boundary" do
      ana_user, ana_link = make_worker(ana)
      force_fence!(company, org_admin, state: "native_active", effective_on: Date.new(2026, 12, 13))

      # 23:00 on the last legacy day: the native clock is closed, so the
      # shift's first hour can't be recorded twice.
      at(12, 23) do
        post "/api/v1/employee/clock/in",
          params: { action_key: "fence-in-legacy", site_id: @site.id, work_category_id: @category.id }.to_json,
          headers: worker_headers(ana_user, ana_link)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end

      # From midnight on the first native day it clocks and approves as usual.
      expect_auto_approved(phone_shift!(ana_user, ana_link, in_at: [ 13, 0 ], out_at: [ 13, 3 ]))
    end
  end
end
