# frozen_string_literal: true

require "rails_helper"

# p3.08 (#881): Today attention and live Who's Working board.
#
# Covers:
# 1. All 7 attention categories (open clocks + stale/auto-clockout risk,
#    pending time & overtime, missing work categories, cutoff problems,
#    leave requests, locked PINs, and statement requests).
# 2. Authorized review paths matching the viewer's actual role/capabilities
#    (time supervisors only get /supervisor* paths; staff without
#    manage_client_administration never see locked_pins or admin-only links).
# 3. Employer self-review exclusion (own pending time, leave, PINs, statements).
# 4. Live Who's Working transitions (clock-in -> break start -> break end -> clock-out)
#    with Cache-Control: private, no-store and review-group / company isolation.
# 5. Strict privacy isolation (no pay rates, wages, tax details, SSN, email, PDFs)
#    and dark-gating behind timekeeping.phone_clock.
RSpec.describe "Timekeeping Today attention and Who's Working (#881)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Today Demo Kitchen",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "today-demo-kitchen",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "today-demo-kitchen" })
  end
  let!(:other_company) do
    create(:company,
      organization: organization,
      name: "Other Demo Kitchen",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-demo-kitchen",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-demo-kitchen" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Client Co", subdomain_slug: "real-today-co") }

  let!(:grantor) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Gina Grantor",
      email: "gina.today@demo-clock.example", clerk_id: "user_today_grantor")
  end
  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
      email: "rosa.today@demo-clock.example", clerk_id: "user_today_admin")
  end
  let!(:config_only_accountant) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Carl Config",
      email: "carl.today@demo-clock.example", clerk_id: "user_today_config_acct")
  end
  let!(:plain_accountant) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Pat Plain",
      email: "pat.today@demo-clock.example", clerk_id: "user_today_plain_acct")
  end
  let!(:client_user) do
    create(:user, role: :client, organization: organization, company: company, name: "Clara Client",
      email: "clara.today@demo-clock.example", clerk_id: "user_today_client")
  end
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.today@demo-clock.example", clerk_id: "user_today_supervisor")
  end
  let!(:ungrouped_supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Uma Ungrouped",
      email: "uma.today@demo-clock.example", clerk_id: "user_today_ungrouped_sup")
  end

  let!(:ana) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz",
      email: "ana.secret@demo-clock.example", pay_rate: 24.50)
  end
  let!(:ben) do
    create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos",
      email: "ben.secret@demo-clock.example", pay_rate: 31.75)
  end
  let!(:sam_emp) do
    create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor",
      email: "sam.emp@demo-clock.example", pay_rate: 29.00)
  end
  let!(:other_emp) do
    create(:employee, company: other_company, department: nil, first_name: "Olga", last_name: "Other",
      email: "olga.other@demo-clock.example", pay_rate: 27.00)
  end

  let!(:worker_ana) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.today@demo-clock.example", clerk_id: "user_today_ana")
  end
  let!(:worker_ben) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.today@demo-clock.example", clerk_id: "user_today_ben")
  end
  let!(:link_ana) { EmployeeAccountLink.create!(user: worker_ana, company: company, employee: ana, status: "active") }
  let!(:link_ben) { EmployeeAccountLink.create!(user: worker_ben, company: company, employee: ben, status: "active") }
  let!(:link_sam) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: sam_emp, status: "active") }

  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
  end

  let(:now_guam) { guam.local(2026, 12, 17, 10, 0, 0) }
  let(:setup_time) { guam.local(2026, 12, 10, 9, 0, 0) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[gina rosa carl pat clara sam uma ana ben elena].map { |n| "#{n}.today@demo-clock.example" }.join(",")
    travel_to(setup_time)
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true,
      options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "stubs" => true } } }
    )
    activate_employee_app!(company)
    enable_employee_app!(other_company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    auth = ->(_locked) { org_admin }
    TenantScope.with_company(company.id) do
      @phone_switch = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
      set_time_cutoff_mode!(company, "remind")
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3, payroll_cutoff_at_minutes: 12 * 60)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )

      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: ungrouped_supervisor, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: config_only_accountant, company: company, granted_by: org_admin,
        client_management: true)
      CompanyAssignment.create!(user: plain_accountant, company: company, granted_by: org_admin)

      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Harbor Kitchen", code: "HK" }, authorize: auth)[:id]
      @category = assignments.create_work_category!(company: company, params: { name: "Line Cook", code: "LC" }, authorize: auth)[:id]
      @north = assignments.create_review_group!(company: company, params: { name: "North Kitchen", code: "NK" }, authorize: auth)[:id]
      @south = assignments.create_review_group!(company: company, params: { name: "South Kitchen", code: "SK" }, authorize: auth)[:id]

      # Org admin & config_only_accountant review both groups; supervisor reviews ONLY North Kitchen.
      grant_auth = ->(_locked) { grantor }
      [ @north, @south ].each do |group_id|
        assignments.assign_reviewer!(company: company, review_group_id: group_id, user_id: org_admin.id, authorize: grant_auth)
        assignments.assign_reviewer!(company: company, review_group_id: group_id, user_id: config_only_accountant.id, authorize: auth)
      end
      assignments.assign_reviewer!(company: company, review_group_id: @north, user_id: supervisor.id, authorize: auth)

      assignments.assign_worker!(
        company: company, employee_id: ana.id,
        params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @north },
        authorize: auth
      )
      assignments.assign_worker!(
        company: company, employee_id: sam_emp.id,
        params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @north },
        authorize: auth
      )
      assignments.assign_worker!(
        company: company, employee_id: ben.id,
        params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @south },
        authorize: auth
      )
    end

    TenantScope.with_company(other_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: other_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Other workweek"
      )
    end
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def staff_headers(user, target: company, act: nil)
    bearer(user.clerk_id, **(act ? { act: act } : {})).merge(
      "X-Company-Id" => target.id.to_s,
      "X-Organization-Id" => target.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def phone_headers_for(user, link)
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def ensure_subject(employee)
    TimekeepingClockSubject.find_or_create_by!(company_id: employee.company_id, subject_kind: "employee", employee_id: employee.id)
  end

  def decide_shift!(shift, actor:, review_status:, overtime_authorization_status: nil, reason: "Reviewed in spec")
    prefix = actor.time_supervisor? ? "/api/v1/supervisor/timekeeping_reviews" : "/api/v1/admin/timekeeping_reviews"
    get "#{prefix}/shifts/#{shift.id}", headers: staff_headers(actor)
    expect(response).to have_http_status(:ok), response.body
    rev = response.parsed_body.dig("shift", "source_revision")
    payload = {
      action_key: "decide-#{shift.id}-#{SecureRandom.hex(6)}",
      review_status: review_status,
      reason: reason,
      expected_correction_revision: rev["correction_revision"],
      expected_decision_number: rev["decision_number"],
      expected_revision_token: rev["revision_token"]
    }
    payload[:overtime_authorization_status] = overtime_authorization_status if overtime_authorization_status
    post "#{prefix}/shifts/#{shift.id}/decisions", params: payload.to_json, headers: staff_headers(actor)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  def correct_shift!(shift, actor:, clocked_in_at:, clocked_out_at:, reason: "Corrected in spec")
    prefix = actor.time_supervisor? ? "/api/v1/supervisor/timekeeping_reviews" : "/api/v1/admin/timekeeping_reviews"
    get "#{prefix}/shifts/#{shift.id}", headers: staff_headers(actor)
    expect(response).to have_http_status(:ok), response.body
    rev = response.parsed_body.dig("shift", "source_revision")
    post "#{prefix}/shifts/#{shift.id}/corrections",
      params: {
        action_key: "correct-#{shift.id}-#{SecureRandom.hex(6)}",
        corrected_clocked_in_at: clocked_in_at.iso8601,
        corrected_clocked_out_at: clocked_out_at.iso8601,
        corrected_paid_break_seconds: 0,
        corrected_unpaid_break_seconds: 0,
        reason: reason,
        expected_correction_revision: rev["correction_revision"],
        expected_decision_number: rev["decision_number"],
        expected_revision_token: rev["revision_token"]
      }.to_json,
      headers: staff_headers(actor)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  def create_completed_shift(employee:, clocked_in_at:, clocked_out_at:, with_category: true)
    subject = ensure_subject(employee)
    work_date = PayrollBusinessClock.date_for(clocked_in_at)
    workweek_start = work_date - work_date.wday
    worked_seconds = (clocked_out_at - clocked_in_at).to_i

    shift = TimekeepingShift.create!(
      company_id: employee.company_id,
      clock_subject: subject,
      module_switch: @phone_switch,
      status: "completed",
      entry_source: "manual_recovery",
      clocked_in_at: clocked_in_at,
      clocked_out_at: clocked_out_at,
      clock_in_work_date: work_date,
      clock_out_work_date: PayrollBusinessClock.date_for(clocked_out_at),
      workweek_started_on: workweek_start,
      timezone: PayrollBusinessClock::TIME_ZONE,
      worked_seconds: worked_seconds,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0
    )

    if with_category
      assignment = TimekeepingWorkerAssignment.active.find_by!(company_id: employee.company_id, clock_subject_id: subject.id)
      emp_link = EmployeeAccountLink.find_by!(company_id: employee.company_id, employee_id: employee.id)
      punch = TimekeepingPunch.create!(
        company_id: employee.company_id,
        clock_subject: subject,
        employee_id: employee.id,
        shift: shift,
        module_switch: @phone_switch,
        actor_user_id: emp_link.user_id,
        employee_account_link_id: emp_link.id,
        punch_type: "clock_in",
        capture_channel: "phone",
        occurred_at: clocked_in_at,
        work_date: work_date,
        workweek_started_on: workweek_start,
        timezone: PayrollBusinessClock::TIME_ZONE,
        client_action_key: "seed-in-#{SecureRandom.hex(6)}"
      )
      TimekeepingWorkChoiceRecord.create!(
        company_id: employee.company_id,
        clock_subject: subject,
        employee_id: employee.id,
        shift: shift,
        punch: punch,
        worker_assignment: assignment,
        module_switch: @phone_switch,
        site_id: @site,
        work_category_id: @category,
        review_group_id: assignment.review_group_id,
        punch_type: "clock_in",
        capture_channel: "phone",
        actor_user_id: emp_link.user_id,
        employee_account_link_id: emp_link.id,
        client_action_key: punch.client_action_key,
        assignment_version: assignment.version,
        site_name_snapshot: "Harbor Kitchen",
        work_category_name_snapshot: "Line Cook",
        recorded_at: clocked_in_at,
        work_date: work_date,
        timezone: PayrollBusinessClock::TIME_ZONE
      )
    end

    shift
  end

  def lock_kiosk_pin!(employee)
    KioskSpecHelpers.use_worker_code_and_pin!(company, actor: org_admin)
    kiosk = Timekeeping::Kiosk.new
    @kiosk_device ||= begin
      created = kiosk.create_device!(company: company, site_id: @site, name: "Front Tablet", authorize: ->(_locked) { org_admin })
      TimekeepingKioskDevice.find(created[:device][:id])
    end
    code = "71#{format('%02d', employee.id % 100)}"
    kiosk.configure_worker_credential!(
      company: company, employee_id: employee.id, worker_code: code, pin: "2468",
      authorize: ->(_locked) { org_admin }
    )
    digest, key_version = Timekeeping::KioskLockout.code_digest_pairs(company: company, code: code, now: Time.current).first
    Timekeeping::KioskLockout::CODE_LOCK_FAILURES.times do |offset|
      TimekeepingKioskLockEvent.create!(
        company: company,
        kiosk_device: @kiosk_device,
        kind: "failure",
        scope: "device",
        code_digest: digest,
        code_digest_key_version: key_version,
        occurred_at: Time.current - (5 - offset).seconds
      )
    end
  end

  describe "all 7 Today attention categories, capability links, and self-review exclusion" do
    let(:ana_leave_start_date) { Date.new(2026, 12, 16) }

    before do
      # 1. Open clock: Ana clocked in 13 hours before now_guam (overdue >= 12h auto-close risk!)
      travel_to(now_guam - 13.hours)
      post "/api/v1/employee/clock/in",
        params: { action_key: "ana-stale-open", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:created), response.body

      # 1b. Out-of-scope worker Ben clocked in 1 hour before now_guam (South Kitchen — hidden from North supervisor!)
      travel_to(now_guam - 1.hour)
      post "/api/v1/employee/clock/in",
        params: { action_key: "ben-open", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(worker_ben, link_ben)
      expect(response).to have_http_status(:created), response.body

      travel_to(now_guam)

      TenantScope.with_company(company.id) do
        # Enable 8h daily OT threshold so 9.5h shifts genuinely flag overtime under company policy.
        CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 8.0)

        # 2. Pending time & overtime (Ana: 9.5h completed shift on Dec 14, inside pay period Dec 1..15)
        @ana_ot_shift = create_completed_shift(
          employee: ana,
          clocked_in_at: guam.local(2026, 12, 14, 8, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 17, 30, 0),
          with_category: true
        )

        # 3. Missing work category (Ana: manual recovery shift with no work_choice_record)
        @ana_missing_cat_shift = create_completed_shift(
          employee: ana,
          clocked_in_at: guam.local(2026, 12, 13, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 13, 13, 0, 0),
          with_category: false
        )

        # Self-review test: Sam Supervisor's OWN pending shift, leave request, locked PIN, and statement request!
        @sam_self_shift = create_completed_shift(
          employee: sam_emp,
          clocked_in_at: guam.local(2026, 12, 12, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 12, 18, 30, 0),
          with_category: false
        )

        # 5. Leave requests: Ana (North) and Ben (South) and Sam (self!)
        [ [ ana, worker_ana ], [ ben, worker_ben ], [ sam_emp, supervisor ] ].each_with_index do |(emp, usr), idx|
          subj = ensure_subject(emp)
          date = [ Date.new(2026, 12, 16), Date.new(2026, 12, 20), Date.new(2026, 12, 21) ].fetch(idx)
          start_date = emp == ana ? ana_leave_start_date : date
          TimekeepingLeaveRequest.create!(
            company: company, clock_subject: subj, employee: emp, requested_by_user: usr,
            leave_type: "vacation", start_date: start_date, end_date: date,
            partial_day: false, timezone: PayrollBusinessClock::TIME_ZONE,
            starts_at: guam.local(start_date.year, start_date.month, start_date.day),
            ends_at: guam.local(date.next_day.year, date.next_day.month, date.next_day.day),
            status: "pending", version: 0
          )
        end

        # 6. Locked PINs: Ana (North) and Sam (self)
        lock_kiosk_pin!(ana)
        lock_kiosk_pin!(sam_emp)

        # 7. Statement requests: Ana (North), Ben (South), Sam (self)
        WorkerStatementRequest.create!(company: company, employee: ana, source: "kiosk", scope: "latest")
        WorkerStatementRequest.create!(company: company, employee: ben, source: "kiosk", scope: "latest")
        WorkerStatementRequest.create!(company: company, employee: sam_emp, source: "kiosk", scope: "latest")
      end
    end

    it "surfaces all 7 attention categories for org_admin with authorized /companies/:id review paths and no PII/pay leakage" do
      # At 2026-12-17 10:00 Guam, cutoff is 2026-12-17 12:00 Guam (2h away -> 4h stage!).
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      body = response.parsed_body
      expect(body["scope"]).to eq("staff")
      expect(body["review_groups_assigned"]).to be(true)

      by_cat = body["attention_items"].index_by { |row| row["category"] }
      expect(by_cat.keys).to contain_exactly(
        "open_clocks",
        "pending_time_and_overtime",
        "missing_work_categories",
        "cutoff_problems",
        "leave",
        "locked_pins",
        "statement_requests"
      )

      # Open clocks: Ana (13h, stale/overdue) + Ben (1h)
      expect(by_cat["open_clocks"]).to include(
        "count" => 2,
        "severity" => "critical",
        "review_path" => "/companies/#{company.id}/timekeeping-review?flag=stuck"
      )
      expect(by_cat["open_clocks"]["details"]).to include("open_count" => 2, "stale_count" => 1, "overdue_count" => 1)

      # Pending time & overtime: Ana's 2 shifts + Sam's 1 shift (org_admin is NOT Sam)
      expect(by_cat["pending_time_and_overtime"]["count"]).to eq(3)
      expect(by_cat["pending_time_and_overtime"]["severity"]).to eq("critical")
      expect(by_cat["pending_time_and_overtime"]["details"]["overtime_pending_count"]).to be >= 2
      expect(by_cat["pending_time_and_overtime"]["review_path"]).to eq("/companies/#{company.id}/timekeeping-review?status=pending")

      # Missing work categories: Ana's manual shift + Sam's manual shift
      expect(by_cat["missing_work_categories"]["count"]).to eq(2)
      expect(by_cat["missing_work_categories"]["review_path"])
        .to eq("/companies/#{company.id}/timekeeping-review?status=needs_review&flag=missing_category")

      # Cutoff problems (p3.06): 4h stage with pending approvals & unacknowledged notice
      expect(by_cat["cutoff_problems"]["severity"]).to eq("critical")
      expect(by_cat["cutoff_problems"]["details"]).to include("stage" => "4h", "unacknowledged_notice" => true)
      expect(by_cat["cutoff_problems"]["details"]["pending_approval_count"]).to be >= 1
      expect(by_cat["cutoff_problems"]["review_path"]).to eq("/companies/#{company.id}/timekeeping-review?status=needs_review")

      # Leave (p3.05): Ana + Ben + Sam
      expect(by_cat["leave"]["count"]).to eq(3)
      expect(by_cat["leave"]["details"]).to include("upcoming_soon_count" => 2)
      expect(by_cat["leave"]["summary"]).to eq("3 leave requests waiting for a decision (2 starting within 7 days). 1 is for a day that has passed.")
      expect(by_cat["leave"]["review_path"]).to eq("/companies/#{company.id}/timekeeping-leave")

      # Locked PINs (p3.04): Ana + Sam
      expect(by_cat["locked_pins"]["count"]).to eq(2)
      expect(by_cat["locked_pins"]["severity"]).to eq("critical")
      expect(by_cat["locked_pins"]["review_path"]).to eq("/companies/#{company.id}/timekeeping-kiosks")

      # Statement requests (p3.07): Ana + Ben + Sam
      expect(by_cat["statement_requests"]["count"]).to eq(3)
      expect(by_cat["statement_requests"]["review_path"]).to eq("/companies/#{company.id}/timekeeping-pay-stubs")

      # Privacy: never expose pay rates, emails, or other company workers
      expect(response.body).not_to include("24.50", "31.75", "ana.secret@demo-clock.example", "ben.secret@demo-clock.example", other_emp.full_name)
    end

    context "when one pending request spans several past days" do
      let(:ana_leave_start_date) { Date.new(2026, 12, 15) }

      it "uses days for that request" do
        get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
        leave = response.parsed_body.fetch("attention_items").find { |row| row["category"] == "leave" }
        expect(leave.fetch("summary")).to end_with("1 is for days that have passed.")
      end
    end

    it "omits admin-only locked_pins and kiosk link for staff who lack manage_client_administration" do
      allow(StaffRolePolicy).to receive(:allowed?).and_call_original
      allow(StaffRolePolicy).to receive(:allowed?)
        .with(config_only_accountant, :manage_client_administration, company: company)
        .and_return(false)

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(config_only_accountant)
      expect(response).to have_http_status(:ok), response.body

      body = response.parsed_body
      categories = body["categories"].map { |row| row["category"] }
      expect(categories).not_to include("locked_pins")
      expect(body["attention_items"].map { |row| row["review_path"] }).not_to include("/companies/#{company.id}/timekeeping-kiosks")
    end

    it "scopes time supervisor strictly to their review group, excludes self-review items, and only links to /supervisor* paths" do
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      body = response.parsed_body
      expect(body["scope"]).to eq("supervisor")

      # Every link must be an authorized /supervisor* route (never /companies/:id/*)
      all_paths = (body["categories"] + body["attention_items"]).map { |row| row["review_path"] }
      expect(all_paths).to all(start_with("/supervisor"))
      expect(all_paths).not_to include(match(%r{/companies/|timekeeping-work-details|timekeeping-kiosks}))

      by_cat = body["attention_items"].index_by { |row| row["category"] }
      expect(by_cat.keys).to contain_exactly(
        "open_clocks",
        "pending_time_and_overtime",
        "missing_work_categories",
        "cutoff_problems",
        "leave",
        "locked_pins",
        "statement_requests"
      )

      # Open clocks: ONLY Ana (North), NOT Ben (South)
      expect(by_cat["open_clocks"]["count"]).to eq(1)
      expect(by_cat["open_clocks"]["review_path"]).to eq("/supervisor?flag=stuck")

      # Pending time & overtime: ONLY Ana's 2 shifts (Sam's own shift is excluded by self-review policy!)
      expect(by_cat["pending_time_and_overtime"]["count"]).to eq(2)
      expect(by_cat["pending_time_and_overtime"]["review_path"]).to eq("/supervisor?status=pending")

      # Missing work categories: ONLY Ana's 1 shift (Sam's own shift excluded!)
      expect(by_cat["missing_work_categories"]["count"]).to eq(1)
      expect(by_cat["missing_work_categories"]["review_path"]).to eq("/supervisor?status=needs_review&flag=missing_category")

      # Leave: ONLY Ana (Ben is in South; Sam is self!)
      expect(by_cat["leave"]["count"]).to eq(1)
      expect(by_cat["leave"]["review_path"]).to eq("/supervisor/leave")

      # Locked PINs: ONLY Ana (Sam is self!)
      expect(by_cat["locked_pins"]["count"]).to eq(1)
      expect(by_cat["locked_pins"]["review_path"]).to eq("/supervisor/kiosk-pins")

      # Statement requests: ONLY Ana (Ben is in South; Sam is self!)
      expect(by_cat["statement_requests"]["count"]).to eq(1)
      expect(by_cat["statement_requests"]["review_path"]).to eq("/supervisor/pay-stubs")

      # Who's working: ONLY Ana, NEVER Ben or Olga
      working_names = body["whos_working"]["working"].map { |row| row["full_name"] }
      expect(working_names).to eq([ ana.full_name ])
      expect(response.body).not_to include(ben.full_name, other_emp.full_name, "24.50", "ana.secret@demo-clock.example")
    end

    it "surfaces locked/overdue cutoff problems after the cutoff passes and clears when nothing is pending" do
      # Move past the Dec 17 12:00 Guam cutoff -> locked stage
      travel_to(guam.local(2026, 12, 17, 13, 0, 0))
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body

      cutoff_item = response.parsed_body["attention_items"].find { |row| row["category"] == "cutoff_problems" }
      expect(cutoff_item).to be_present
      expect(cutoff_item["severity"]).to eq("critical")
      expect(cutoff_item["summary"]).to include("Cutoff passed")
      expect(cutoff_item["details"]).to include("state" => "locked", "stage" => "locked")

      # Approve all pending completed shifts (authorizing OT where applicable) and acknowledge the cutoff notice
      decide_shift!(@ana_ot_shift, actor: org_admin, review_status: "approved", overtime_authorization_status: "approved")
      decide_shift!(@ana_missing_cat_shift, actor: org_admin, review_status: "approved", overtime_authorization_status: "approved")
      decide_shift!(@sam_self_shift, actor: org_admin, review_status: "approved", overtime_authorization_status: "approved")

      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      notice = response.parsed_body["notice"]
      if notice.present?
        post "/api/v1/admin/timekeeping_cutoff/acknowledge",
          params: { notice_id: notice["notice_id"], stage: notice["stage"] }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:ok), response.body
      end

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      by_cat = response.parsed_body["categories"].index_by { |row| row["category"] }
      expect(by_cat["pending_time_and_overtime"]["count"]).to eq(0)
      expect(by_cat["missing_work_categories"]["count"]).to eq(0)
      expect(by_cat["cutoff_problems"]["count"]).to eq(0)
      active_cats = response.parsed_body["attention_items"].map { |row| row["category"] }
      expect(active_cats).not_to include("pending_time_and_overtime", "missing_work_categories", "cutoff_problems")
    end

    it "returns graceful empty state for a supervisor with no assigned review groups" do
      get "/api/v1/supervisor/today", headers: staff_headers(ungrouped_supervisor)
      expect(response).to have_http_status(:ok), response.body

      body = response.parsed_body
      expect(body["review_groups_assigned"]).to be(false)
      expect(body["attention_items"]).to be_empty
      expect(body["whos_working"]["working"]).to be_empty
      expect(body["whos_working"]["review_groups_assigned"]).to be(false)
    end
  end

  describe "live Who's Working transitions across clock-in, break start, break end, and clock-out" do
    it "updates immediately for both supervisor and staff across every punch and break transition" do
      # Initially nobody is clocked in
      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body["working"]).to be_empty

      # 1. Ana clocks in via phone at 10:00 Guam
      post "/api/v1/employee/clock/in",
        params: { action_key: "live-in-1", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:created), response.body

      # Advance 15 minutes and verify Who's Working shows working + site + work category + elapsed
      travel 15.minutes
      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["working"].sole
      expect(row).to include(
        "full_name" => ana.full_name,
        "status" => "working",
        "site_name" => "Harbor Kitchen",
        "work_category_name" => "Line Cook",
        "elapsed_seconds" => 900,
        "break_elapsed_seconds" => nil,
        "stale" => false
      )

      # 2. Ana starts a paid rest break
      post "/api/v1/employee/clock/breaks/start",
        params: { action_key: "live-break-start-1", break_type: "paid_rest" }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:created), response.body

      travel 6.minutes
      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["working"].sole
      expect(row).to include(
        "status" => "on_break",
        "break_type" => "paid_rest",
        "break_type_label" => nil,
        "break_elapsed_seconds" => 360
      )
      expect(row["on_break_since"]).to be_present
      expect(response.parsed_body["summary"]).to include("working_count" => 0, "on_break_count" => 1)

      # 3. Ana ends break -> back to working
      post "/api/v1/employee/clock/breaks/end",
        params: { action_key: "live-break-end-1" }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["working"].sole
      expect(row).to include("status" => "working", "on_break_since" => nil, "break_elapsed_seconds" => nil, "break_type_label" => nil)

      # 4. Ana clocks out -> immediately gone from Who's Working
      travel 10.minutes
      post "/api/v1/employee/clock/out",
        params: { action_key: "live-out-1" }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["working"]).to be_empty
      expect(response.parsed_body["summary"]).to include("total_clocked_in" => 0, "working_count" => 0, "on_break_count" => 0)

      # Staff cheap whos_working endpoint mirrors supervisor live feed + handles ungrouped staff gracefully
      post "/api/v1/employee/clock/in",
        params: { action_key: "live-in-staff-check", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:created), response.body

      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body["working"].map { |r| r["full_name"] }).to eq([ ana.full_name ])

      ungrouped_admin = create(:user, role: :org_admin, organization: organization, company: company,
        name: "Ursa Admin", email: "ursa.today@demo-clock.example", clerk_id: "user_today_ungrouped_admin")
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(ungrouped_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["review_groups_assigned"]).to be(false)
      # p2.49: a firm admin outside every group still sees who's in, view only.
      expect(response.parsed_body["working"].sole).to include("full_name" => ana.full_name, "view_only" => true)
    end
  end

  describe "firm owners and admins see everyone clocked in without a review group (p2.49)" do
    let(:board_paths) { %w[/api/v1/admin/timekeeping_today/whos_working /api/v1/admin/timekeeping_team/whos_working] }

    def staff_user(role, key, target: company, **attributes)
      create(:user, role: role, organization: target.organization, company: target, name: "#{key.capitalize} Staff",
        email: "#{key}.today@demo-clock.example", clerk_id: "user_today_#{key}", **attributes)
    end

    def clock_in!(user, link, key)
      post "/api/v1/employee/clock/in", params: { action_key: key, site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(user, link)
      expect(response).to have_http_status(:created), response.body
    end

    before do
      ENV[DemoOutbound::ENV_KEY] += ",manager.today@demo-clock.example,viewer.today@demo-clock.example"
      travel_to(now_guam)
      clock_in!(worker_ana, link_ana, "team-ana")
      clock_in!(worker_ben, link_ben, "team-ben")
      travel 30.minutes
    end

    it "shows an owner or admin in no group everyone, with nothing beyond the listed fields" do
      %w[super_admin org_admin admin].each_with_index do |role, index|
        user = staff_user(role, "whole#{index}")
        board_paths.each do |path|
          get path, headers: staff_headers(user)
          expect(response).to have_http_status(:ok), "#{role} #{path}: #{response.body}"
          body = response.parsed_body
          expect(body).to include("review_groups_assigned" => false, "whole_team" => true)
          expect(body["working"].map { |row| row["full_name"] }).to contain_exactly(ana.full_name, ben.full_name)
          # Written out by hand: a field added in the code has to be added here on purpose too.
          expect(body["working"].map(&:keys)).to all(match_array(%w[
            employee_id full_name shift_id status clocked_in_at elapsed_seconds work_category_name view_only
          ]))
          expect(body.keys).to match_array(%w[
            company_id timezone as_of work_date review_groups_assigned whole_team working scheduled_not_clocked_in summary
          ])
          expect(body["working"]).to all(include("view_only" => true, "elapsed_seconds" => 1800))
          expect(body["summary"]).to include("total_clocked_in" => 2, "working_count" => 2)
          expect(response.body).not_to include("Harbor Kitchen", "latitude", "longitude", "\"notes\"", "allowed_work_categories", "24.50", "31.75", other_emp.full_name)
        end
      end
    end

    it "says only that someone outside the groups is on a break, never the break's name, kind or times" do
      type = TimekeepingBreakType.create!(company: company, name: "Blood sugar check", kind: "paid_rest", paid: true, expected_minutes: 10, sort_order: 50, created_by_user: org_admin)
      shift = TimekeepingShift.active.find_by!(company_id: company.id, clock_subject_id: ensure_subject(ana).id)
      post "/api/v1/employee/clock/breaks/start", headers: phone_headers_for(worker_ana, link_ana),
        params: { action_key: "named-break", company_break_type_id: type.id.to_s }.to_json
      expect(response).to have_http_status(:created), response.body
      expect(shift.reload.status).to eq("on_break")
      travel 5.minutes

      admin = staff_user(:org_admin, "whole")
      (board_paths + [ "/api/v1/admin/timekeeping_today" ]).each do |path|
        get path, headers: staff_headers(admin)
        expect(response).to have_http_status(:ok), response.body
        expect(response.body).not_to match(/blood sugar|break_type|on_break_since|break_elapsed|before_break|break_options|paid_rest/i)
        board = response.parsed_body["whos_working"] || response.parsed_body
        row = board["working"].find { |person| person["full_name"] == ana.full_name }
        expect(row).to include("status" => "on_break", "view_only" => true, "elapsed_seconds" => 2100)
        expect(board["summary"]).to include("working_count" => 1, "on_break_count" => 1)
      end

      # Ana's own reviewer still reads it.
      get board_paths.first, headers: staff_headers(config_only_accountant)
      expect(response.parsed_body["working"].find { |person| person["full_name"] == ana.full_name }).to include("break_type_label" => "Blood sugar check")

      # An admin who reviews only North still doesn't, for someone in South.
      north_admin = staff_user(:org_admin, "north")
      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.assign_reviewer!(company: company, review_group_id: @north, user_id: north_admin.id, authorize: ->(_locked) { org_admin })
      end
      post "/api/v1/employee/clock/breaks/start", headers: phone_headers_for(worker_ben, link_ben),
        params: { action_key: "named-break-ben", company_break_type_id: type.id.to_s }.to_json
      expect(response).to have_http_status(:created), response.body
      get board_paths.first, headers: staff_headers(north_admin)
      rows = response.parsed_body["working"].index_by { |person| person["full_name"] }
      expect(rows[ana.full_name]).to include("break_type_label" => "Blood sugar check")
      expect(rows[ben.full_name].to_json).to include("on_break")
      expect(rows[ben.full_name].to_json).not_to match(/blood sugar|break_type|break_since|break_elapsed/i)
    end

    it "lists people in no group once they clock in, and never who is scheduled outside the viewer's groups" do
      nia = create(:employee, company: company, department: nil, first_name: "Nia", last_name: "Nogroup")
      TimekeepingShift.create!(company_id: company.id, clock_subject: ensure_subject(nia), module_switch: @phone_switch, status: "working",
        entry_source: "manual_recovery", clocked_in_at: 1.hour.ago, clock_in_work_date: PayrollBusinessClock.today,
        workweek_started_on: PayrollBusinessClock.today - PayrollBusinessClock.today.wday, timezone: PayrollBusinessClock::TIME_ZONE)
      TimekeepingScheduledShift.create!(company: company, employee: sam_emp, clock_subject: ensure_subject(sam_emp),
        work_date: PayrollBusinessClock.today, starts_at: 2.hours.from_now, ends_at: 6.hours.from_now, status: "scheduled", created_by_user: org_admin)

      get board_paths.first, headers: staff_headers(staff_user(:org_admin, "whole"))
      expect(response.parsed_body["working"].map { |row| row["full_name"] }).to include(nia.full_name)
      expect(response.parsed_body["scheduled_not_clocked_in"]).to eq([])
      expect(response.parsed_body["summary"]).to include("total_clocked_in" => 3, "starting_count" => 0, "late_count" => 0, "missed_count" => 0, "upcoming_count" => 0)
      expect(response.body).not_to include(sam_emp.full_name, "scheduled_shift")

      # A reviewer who isn't an owner or admin still sees only their own groups.
      get board_paths.first, headers: staff_headers(config_only_accountant)
      expect(response.parsed_body["working"].map { |row| row["full_name"] }).to contain_exactly(ana.full_name, ben.full_name)
      expect(response.parsed_body["working"]).to all(satisfy { |row| !row.key?("view_only") })
      expect(response.parsed_body["whole_team"]).to be(false)
    end

    it "keeps full rows for an admin's own groups and view-only rows for the rest, and counts only their own as needing them" do
      admin = staff_user(:org_admin, "north")
      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.assign_reviewer!(company: company, review_group_id: @north, user_id: admin.id, authorize: ->(_locked) { org_admin })
      end
      board_paths.each do |path|
        get path, headers: staff_headers(admin)
        rows = response.parsed_body["working"].index_by { |row| row["full_name"] }
        expect(rows[ana.full_name]).to include("site_name" => "Harbor Kitchen")
        expect(rows[ana.full_name]).not_to have_key("view_only")
        expect(rows[ben.full_name]).to include("view_only" => true)
        expect(rows[ben.full_name]).not_to have_key("site_name")
      end

      # Scheduled people come from the admin's own group only, in the list and in its counts.
      cal = create(:employee, company: company, department: nil, first_name: "Cal", last_name: "North")
      dee = create(:employee, company: company, department: nil, first_name: "Dee", last_name: "South")
      TenantScope.with_company(company.id) do
        { cal => @north, dee => @south }.each do |person, group|
          Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: person.id, params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: group },
            authorize: ->(_locked) { org_admin })
        end
      end
      travel 1.minute
      [ cal, dee ].each do |person|
        TimekeepingScheduledShift.create!(company: company, employee: person, clock_subject: ensure_subject(person),
          work_date: PayrollBusinessClock.today, starts_at: 2.hours.from_now, ends_at: 6.hours.from_now, status: "scheduled", created_by_user: org_admin)
      end
      get board_paths.first, headers: staff_headers(admin)
      expect(response.parsed_body["scheduled_not_clocked_in"].map { |row| row["full_name"] }).to eq([ cal.full_name ])
      expect(response.parsed_body["summary"]).to include("total_clocked_in" => 2, "upcoming_count" => 1)
      expect(response.body).not_to include(dee.full_name)

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(admin)
      open_clocks = response.parsed_body["categories"].find { |row| row["category"] == "open_clocks" }
      expect(open_clocks).to include("count" => 1)
      expect(response.parsed_body.dig("whos_working", "working").size).to eq(2)
    end

    it "says who can fix a clock-out left open over 12 hours, without the break, place or schedule" do
      admin = staff_user(:org_admin, "whole")
      travel_to(now_guam + 11.hours)
      get board_paths.first, headers: staff_headers(admin)
      expect(response.parsed_body["working"]).to all(satisfy { |row| !row.key?("stale") && !row.key?("ask_names") })

      # 12 hours, and well past a day: the same words either way.
      [ 12.hours, 26.hours ].each do |open_for|
        travel_to(now_guam + open_for)
        board_paths.each do |path|
          get path, headers: staff_headers(admin)
          rows = response.parsed_body["working"].index_by { |row| row["full_name"] }
          expect(rows.values.map(&:keys)).to all(match_array(%w[
            employee_id full_name shift_id status clocked_in_at elapsed_seconds work_category_name view_only stale stale_reason ask_names
          ]))
          expect(rows[ana.full_name]).to include("stale_reason" => "overdue_auto_close", "ask_names" => [ "Carl Config", "Rosa Admin", "Sam Supervisor" ])
          expect(rows[ben.full_name]).to include("stale_reason" => "overdue_auto_close", "ask_names" => [ "Carl Config", "Rosa Admin" ])
          expect(response.body).not_to include("Harbor Kitchen", "scheduled_shift", "@demo-clock.example")
        end
      end

      # Someone who reviews them gets the full row to act on, and no one to ask.
      get board_paths.first, headers: staff_headers(config_only_accountant)
      expect(response.parsed_body["working"]).to all(include("stale" => true, "stale_reason" => "overdue_auto_close"))
      expect(response.parsed_body["working"]).to all(satisfy { |row| !row.key?("ask_names") && !row.key?("own_record") })

      # With nobody left to review South, the list is empty rather than wrong.
      TenantScope.with_company(company.id) { TimekeepingReviewGroupReviewer.where(review_group_id: @south).update_all(status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id) }
      get board_paths.first, headers: staff_headers(admin)
      expect(response.parsed_body["working"].find { |row| row["full_name"] == ben.full_name }["ask_names"]).to eq([])
    end

    # Anyone named here can fix the clock-out: the server takes their answer.
    it "never names the worker themself, or someone who can't review this company any more" do
      admin = staff_user(:org_admin, "whole")
      names = lambda do
        get board_paths.first, headers: staff_headers(admin)
        response.parsed_body["working"].to_h { |row| [ row["full_name"], row["ask_names"] ] }
      end
      travel_to(now_guam + 12.hours)
      expect(names.call[ana.full_name]).to eq([ "Carl Config", "Rosa Admin", "Sam Supervisor" ])

      # Sam reviews Ana's group and works there too: nobody fixes their own shift.
      TimekeepingShift.create!(company_id: company.id, clock_subject: ensure_subject(sam_emp), module_switch: @phone_switch, status: "working",
        entry_source: "manual_recovery", clocked_in_at: 13.hours.ago, clock_in_work_date: PayrollBusinessClock.today,
        workweek_started_on: PayrollBusinessClock.today - PayrollBusinessClock.today.wday, timezone: PayrollBusinessClock::TIME_ZONE)
      allow(Timekeeping::ShiftReview).to receive(:resolve_shift_review_group_id).and_wrap_original do |original, **arguments|
        arguments[:shift].clock_subject.employee_id == sam_emp.id ? @north : original.call(**arguments)
      end
      expect(names.call).to include(sam_emp.full_name => [ "Carl Config", "Rosa Admin" ], ana.full_name => [ "Carl Config", "Rosa Admin", "Sam Supervisor" ])

      # Both are still listed as reviewers, but one lost the client and the other's time here ran out.
      config_only_accountant.company_assignments.where(company: company).delete_all
      supervisor.company_assignments.where(company: company).update_all(expires_at: 1.minute.ago)
      expect(names.call[ana.full_name]).to eq([ "Rosa Admin" ])

      org_admin.update_columns(active: false)
      expect(names.call[ana.full_name]).to eq([])
    end

    it "looks up who to ask with the same number of queries however many people and shifts there are" do
      admin = staff_user(:org_admin, "whole")
      travel_to(now_guam + 12.hours)
      queries = lambda do
        count = 0
        counter = ->(*, payload) { count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) }
        board = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          Timekeeping::TeamActivity.new.whos_working_payload(company: company, actor: admin)
        end
        expect(board["working"]).to all(include("ask_names"))
        [ count, board["working"].find { |row| row["full_name"] == ben.full_name }["ask_names"] ]
      end
      queries.call
      before, = queries.call

      managers = Array.new(4) do |index|
        user = create(:user, role: :manager, organization: organization, company: company, name: "Zed Manager #{index}", email: "zed#{index}@example.test", clerk_id: "user_today_zed#{index}")
        CompanyAssignment.find_or_create_by!(user: user, company: company)
        TimekeepingReviewGroupReviewer.create!(company: company, review_group_id: @south, user: user, assigned_by_user: org_admin, assigned_at: Time.current)
        user
      end
      managers.first.company_assignments.delete_all
      3.times do |index|
        worker = create(:employee, company: company, department: nil, first_name: "Extra#{index}", last_name: "Worker")
        TimekeepingShift.create!(company_id: company.id, clock_subject: ensure_subject(worker), module_switch: @phone_switch, status: "working",
          entry_source: "manual_recovery", clocked_in_at: 13.hours.ago, clock_in_work_date: PayrollBusinessClock.today,
          workweek_started_on: PayrollBusinessClock.today - PayrollBusinessClock.today.wday, timezone: PayrollBusinessClock::TIME_ZONE)
      end
      # The first new manager lost the client, so the next one is named.
      expect(queries.call).to eq([ before, [ "Carl Config", "Rosa Admin", "Zed Manager 1" ] ])
    end

    it "shows a groupless admin's Today with the board and no review work" do
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(staff_user(:org_admin, "whole"))
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["review_groups_assigned"]).to be(false)
      expect(response.parsed_body.dig("whos_working", "working").size).to eq(2)
      expect(response.parsed_body["categories"].map { |row| row["category"] }).not_to include("open_clocks", "pending_time_and_overtime")
    end

    it "keeps everything else behind the review group, and adds nobody to one" do
      admin = staff_user(:org_admin, "whole")
      shift = TimekeepingShift.active.find_by!(company_id: company.id, clock_subject_id: ensure_subject(ana).id)
      board_paths.each { |path| get path, headers: staff_headers(admin) }
      expect(TimekeepingReviewGroupReviewer.where(user_id: admin.id)).to be_empty

      base = "/api/v1/admin"
      %W[
        #{base}/timekeeping_team/activity
        #{base}/timekeeping_reviews
        #{base}/timekeeping_reviews/shifts/#{shift.id}
        #{base}/timekeeping_reviews/batches
      ].each do |path|
        get path, params: { from_date: "2026-12-13", to_date: "2026-12-19" }, headers: staff_headers(admin)
        expect(response).to have_http_status(:forbidden), "GET #{path} answered #{response.status}: #{response.body.first(300)}"
        expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
      end

      key = -> { SecureRandom.hex(8) }
      person = { employee_id: ana.id, shift_id: shift.id.to_s, reason: "Trying from the board" }
      now = Time.current.iso8601
      writes = {
        "timekeeping_team/staff_assisted_entries" => { employee_id: ana.id, clocked_in_at: 3.days.ago.iso8601, clocked_out_at: (3.days.ago + 2.hours).iso8601,
          reason: "Trying from the board", recovery_source: "missed_punch" },
        "timekeeping_team/staff_assisted_clock_ins" => { employee_id: sam_emp.id, clocked_in_at: now, reason: "Trying from the board" },
        "timekeeping_team/staff_assisted_clock_outs" => person.merge(clocked_out_at: now),
        "timekeeping_team/staff_assisted_break_starts" => person.merge(break_type: "paid_rest"),
        "timekeeping_team/staff_assisted_break_ends" => person,
        "timekeeping_team/staff_assisted_category_switches" => person.merge(work_category_id: @category.to_s, switched_at: now),
        "timekeeping_reviews/shifts/#{shift.id}/decisions" => { review_status: "approved", reason: "Trying", expected_correction_revision: 0,
          expected_decision_number: 0, expected_revision_token: "x" },
        "timekeeping_reviews/shifts/#{shift.id}/corrections" => { corrected_clocked_in_at: 2.hours.ago.iso8601, corrected_clocked_out_at: now,
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, reason: "Trying", expected_correction_revision: 0,
          expected_decision_number: 0, expected_revision_token: "x" }
      }
      expect do
        writes.each do |path, payload|
          post "#{base}/#{path}", params: payload.merge(action_key: key.call).to_json, headers: staff_headers(admin)
          expect(response).to have_http_status(:forbidden), "POST #{path} answered #{response.status}: #{response.body.first(300)}"
          expect(response.parsed_body["code"]).to eq("reviewer_scope_required"), "POST #{path}: #{response.body.first(300)}"
        end
      end.not_to change { [ TimekeepingShift.count, TimekeepingBreak.count, TimekeepingShiftReviewDecision.count, TimekeepingShiftCorrection.count, shift.reload.updated_at ] }
    end

    it "refuses returning a finished shift, one at a time or in bulk, from an admin in no group" do
      admin = staff_user(:org_admin, "whole")
      post "/api/v1/employee/clock/out", params: { action_key: "team-ana-out" }.to_json, headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:ok), response.body
      shift = TimekeepingShift.find_by!(company_id: company.id, clock_subject_id: ensure_subject(ana).id)
      # The version a real reviewer sees, so only the missing review group can refuse this.
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(config_only_accountant)
      expect(response).to have_http_status(:ok), response.body
      seen = response.parsed_body.fetch("shift").fetch("source_revision")
      version = { expected_correction_revision: seen.fetch("correction_revision"), expected_decision_number: seen.fetch("decision_number"),
        expected_revision_token: seen.fetch("revision_token") }

      expect do
        %w[needs_correction approved denied].each do |status|
          post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/decisions", headers: staff_headers(admin),
            params: version.merge(review_status: status, reason: "Please check the end time", action_key: "one-#{status}").to_json
          expect(response).to have_http_status(:forbidden), "#{status}: #{response.body}"
          expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
          next if status == "denied" # Bulk review only approves or returns.

          post "/api/v1/admin/timekeeping_reviews/bulk_decisions", headers: staff_headers(admin),
            params: { review_status: status, reason: "Please check the end time", action_key: "bulk-#{status}", items: [ version.merge(shift_id: shift.id) ] }.to_json
          expect(response).to have_http_status(:forbidden), "bulk #{status}: #{response.body}"
          expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
        end
      end.not_to change { [ TimekeepingShiftReviewDecision.count, shift.reload.attributes ] }
    end

    it "keeps today's rule for managers and accountants in no group" do
      { manager: "mona", accountant: "abe" }.each do |role, name|
        user = staff_user(role, name)
        CompanyAssignment.create!(user: user, company: company, granted_by: org_admin, client_management: role == :accountant)
        get board_paths.first, headers: staff_headers(user)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("review_groups_assigned" => false, "whole_team" => false, "working" => [])
        get board_paths.second, headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
      end
    end

    it "stays closed to another firm's admin, clients, employees, supervisors and support sessions" do
      outsider = staff_user(:org_admin, "outsider", target: create(:company, organization: create(:organization)))
      admin = staff_user(:org_admin, "whole")
      client_manager = staff_user(:client, "manager", client_access_level: "manager")
      client_viewer = staff_user(:client, "viewer", client_access_level: "viewer")
      [ client_manager, client_viewer ].each { |user| CompanyAssignment.create!(user: user, company: company) }

      board_paths.each do |path|
        [ outsider, client_manager, client_viewer, worker_ana, ungrouped_supervisor ].each do |user|
          get path, headers: staff_headers(user)
          expect(response).to have_http_status(:forbidden), "#{user.name} #{path} answered #{response.status}"
          expect(response.body).not_to include(ana.full_name, ben.full_name)
        end
        get path, headers: staff_headers(admin, act: { "sub" => grantor.clerk_id })
        expect(response).to have_http_status(:forbidden), "Sign in as #{path} answered #{response.status}"
        get path, headers: staff_headers(admin).merge(ViewAsGrant::HEADER => "not-a-real-grant")
        expect(response).not_to have_http_status(:ok)
        expect(response.body).not_to include(ana.full_name, ben.full_name)
      end

      # Their other company shows its own people, never this one's.
      get board_paths.first, headers: staff_headers(admin, target: other_company)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["working"]).to be_empty
    end
  end

  describe "review finding regressions (B1, SF1, SF2, SF3)" do
    let(:setup_time) { guam.local(2026, 10, 1, 9, 0, 0) }

    it "B1: counts only completed pending/needs_correction missing-category shifts for workers with assigned categories, aligns across 45-day window 1:1 with review_path, excludes self-review from Today count, and clears on approval" do
      travel_to(now_guam)

      # Create an optional-category worker (assigned to North Kitchen with NO work categories)
      optional_emp = create(:employee, company: company, department: nil, first_name: "Nora", last_name: "NoCat",
        email: "nora.nocat@demo-clock.example", pay_rate: 20.00)
      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.assign_worker!(
          company: company, employee_id: optional_emp.id,
          params: { site_ids: [ @site ], work_category_ids: [], review_group_id: @north },
          authorize: ->(_locked) { org_admin }
        )

        # Counted: Ana (has assigned category) pending shift missing category
        @pending_missing = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 14, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 13, 0, 0), with_category: false
        )
        # Counted: Ana needs_correction shift missing category
        @needs_corr_missing = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 13, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 13, 13, 0, 0), with_category: false
        )
        # Counted: Ana 45-day-old pending shift missing category (within 90-day lookback, beyond old 30-day mismatch)
        @older_45d_missing = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 11, 2, 9, 0, 0),
          clocked_out_at: guam.local(2026, 11, 2, 13, 0, 0), with_category: false
        )
        # Self-review: Sam Supervisor's OWN pending missing-category shift.
        # Excluded from Sam's actionable Today count, while shown read-only as self_review_blocked in ShiftReview.
        @sam_self_missing = create_completed_shift(
          employee: sam_emp, clocked_in_at: guam.local(2026, 12, 14, 10, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 12, 0, 0), with_category: false
        )
        # NOT counted: Ana approved shift missing category
        @approved_missing = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 12, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 12, 13, 0, 0), with_category: false
        )
        # NOT counted: Ana denied shift missing category
        @denied_missing = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 11, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 11, 13, 0, 0), with_category: false
        )
        # NOT counted: Ana OPEN active shift without category
        TimekeepingShift.create!(
          company_id: company.id, clock_subject: ensure_subject(ana), module_switch: @phone_switch,
          status: "working", entry_source: "manual_recovery",
          clocked_in_at: now_guam - 1.hour, clock_in_work_date: PayrollBusinessClock.date_for(now_guam),
          workweek_started_on: PayrollBusinessClock.date_for(now_guam) - PayrollBusinessClock.date_for(now_guam).wday,
          timezone: PayrollBusinessClock::TIME_ZONE, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
        # NOT counted: Nora (no assigned categories) pending shift missing category
        create_completed_shift(
          employee: optional_emp, clocked_in_at: guam.local(2026, 12, 14, 14, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 18, 0, 0), with_category: false
        )
      end

      decide_shift!(@needs_corr_missing, actor: org_admin, review_status: "needs_correction", reason: "Fix category")
      decide_shift!(@approved_missing, actor: org_admin, review_status: "approved", reason: "Approved anyway")
      decide_shift!(@denied_missing, actor: org_admin, review_status: "denied", reason: "Duplicate entry")

      # Check Today attention for supervisor (North Kitchen): counts Ana's 3 shifts (including 45d-old) and excludes Sam's own shift
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      missing_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "missing_work_categories" }
      expect(missing_cat["count"]).to eq(3)
      expect(missing_cat["review_path"]).to eq("/supervisor?status=needs_review&flag=missing_category")

      # Following the emitted filter query returns Ana's exact 3 actionable shifts plus Sam's own shift flagged self_review_blocked
      query = URI.parse(missing_cat["review_path"]).query
      get "/api/v1/supervisor/timekeeping_reviews?#{query}", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      returned_shifts = response.parsed_body["shifts"]
      actionable_ids = returned_shifts.reject { |row| row["self_review_blocked"] }.map { |row| row["id"].to_i }
      blocked_ids = returned_shifts.select { |row| row["self_review_blocked"] }.map { |row| row["id"].to_i }
      expect(actionable_ids).to contain_exactly(@pending_missing.id, @needs_corr_missing.id, @older_45d_missing.id)
      expect(blocked_ids).to eq([ @sam_self_missing.id ])

      # Same 1:1 parity on staff endpoint (org_admin is not Sam, so all 4 shifts are actionable and counted 1:1)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      staff_missing = response.parsed_body["attention_items"].find { |row| row["category"] == "missing_work_categories" }
      expect(staff_missing["count"]).to eq(4)
      expect(staff_missing["review_path"]).to eq("/companies/#{company.id}/timekeeping-review?status=needs_review&flag=missing_category")

      staff_query = URI.parse(staff_missing["review_path"]).query
      get "/api/v1/admin/timekeeping_reviews?#{staff_query}", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["shifts"].map { |row| row["id"].to_i })
        .to contain_exactly(@pending_missing.id, @needs_corr_missing.id, @older_45d_missing.id, @sam_self_missing.id)

      # Approving Ana's 3 missing-category shifts clears supervisor's missing_work_categories count to 0
      decide_shift!(@pending_missing, actor: org_admin, review_status: "approved", reason: "Confirmed")
      decide_shift!(@needs_corr_missing, actor: org_admin, review_status: "approved", reason: "Confirmed")
      decide_shift!(@older_45d_missing, actor: org_admin, review_status: "approved", reason: "Confirmed")

      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      cleared_cat = response.parsed_body["categories"].find { |row| row["category"] == "missing_work_categories" }
      expect(cleared_cat["count"]).to eq(0)
    end

    it "SF1: routes needs_correction shifts visibly via review_path, tracks superseded approvals, and excludes denied shifts" do
      travel_to(now_guam)

      TenantScope.with_company(company.id) do
        @shift_nc = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 14, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 13, 0, 0), with_category: true
        )
        # Put @shift_superseded in the prior workweek (Dec 11) so correcting it does not
        # invalidate @shift_nc's Dec 13-19 workweek material fingerprint.
        @shift_superseded = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 11, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 11, 13, 0, 0), with_category: true
        )
        @shift_denied = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 16, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 16, 19, 0, 0), with_category: false
        )
      end

      decide_shift!(@shift_nc, actor: org_admin, review_status: "needs_correction", reason: "Verify punch")
      decide_shift!(@shift_superseded, actor: org_admin, review_status: "approved", reason: "Initial approval")
      decide_shift!(@shift_denied, actor: org_admin, review_status: "denied", reason: "Not worked")

      # Only needs_correction shift is actionable -> emits ?status=needs_correction and review queue shows it!
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat["count"]).to eq(1)
      expect(pending_cat["review_path"]).to eq("/supervisor?status=needs_correction")

      get "/api/v1/supervisor/timekeeping_reviews?#{URI.parse(pending_cat['review_path']).query}", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["shifts"].map { |row| row["id"].to_i }).to eq([ @shift_nc.id ])

      # Record a correction on @shift_superseded -> supersedes the earlier approval so it re-enters as pending!
      correct_shift!(
        @shift_superseded,
        actor: org_admin,
        clocked_in_at: guam.local(2026, 12, 11, 9, 0, 0),
        clocked_out_at: guam.local(2026, 12, 11, 14, 0, 0),
        reason: "Added missed 1h"
      )

      # Now BOTH pending (superseded) and needs_correction are actionable -> emits ?status=needs_review!
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat["count"]).to eq(2)
      expect(pending_cat["details"]).to include("pending_approval_count" => 2, "needs_correction_count" => 1)
      expect(pending_cat["review_path"]).to eq("/supervisor?status=needs_review")

      # Clicking review_path shows BOTH shifts (and excludes the denied shift!)
      get "/api/v1/supervisor/timekeeping_reviews?#{URI.parse(pending_cat['review_path']).query}", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["shifts"].map { |row| row["id"].to_i }).to contain_exactly(@shift_nc.id, @shift_superseded.id)
    end

    it "SF2: uses real ShiftReview overtime policy and never flags a confirmed exempt worker's 10h shift as overtime" do
      travel_to(now_guam)

      salaried_emp = create(:employee, company: company, department: nil, employment_type: "salary",
        first_name: "Elena", last_name: "Exempt", email: "elena.exempt@demo-clock.example", pay_rate: 75_000)
      salaried_user = create(:user, role: :portal_employee, organization: organization, company: company,
        name: "Elena Exempt", email: "elena.today@demo-clock.example", clerk_id: "user_today_elena")
      EmployeeAccountLink.create!(user: salaried_user, company: company, employee: salaried_emp, status: "active")

      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.assign_worker!(
          company: company, employee_id: salaried_emp.id,
          params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @south },
          authorize: ->(_locked) { org_admin }
        )
        CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 8.0)

        EmployeeWorkProfile.create!(
          company: company, employee: ana, effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly", overtime_status: "nonexempt", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, source: "operator_confirmed"
        )
        EmployeeWorkProfile.create!(
          company: company, employee: salaried_emp, effective_on: Date.new(2026, 1, 1),
          pay_basis: "salary", overtime_status: "exempt", standard_weekly_hours: 40,
          exemption_reason: "Executive kitchen manager salaried exemption",
          confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
          source: "operator_confirmed"
        )

        # Non-exempt Ana: 10h shift -> MUST be flagged as overtime
        @ana_10h = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 14, 8, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 18, 0, 0), with_category: true
        )
        # Confirmed exempt Elena: 10h shift -> MUST NOT be flagged as overtime!
        @elena_exempt_10h = create_completed_shift(
          employee: salaried_emp, clocked_in_at: guam.local(2026, 12, 14, 8, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 18, 0, 0), with_category: true
        )
      end

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat["count"]).to eq(2)
      expect(pending_cat["details"]).to include("pending_approval_count" => 2, "overtime_pending_count" => 1)

      # Matches ?flag=overtime 1:1 (ONLY Ana, NOT exempt Elena!)
      get "/api/v1/admin/timekeeping_reviews?flag=overtime", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["shifts"].map { |row| row["id"].to_i }).to eq([ @ana_10h.id ])

      # Approve Elena's shift, and approve Ana's shift leaving OT authorization pending -> only Ana's is left, in the to-do list
      decide_shift!(@elena_exempt_10h, actor: org_admin, review_status: "approved", reason: "Approved exempt shift")
      decide_shift!(@ana_10h, actor: org_admin, review_status: "approved", overtime_authorization_status: "pending", reason: "Hours ok, OT pending")

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat["count"]).to eq(1)
      expect(pending_cat["details"]).to include("pending_approval_count" => 0, "overtime_pending_count" => 1)
      expect(pending_cat["review_path"]).to eq("/companies/#{company.id}/timekeeping-review?status=needs_review")
      get "/api/v1/admin/timekeeping_reviews?status=needs_review", headers: staff_headers(org_admin)
      expect(response.parsed_body["shifts"].map { |row| row["id"].to_i }).to eq([ @ana_10h.id ])
    end

    it "SF3: scopes by authorized review groups and candidate status in SQL before applying SHIFT_SCAN_LIMIT" do
      travel_to(now_guam)
      stub_const("Timekeeping::TodayAttention::SHIFT_SCAN_LIMIT", 2)

      TenantScope.with_company(company.id) do
        # 1 older pending shift in North Kitchen (Ana)
        @older_pending_north = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 11, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 11, 13, 0, 0), with_category: true
        )

        # 3 newer completed shifts in South Kitchen (Ben — outside North supervisor's group!)
        3.times do |i|
          create_completed_shift(
            employee: ben, clocked_in_at: guam.local(2026, 12, 14 + i, 9, 0, 0),
            clocked_out_at: guam.local(2026, 12, 14 + i, 13, 0, 0), with_category: true
          )
        end

        # 3 newer shifts in North Kitchen (Ana) that are cleanly APPROVED
        @newer_approved_north = 3.times.map do |i|
          create_completed_shift(
            employee: ana, clocked_in_at: guam.local(2026, 12, 14 + i, 14, 0, 0),
            clocked_out_at: guam.local(2026, 12, 14 + i, 17, 0, 0), with_category: true
          )
        end
      end

      @newer_approved_north.each do |shift|
        decide_shift!(shift, actor: org_admin, review_status: "approved", reason: "Cleanly approved")
      end

      # With SHIFT_SCAN_LIMIT=2, the 3 newer South shifts and 3 newer approved North shifts MUST NOT hide Ana's Dec 11 pending shift!
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat).to be_present
      expect(pending_cat["count"]).to eq(1)
      expect(pending_cat["details"]["pending_approval_count"]).to eq(1)
    end

    it "SF3: bounds stale-decision candidate SQL to the affected workweek neighborhood and prioritizes unapproved shifts ahead of same-week staleness checks" do
      # Week 0 (Nov 18): older genuinely pending shift that MUST never be hidden.
      travel_to(guam.local(2026, 11, 18, 18, 0, 0))
      TenantScope.with_company(company.id) do
        @oldest_pending = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 11, 18, 9, 0, 0),
          clocked_out_at: guam.local(2026, 11, 18, 13, 0, 0), with_category: true
        )
      end

      # Week 1 (Nov 23-25): 3 shifts created and approved in Week 1 BEFORE later weeks exist.
      travel_to(guam.local(2026, 11, 25, 18, 0, 0))
      TenantScope.with_company(company.id) do
        @week1_approved = [ 23, 24, 25 ].map do |day|
          create_completed_shift(
            employee: ana, clocked_in_at: guam.local(2026, 11, day, 9, 0, 0),
            clocked_out_at: guam.local(2026, 11, day, 13, 0, 0), with_category: true
          )
        end
      end
      @week1_approved.each do |shift|
        decide_shift!(shift, actor: org_admin, review_status: "approved", reason: "Week 1 approved")
      end

      # Week 3 (Dec 14): 2 shifts created and approved on Monday/Tuesday, THEN a Wednesday shift is
      # created AFTER their approval (same workweek -> triggers Priority 1 staleness check on Mon/Tue,
      # AND creates shifts AFTER Week 1's approvals!).
      travel_to(guam.local(2026, 12, 15, 18, 0, 0))
      TenantScope.with_company(company.id) do
        @week3_approved = [ 14, 15 ].map do |day|
          create_completed_shift(
            employee: ana, clocked_in_at: guam.local(2026, 12, day, 9, 0, 0),
            clocked_out_at: guam.local(2026, 12, day, 13, 0, 0), with_category: true
          )
        end
      end
      @week3_approved.each do |shift|
        decide_shift!(shift, actor: org_admin, review_status: "approved", reason: "Early Week 3 approved")
      end

      # Now on Dec 17: create a later same-week shift (approved right after), plus future-dated
      # work profile and workweek rows that do NOT overlap Week 1.
      travel_to(now_guam)
      TenantScope.with_company(company.id) do
        @week3_wed = create_completed_shift(
          employee: ana, clocked_in_at: guam.local(2026, 12, 16, 9, 0, 0),
          clocked_out_at: guam.local(2026, 12, 16, 13, 0, 0), with_category: true
        )
        EmployeeWorkProfile.create!(
          company: company, employee: ana, effective_on: Date.new(2027, 2, 1),
          pay_basis: "hourly", overtime_status: "nonexempt", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, source: "operator_confirmed"
        )
        CompanyWorkweek.where(company_id: company.id, ends_on: nil).update_all(ends_on: Date.new(2027, 1, 31))
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2027, 2, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Future Monday workweek"
        )
      end
      decide_shift!(@week3_wed, actor: org_admin, review_status: "approved", reason: "Week 3 Wed approved")

      # Verify in SQL that Week 1 approved shifts are NOT returned as candidates at all!
      TenantScope.with_company(company.id) do
        service = Timekeeping::TodayAttention.new
        base_scope = Timekeeping::ShiftReview.new.authorized_shifts_scope(
          company_id: company.id,
          target_group_ids: [ @north ],
          from_date: PayrollBusinessClock.date_for(now_guam) - Timekeeping::TodayAttention::PENDING_LOOKBACK_DAYS,
          to_date: PayrollBusinessClock.date_for(now_guam)
        ).where(status: "completed").joins(:clock_subject).where.not(timekeeping_clock_subjects: { employee_id: nil })

        candidate_ids = service.send(:filter_candidate_actionable_shifts, base_scope).pluck(:id)
        expect(candidate_ids).to include(@oldest_pending.id)
        expect(candidate_ids).not_to include(*@week1_approved.map(&:id))
      end

      # Even with SHIFT_SCAN_LIMIT=1, Priority 0 (@oldest_pending) MUST NOT be crowded out by the
      # newer same-week Priority 1 staleness candidates (@week3_approved)!
      stub_const("Timekeeping::TodayAttention::SHIFT_SCAN_LIMIT", 1)
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      pending_cat = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(pending_cat).to be_present
      expect(pending_cat["count"]).to eq(1)
      expect(pending_cat["details"]["pending_approval_count"]).to eq(1)
    end
  end

  describe "authorization boundaries, cross-company isolation, and dark-gating" do
    it "denies employees, clients, unauthorized accountants, cross-company supervisors, and View As sessions" do
      # Employee denied everywhere
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(worker_ana)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(worker_ana)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/supervisor/today", headers: staff_headers(worker_ana)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/supervisor/whos_working", headers: staff_headers(worker_ana)
      expect(response).to have_http_status(:forbidden)

      # Client denied everywhere (never 200)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(client_user)
      expect(response.status).to be_in([ 401, 403 ])
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(client_user)
      expect(response.status).to be_in([ 401, 403 ])
      get "/api/v1/supervisor/today", headers: staff_headers(client_user)
      expect(response.status).to be_in([ 401, 403 ])

      # Plain accountant without manage_client_configuration denied on admin today
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(plain_accountant)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(plain_accountant)
      expect(response).to have_http_status(:forbidden)

      # Time supervisor denied on admin today
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:forbidden)

      # Org admin denied on supervisor namespace
      get "/api/v1/supervisor/today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:forbidden)

      # Cross-company supervisor request denied
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor, target: other_company)
      expect(response).to have_http_status(:forbidden)

      # Unauthenticated requests still return 401 even when ViewAsGrant::HEADER is present
      get "/api/v1/admin/timekeeping_today", headers: { ViewAsGrant::HEADER => "not-a-real-grant" }
      expect(response).to have_http_status(:unauthorized)

      # View As / impersonation refused on supervisor AND admin endpoints (including standalone Clerk `act`)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin, act: { "sub" => grantor.clerk_id })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(org_admin, act: { "sub" => grantor.clerk_id })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin).merge(ViewAsGrant::HEADER => "not-a-real-grant")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(org_admin).merge(ViewAsGrant::HEADER => "not-a-real-grant")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")

      get "/api/v1/supervisor/today", headers: staff_headers(supervisor, act: { "sub" => org_admin.clerk_id })
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor).merge(ViewAsGrant::HEADER => "not-a-real-grant")
      expect(response).not_to have_http_status(:ok)
    end

    it "excludes a reviewer's own overdue open shift from open_clocks attention while keeping it visible on Who's Working" do
      # Sam Supervisor clocks in 13 hours before now_guam (overdue >= 12h auto-close threshold).
      travel_to(now_guam - 13.hours)
      post "/api/v1/employee/clock/in",
        params: { action_key: "sam-self-overdue-open", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(supervisor, link_sam)
      expect(response).to have_http_status(:created), response.body

      travel_to(now_guam)

      # With ONLY Sam's own overdue shift open, open_clocks is NOT actionable for Sam,
      # while Sam still sees the read-only shift on the Who's Working board.
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["attention_items"].map { |row| row["category"] }).not_to include("open_clocks")
      open_cat = body["categories"].find { |row| row["category"] == "open_clocks" }
      expect(open_cat).to include("count" => 0, "severity" => "info")
      expect(open_cat["details"]).to include("open_count" => 0, "stale_count" => 0, "overdue_count" => 0)
      expect(body["whos_working"]["working"].map { |row| row["full_name"] }).to eq([ sam_emp.full_name ])
      # Nobody clocks themselves out here, so their own row says whose it is.
      expect(body["whos_working"]["working"].sole).to include("own_record" => true, "stale_reason" => "overdue_auto_close")

      # When another worker (Ana) in Sam's review group ALSO has an overdue open shift,
      # open_clocks counts ONLY Ana (1) and links to stuck review, while Who's Working shows both.
      travel_to(now_guam - 13.hours)
      post "/api/v1/employee/clock/in",
        params: { action_key: "ana-other-overdue-open", site_id: @site, work_category_id: @category }.to_json,
        headers: phone_headers_for(worker_ana, link_ana)
      expect(response).to have_http_status(:created), response.body

      travel_to(now_guam)
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      open_item = body["attention_items"].find { |row| row["category"] == "open_clocks" }
      expect(open_item).to include(
        "count" => 1,
        "severity" => "critical",
        "review_path" => "/supervisor?flag=stuck",
        "review_label" => "Review stuck clocks"
      )
      expect(open_item["details"]).to include("open_count" => 1, "stale_count" => 1, "overdue_count" => 1)
      expect(body["whos_working"]["working"].map { |row| row["full_name"] }).to contain_exactly(sam_emp.full_name, ana.full_name)
      expect(body["whos_working"]["working"].find { |row| row["full_name"] == ana.full_name }).not_to have_key("own_record")
    end

    it "stays dark (404 module_switched_off) for real companies with phone clock switched off" do
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin, target: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(org_admin, target: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end

    it "enforces Phase 3 RealCompanyRollout gating: demo allowed, real phone-clock-only dark, real with cutoff_controls allowed, practice copy dark" do
      claims = { "sub" => org_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }

      real_sup = create(:user, role: :time_supervisor, organization: organization, company: real_company,
        name: "Ria Supervisor", email: "ria.today@demo-clock.example", clerk_id: "user_today_real_sup")

      TenantScope.with_company(real_company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(
          company: real_company,
          actor: org_admin,
          note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(real_company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION
        )
        CompanyWorkweek.create!(
          company: real_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
        )
        ModuleSwitch.turn_on!(real_company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
          checks: readiness, session_claims: claims)
        CompanyAssignment.create!(user: real_sup, company: real_company, granted_by: org_admin)
      end

      # 1. Demo company is allowed and advertises today_available: true in supervisor context.
      expect(Timekeeping::TodayAttention.available?(company)).to be(true)
      get "/api/v1/supervisor/context", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => company.id, "today_available" => true))

      # 2. A real company with the phone clock ONLY opens Today and the live board for staff and
      #    supervisors, while the Phase 3 features stay off: no cutoff, leave or pay stub rows.
      expect(Timekeeping::RealCompanyRollout.opted_in?(real_company)).to be(false)
      expect(Timekeeping::TodayAttention.available?(real_company)).to be(true)
      {
        "/api/v1/admin/timekeeping_today" => org_admin,
        "/api/v1/supervisor/today" => real_sup
      }.each do |path, viewer|
        get path, headers: staff_headers(viewer, target: real_company)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["company_id"]).to eq(real_company.id)
        expect(response.parsed_body["whos_working"]).to include("working", "scheduled_not_clocked_in", "summary")
        expect(response.parsed_body["categories"].pluck("category") & %w[cutoff_problems leave statement_requests]).to be_empty
      end
      {
        "/api/v1/admin/timekeeping_today/whos_working" => org_admin,
        "/api/v1/supervisor/whos_working" => real_sup
      }.each do |path, viewer|
        get path, headers: staff_headers(viewer, target: real_company)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["company_id"]).to eq(real_company.id)
      end
      expect(Timekeeping::Cutoff.enabled?(real_company)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(real_company)).to be(false)
      get "/api/v1/supervisor/timekeeping_leave_requests", headers: staff_headers(real_sup, target: real_company)
      expect(response).to have_http_status(:not_found)

      # With the phone clock off the board stays closed, and another company's supervisor is refused.
      clock_off = create(:company, organization: organization, name: "Clock Off Co", subdomain_slug: "clock-off-today-co")
      expect(Timekeeping::TodayAttention.available?(clock_off)).to be(false)
      get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(org_admin, target: clock_off)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      get "/api/v1/supervisor/whos_working", headers: staff_headers(supervisor, target: real_company)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/supervisor/context", headers: staff_headers(real_sup, target: real_company)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => real_company.id, "today_available" => true, "leave_requests_available" => false))
      # Pay stub links are off here too: the context says so, so the shell never makes the refused
      # (404) /supervisor/statements call that opening Review shifts used to log.
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => real_company.id, "statements_available" => false))
      get "/api/v1/supervisor/statements", headers: staff_headers(real_sup, target: real_company)
      expect(response).to have_http_status(:not_found)

      # Wherever the context offers pay stub links, the statements call answers.
      get "/api/v1/supervisor/context", headers: staff_headers(supervisor)
      demo_row = response.parsed_body["companies"].find { |row| row["id"] == company.id }
      expect(demo_row["statements_available"]).to eq(WorkerStatements.available?(company))
      get "/api/v1/supervisor/statements", headers: staff_headers(supervisor)
      expect(response).to have_http_status(demo_row["statements_available"] ? :ok : :not_found), response.body

      # 3. Opting into cutoff_controls (Phase 3 rollout) keeps Today open on both endpoints and adds its rows.
      TenantScope.with_company(real_company.id) do
        ModuleSwitch.turn_on!(real_company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil)
      end
      expect(Timekeeping::TodayAttention.available?(real_company)).to be(true)

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin, target: real_company)
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/supervisor/today", headers: staff_headers(real_sup, target: real_company)
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/supervisor/context", headers: staff_headers(real_sup, target: real_company)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => real_company.id, "today_available" => true))

      # 4. Practice copy stays dark even if phone_clock were present.
      practice_copy = create(:company,
        organization: organization,
        name: "Practice Copy Co",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_rehearsal_status: "ready",
        migration_source_company: real_company)
      expect(practice_copy.practice_copy?).to be(true)
      expect(Timekeeping::TodayAttention.available?(practice_copy)).to be(false)

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin, target: practice_copy)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end

  describe "projected overtime hours in Today attention (AP-4)" do
    it "computes group-scoped projected_overtime_hours, excludes self-review and out-of-group shifts, and never leaks pay rates" do
      travel_to(now_guam)
      TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 8.0)

        # North Kitchen (authorized for both org_admin and supervisor):
        # Ana works 10.5h on Dec 14 -> 2.5h pending OT.
        @ana_ot = create_completed_shift(
          employee: ana,
          clocked_in_at: guam.local(2026, 12, 14, 7, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 17, 30, 0)
        )
        # Sam (supervisor's own linked employee in North) works 10h on Dec 14 -> 2.0h OT,
        # visible to org_admin but EXCLUDED for supervisor by self-review policy!
        @sam_ot = create_completed_shift(
          employee: sam_emp,
          clocked_in_at: guam.local(2026, 12, 14, 7, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 17, 0, 0)
        )
        # South Kitchen (authorized ONLY for org_admin, NOT supervisor):
        # Ben works 12h on Dec 14 -> 4.0h pending OT.
        @ben_ot = create_completed_shift(
          employee: ben,
          clocked_in_at: guam.local(2026, 12, 14, 7, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 19, 0, 0)
        )
      end

      # Org admin sees both North and South (Ana 2.5h + Sam 2.0h + Ben 4.0h = 8.5h)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      admin_ot = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(admin_ot["details"]["overtime_pending_count"]).to eq(3)
      expect(admin_ot["details"]["projected_overtime_hours"]).to eq(8.5)
      expect(admin_ot["summary"]).to include("8.5h projected")
      expect(response.body).not_to include("24.50", "31.75", "29.00")

      # Supervisor (North only, self-review excluded) sees ONLY Ana's 2.5h — ZERO of Ben's 4.0h or Sam's 2.0h!
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      sup_ot = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(sup_ot["details"]["overtime_pending_count"]).to eq(1)
      expect(sup_ot["details"]["projected_overtime_hours"]).to eq(2.5)
      expect(sup_ot["summary"]).to include("2.5h projected")
      expect(response.body).not_to include("24.50", "31.75", "29.00", ben.full_name)

      # Approving Ana's shift while leaving OT authorization pending still projects Ana's 2.5h.
      decide_shift!(@ana_ot, actor: supervisor, review_status: "approved", overtime_authorization_status: "pending")
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      sup_ot_after = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(sup_ot_after["details"]["overtime_pending_count"]).to eq(1)
      expect(sup_ot_after["details"]["projected_overtime_hours"]).to eq(2.5)
    end

    it "never leaks out-of-group hours when the same worker has shifts across authorized and unauthorized review groups" do
      travel_to(now_guam)
      TenantScope.with_company(company.id) do
        # Standard 40h weekly OT threshold only (no daily threshold).
        CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: nil)

        # Ana works 36h in South Kitchen (unauthorized for supervisor) Mon-Thu (4 x 9h),
        # then transfers to North Kitchen (authorized for supervisor) and works 10h on Fri (Dec 11).
        # Full workweek = 46h (6.0h OT), but North-visible hours = 10h (0.0h visible OT).
        auth = ->(_locked) { org_admin }
        assignments = Timekeeping::Assignments.new
        travel_to(guam.local(2026, 12, 6, 8, 0, 0)) do
          assignments.assign_worker!(
            company: company, employee_id: ana.id,
            params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @south },
            authorize: auth
          )
        end
        [ 7, 8, 9, 10 ].each do |day|
          create_completed_shift(
            employee: ana,
            clocked_in_at: guam.local(2026, 12, day, 8, 0, 0),
            clocked_out_at: guam.local(2026, 12, day, 17, 0, 0)
          )
        end
        travel_to(guam.local(2026, 12, 11, 7, 0, 0)) do
          assignments.assign_worker!(
            company: company, employee_id: ana.id,
            params: { site_ids: [ @site ], work_category_ids: [ @category ], review_group_id: @north },
            authorize: auth
          )
        end
        create_completed_shift(
          employee: ana,
          clocked_in_at: guam.local(2026, 12, 11, 8, 0, 0),
          clocked_out_at: guam.local(2026, 12, 11, 18, 0, 0)
        )
      end

      # Org admin sees both groups -> 6.0h projected OT across the week (never double-counted across shifts!).
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      admin_ot = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(admin_ot["details"]["projected_overtime_hours"]).to eq(6.0)

      # Supervisor (North only) NEVER sees South's 36h or the 6.0h derived from South!
      get "/api/v1/supervisor/today", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      sup_ot = response.parsed_body["attention_items"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(sup_ot["details"]["overtime_pending_count"]).to eq(1)
      expect(sup_ot["details"]["projected_overtime_hours"]).to eq(0.0)
      expect(sup_ot["summary"]).not_to include("6h")
    end

    it "returns nil projected_overtime_hours when a pending shift falls in a midweek workweek-rule change (without stubs), and also on scan truncation" do
      travel_to(now_guam)
      TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id).update_all(
          daily_overtime_threshold_hours: 8.0,
          ends_on: Date.new(2026, 12, 15)
        )
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 12, 16), daily_overtime_threshold_hours: 10.0,
          source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Midweek threshold change"
        )
        # Pending shift on Dec 14 (Sun..Sat week Dec 13..19 has a midweek threshold change on Dec 16).
        # ShiftReview suppresses overtime_flagged on midweek-changed weeks, so overtime_pending_count == 0,
        # yet Today must still report projected_overtime_hours as nil (incomplete), NOT 0.0.
        create_completed_shift(
          employee: ana,
          clocked_in_at: guam.local(2026, 12, 14, 7, 0, 0),
          clocked_out_at: guam.local(2026, 12, 14, 17, 0, 0)
        )
      end

      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      admin_ot = response.parsed_body["categories"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(admin_ot["details"]["pending_approval_count"]).to eq(1)
      expect(admin_ot["details"]["overtime_pending_count"]).to eq(0)
      expect(admin_ot["details"]["projected_overtime_hours"]).to be_nil

      # Even when a clean earlier week (Dec 6..12) also has a pending OT shift, the midweek-changed
      # pending week prevents returning a partial projected_overtime_hours total.
      TenantScope.with_company(company.id) do
        create_completed_shift(
          employee: ben,
          clocked_in_at: guam.local(2026, 12, 10, 7, 0, 0),
          clocked_out_at: guam.local(2026, 12, 10, 17, 0, 0)
        )
      end
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      admin_ot_mixed = response.parsed_body["categories"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(admin_ot_mixed["details"]["overtime_pending_count"]).to eq(1)
      expect(admin_ot_mixed["details"]["projected_overtime_hours"]).to be_nil

      # Scan truncation also returns nil even when all workweeks are clean.
      TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id, effective_on: Date.new(2026, 12, 16)).delete_all
        CompanyWorkweek.where(company_id: company.id).update_all(ends_on: nil)
      end
      stub_const("Timekeeping::TodayAttention::SHIFT_SCAN_LIMIT", 1)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      admin_ot_trunc = response.parsed_body["categories"].find { |row| row["category"] == "pending_time_and_overtime" }
      expect(admin_ot_trunc["details"]["projected_overtime_hours"]).to be_nil
    end
  end

  describe "waiting counts agree across Today, the cutoff and Review shifts" do
    def waiting_counts(status: nil)
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      today = response.parsed_body["categories"].find { |row| row["category"] == "pending_time_and_overtime" }["count"]
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      cutoff = response.parsed_body.dig("cutoff", "pending_approval_count")
      get "/api/v1/admin/timekeeping_reviews", params: { status: status }.compact, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      @review_summary = response.parsed_body["summary"]
      { today: today, cutoff: cutoff, review: @review_summary["pending_count"] }
    end

    before do
      travel_to(now_guam)
      TenantScope.with_company(company.id) do
        @shifts = [ ana, ben ].map do |employee|
          create_completed_shift(employee: employee, clocked_in_at: guam.local(2026, 12, 14, 8), clocked_out_at: guam.local(2026, 12, 14, 12))
        end
      end
    end

    def listed(filters, user: org_admin, prefix: "admin")
      get "/api/v1/#{prefix}/timekeeping_reviews", params: filters, headers: staff_headers(user)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["shifts"].map { |row| row["id"].to_i }
    end

    it "keeps an approved shift to do, here, on Today and in the cutoff, until its overtime is answered" do
      long_day = TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 8.0)
        # The week before the other two: overtime marks every shift of its week.
        create_completed_shift(employee: ana, clocked_in_at: guam.local(2026, 12, 12, 8), clocked_out_at: guam.local(2026, 12, 12, 18), with_category: false)
      end
      items = (@shifts + [ long_day ]).map do |shift|
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(org_admin)
        revision = response.parsed_body.dig("shift", "source_revision")
        { shift_id: shift.id, expected_correction_revision: revision["correction_revision"],
          expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] }
      end
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "overtime-bulk", review_status: "approved", reason: "Checked", items: items }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:success), response.body

      expect(waiting_counts).to eq(today: 1, cutoff: 1, review: 0)
      expect(@review_summary).to include("overtime_waiting_count" => 1, "approved_count" => 3)
      expect(listed({ status: "needs_review" })).to eq([ long_day.id ])
      expect(listed({ status: "needs_review" }, user: supervisor, prefix: "supervisor")).to eq([ long_day.id ])
      # Waiting still means nobody has decided, and Approved still lists every approved shift.
      expect(listed({ status: "pending" })).to eq([])
      expect(listed({ status: "approved" })).to match_array([ *@shifts.map(&:id), long_day.id ])

      # Every link Today gives lists exactly what it counted.
      get "/api/v1/admin/timekeeping_today", headers: staff_headers(org_admin)
      items = response.parsed_body["attention_items"].index_by { |row| row["category"] }
      %w[pending_time_and_overtime missing_work_categories cutoff_problems].each do |category|
        item = items.fetch(category)
        query = Rack::Utils.parse_query(URI.parse(item["review_path"]).query)
        expect(listed(query)).to eq([ long_day.id ]), "#{category}: #{item['review_path']}"
      end

      decide_shift!(long_day, actor: org_admin, review_status: "approved", overtime_authorization_status: "approved", reason: nil)
      expect(waiting_counts).to eq(today: 0, cutoff: 0, review: 0)
      expect(@review_summary["overtime_waiting_count"]).to eq(0)
      expect(listed({ status: "needs_review" })).to eq([])
    end

    it "leaves a denied shift out of all three, whatever its overtime says" do
      TenantScope.with_company(company.id) { CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 3.0) }
      decide_shift!(@shifts.first, actor: org_admin, review_status: "denied", overtime_authorization_status: "pending", reason: "Not worked")
      decide_shift!(@shifts.last, actor: org_admin, review_status: "approved", overtime_authorization_status: "denied_unauthorized", reason: "Not asked for")
      expect(waiting_counts).to eq(today: 0, cutoff: 0, review: 0)
      expect(listed({ status: "needs_review" })).to eq([])
    end

    it "counts shifts again after Undo batch returns them to pending" do
      expect(waiting_counts).to eq(today: 2, cutoff: 2, review: 2)

      items = @shifts.map do |shift|
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(org_admin)
        revision = response.parsed_body.dig("shift", "source_revision")
        { shift_id: shift.id, expected_correction_revision: revision["correction_revision"],
          expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] }
      end
      post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
        params: { action_key: "counts-bulk", review_status: "approved", reason: "Checked", items: items }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:success), response.body
      batch_id = response.parsed_body.dig("batch", "id")
      expect(waiting_counts).to eq(today: 0, cutoff: 0, review: 0)

      travel 1.minute
      post "/api/v1/admin/timekeeping_reviews/batches/#{batch_id}/undo",
        params: { action_key: "counts-undo", reason: "Check the hours again" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("summary", "reverted")).to eq(2)
      expect(waiting_counts).to eq(today: 2, cutoff: 2, review: 2)
    end

    it "counts shifts still in progress apart from shifts waiting for review" do
      { worker_ana => link_ana, worker_ben => link_ben }.each_with_index do |(worker, link), index|
        post "/api/v1/employee/clock/in",
          params: { action_key: "counts-in-#{index}", site_id: @site, work_category_id: @category }.to_json,
          headers: phone_headers_for(worker, link)
        expect(response).to have_http_status(:created), response.body
      end
      travel 1.minute
      post "/api/v1/employee/clock/breaks/start", params: { action_key: "counts-break", break_type: "paid_rest" }.to_json,
        headers: phone_headers_for(worker_ben, link_ben)
      expect(response).to have_http_status(:created), response.body

      expect(waiting_counts).to eq(today: 2, cutoff: 2, review: 2)
      expect(@review_summary).to include("total_shifts" => 4, "open_count" => 2)
      expect(waiting_counts(status: "pending")).to eq(today: 2, cutoff: 2, review: 2)
    end
  end
end
