# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin timekeeping native hours preview policy outcomes (p1.07 / #828)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:home_company) { create(:company, organization: organization, name: "Live Client Co", payroll_environment: "live") }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Pacific Outcomes Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "pacific-outcomes-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pacific-outcomes-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Elena Admin", clerk_id: "user_p107_org_admin")
  end
  let(:manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Diego Manager", clerk_id: "user_p107_mgr")
  end

  let(:hourly_worker) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly", pay_rate: 20.00)
  end
  let(:mixed_covered_worker) do
    create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes", employment_type: "hourly", pay_rate: 20.00)
  end
  let(:mixed_wage_transition_worker) do
    emp = create(:employee, company: company, department: nil, first_name: "Tia", last_name: "Meno", employment_type: "hourly", pay_rate: 18.00)
    EmployeeWageRate.create!(employee: emp, label: "Front Desk", rate: 18.00, is_primary: true, active: true)
    emp
  end
  let(:mixed_unsupported_worker) do
    emp = create(:employee, company: company, department: nil, first_name: "Mina", last_name: "Santos", employment_type: "hourly", pay_rate: 18.00)
    EmployeeWageRate.create!(employee: emp, label: "Barista", rate: 18.00, is_primary: true, active: true)
    EmployeeWageRate.create!(employee: emp, label: "Shift Lead", rate: 24.00, is_primary: false, active: true)
    emp
  end
  let(:salary_exempt_worker) do
    create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Salas", employment_type: "salary", pay_rate: 65_000.00)
  end

  let!(:pay_period) do
    TenantScope.with_company(company.id) do
      create(:pay_period,
        company: company,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        status: "draft")
    end
  end

  let(:guam_zone) { Time.find_zone!("Pacific/Guam") }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 19, 18, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)

    TenantScope.with_company(company.id) do
      @activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      @workweek = CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        weekly_overtime_threshold_hours: 40.0,
        daily_overtime_threshold_hours: nil,
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek"
      )

      [ hourly_worker, mixed_covered_worker, mixed_wage_transition_worker, mixed_unsupported_worker ].each do |emp|
        EmployeeWorkProfile.create!(
          company: company,
          employee: emp,
          effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly",
          overtime_status: "nonexempt",
          timekeeping_mode: "manual",
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: org_admin,
          confirmed_at: Time.current
        )
      end

      EmployeeWorkProfile.create!(
        company: company,
        employee: salary_exempt_worker,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "salary",
        overtime_status: "exempt",
        exemption_reason: "Confirmed executive exemption on file",
        standard_weekly_hours: 40,
        timekeeping_mode: "manual",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current
      )

      @review_group = TimekeepingReviewGroup.create!(company: company, name: "Main Review", code: "MAIN", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: @review_group, user: manager, assigned_by_user: org_admin, assigned_at: Time.current, status: "active")

      @subjects = {}
      [ hourly_worker, mixed_covered_worker, mixed_wage_transition_worker, mixed_unsupported_worker, salary_exempt_worker ].each do |emp|
        subject = TimekeepingClockSubject.create!(company: company, employee: emp)
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: emp,
          review_group: @review_group, version: 1, assigned_at: guam_zone.local(2026, 12, 1, 0, 0),
          assigned_by_user: org_admin, status: "active"
        )
        @subjects[emp.id] = subject
      end
    end
  end

  def staff_headers(user, target_company: company)
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id))
  end

  def guam_ts(date_str, time_str)
    Time.find_zone!("Pacific/Guam").parse("#{date_str} #{time_str}").utc
  end

  def create_completed_shift!(employee:, in_at:, out_at:, breaks: [], exceptions: [])
    subject = @subjects.fetch(employee.id)
    TenantScope.with_company(company.id) do
      in_date = PayrollBusinessClock.date_for(in_at)
      out_date = PayrollBusinessClock.date_for(out_at)
      ww_start = in_date - ((in_date.wday - 0) % 7).days

      paid_break_sec = 0
      unpaid_break_sec = 0
      breaks.each do |b|
        dur = (b[:ended_at].to_r - b[:started_at].to_r).floor
        if b[:paid]
          paid_break_sec += dur
        else
          unpaid_break_sec += dur
        end
      end
      worked_sec = [ (out_at.to_r - in_at.to_r).round - unpaid_break_sec, 0 ].max

      shift = TimekeepingShift.create!(
        company: company,
        clock_subject: subject,
        module_switch: @activation,
        status: "completed",
        entry_source: "phone",
        timezone: "Pacific/Guam",
        clocked_in_at: in_at,
        clocked_out_at: out_at,
        clock_in_work_date: in_date,
        clock_out_work_date: out_date,
        workweek_started_on: ww_start,
        paid_break_seconds: paid_break_sec,
        unpaid_break_seconds: unpaid_break_sec,
        worked_seconds: worked_sec
      )

      breaks.each_with_index do |b, idx|
        dur = (b[:ended_at].to_r - b[:started_at].to_r).floor
        b_start_date = PayrollBusinessClock.date_for(b[:started_at])
        b_end_date = PayrollBusinessClock.date_for(b[:ended_at])
        b_ww_start = b_start_date - ((b_start_date.wday - 0) % 7).days
        TimekeepingBreak.create!(
          company: company,
          clock_subject: subject,
          employee_id: employee.id,
          shift: shift,
          module_switch: @activation,
          actor_user: manager,
          capture_channel: "manual_recovery",
          break_type: b[:break_type],
          status: "completed",
          paid: b[:paid],
          qualifying_unpaid_meal: b.fetch(:qualifying_unpaid_meal, false),
          fully_relieved: b[:fully_relieved],
          started_at: b[:started_at],
          ended_at: b[:ended_at],
          start_work_date: b_start_date,
          end_work_date: b_end_date,
          workweek_started_on: b_ww_start,
          timezone: "Pacific/Guam",
          start_action_key: "brk-start-#{shift.id}-#{idx}-#{SecureRandom.hex(4)}",
          end_action_key: "brk-end-#{shift.id}-#{idx}-#{SecureRandom.hex(4)}",
          duration_seconds: dur
        )
      end

      exceptions.each do |exc|
        exc_work_date = exc.fetch(:work_date, in_date)
        exc_ww_start = exc_work_date - ((exc_work_date.wday - 0) % 7).days
        channel = exc.fetch(:capture_channel, exc[:authority_kind] == "employer_attestation" ? "employer_review" : "manual_recovery")
        TimekeepingShiftException.create!(
          company: company,
          clock_subject: subject,
          employee_id: employee.id,
          shift: shift,
          related_shift: exc[:related_shift],
          module_switch: @activation,
          actor_user: exc.fetch(:actor_user, manager),
          exception_type: exc[:exception_type],
          authority_kind: exc[:authority_kind],
          capture_channel: channel,
          work_date: exc_work_date,
          workweek_started_on: exc_ww_start,
          timezone: "Pacific/Guam",
          worker_consented: exc.fetch(:worker_consented, false),
          employer_consented: exc.fetch(:employer_consented, false),
          extraordinary_emergency: exc.fetch(:extraordinary_emergency, false),
          reason: exc.fetch(:reason, "Fixture exception"),
          evidence_summary: exc.fetch(:evidence_summary, "Fixture evidence"),
          recorded_at: exc.fetch(:recorded_at, out_at),
          client_action_key: exc.fetch(:client_action_key, "exc-#{shift.id}-#{SecureRandom.hex(4)}"),
          metadata: exc.fetch(:metadata, {})
        )
      end

      shift
    end
  end

  def approve_shift!(shift, overtime_authorization_status: nil, action_key: nil)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok), "Failed to load shift #{shift.id}: #{response.body}"
    source_rev = response.parsed_body.dig("shift", "source_revision")

    payload = {
      review_status: "approved",
      reason: "Approved shift for p1.07 preview verification",
      expected_correction_revision: source_rev["correction_revision"],
      expected_decision_number: source_rev["decision_number"],
      expected_revision_token: source_rev["revision_token"],
      action_key: action_key || "approve-#{shift.id}-#{SecureRandom.hex(4)}"
    }
    payload[:overtime_authorization_status] = overtime_authorization_status if overtime_authorization_status.present?

    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/decisions",
      params: payload.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:created), "Failed to approve shift #{shift.id}: #{response.body}"
    response.parsed_body
  end

  describe "Paid rests, on-duty meals, eligible & ineligible meal waivers, and overnight split-shift exceptions" do
    it "verifies worked hours, pay, and surfaced differences while preserving compensable time on exceptions" do
      # Mon: 8h shift with 15m paid rest + 30m on-duty meal (both paid -> full 8.0h worked, $160.00)
      s_mon = create_completed_shift!(
        employee: hourly_worker,
        in_at: guam_ts("2026-12-07", "08:00:00"),
        out_at: guam_ts("2026-12-07", "16:00:00"),
        breaks: [
          { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-07", "10:00:00"), ended_at: guam_ts("2026-12-07", "10:15:00") },
          { break_type: "on_duty_meal", paid: true, started_at: guam_ts("2026-12-07", "12:00:00"), ended_at: guam_ts("2026-12-07", "12:30:00") }
        ]
      )

      # Tue: 5.5h shift <= 6h with documented mutual waiver -> valid waiver, 5.5h worked ($110.00)
      s_tue = create_completed_shift!(
        employee: hourly_worker,
        in_at: guam_ts("2026-12-08", "08:00:00"),
        out_at: guam_ts("2026-12-08", "13:30:00"),
        exceptions: [
          { exception_type: "meal_waiver", authority_kind: "worker_report", work_date: Date.new(2026, 12, 8), worker_consented: true },
          { exception_type: "meal_waiver", authority_kind: "employer_attestation", work_date: Date.new(2026, 12, 8), employer_consented: true }
        ]
      )

      # Wed: 7.0h shift > 6h with attempted meal waiver -> ineligible exception, STILL 7.0h worked ($140.00)
      s_wed = create_completed_shift!(
        employee: hourly_worker,
        in_at: guam_ts("2026-12-09", "08:00:00"),
        out_at: guam_ts("2026-12-09", "15:00:00"),
        exceptions: [
          { exception_type: "meal_waiver", authority_kind: "worker_report", work_date: Date.new(2026, 12, 9), worker_consented: true },
          { exception_type: "meal_waiver", authority_kind: "employer_attestation", work_date: Date.new(2026, 12, 9), employer_consented: true }
        ]
      )

      # Thu/Fri: Overnight split shift exceeding 14h span WITHOUT extraordinary emergency attestation
      # Thu 08:00-12:00 (4h) + Thu 22:00 to Fri 02:00 (2h Thu + 2h Fri) -> 18h span > 14h -> unattested exception, STILL 6h Thu + 2h Fri paid!
      s_split_1 = create_completed_shift!(
        employee: hourly_worker,
        in_at: guam_ts("2026-12-10", "08:00:00"),
        out_at: guam_ts("2026-12-10", "12:00:00")
      )
      s_split_2 = create_completed_shift!(
        employee: hourly_worker,
        in_at: guam_ts("2026-12-10", "22:00:00"),
        out_at: guam_ts("2026-12-11", "02:00:00")
      )

      [ s_mon, s_tue, s_wed, s_split_1, s_split_2 ].each { |s| approve_shift!(s) }

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("preview_only" => true, "payable" => false)
      expect(PayrollTimeAllocation.count).to eq(0)

      ana = body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }
      # Total: 8.0 + 5.5 + 7.0 + 6.0 + 2.0 = 28.5h regular, 0h OT -> $570.00
      expect(ana.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 28.5,
        "overtime_hours" => 0.0,
        "total_hours" => 28.5
      )
      expect(ana.fetch("pay_preview")).to include(
        "supported" => true,
        "rate_profile_status" => "verified_single_rate",
        "estimated_regular_pay" => 570.0,
        "estimated_overtime_pay" => 0.0,
        "estimated_gross_pay" => 570.0
      )

      diffs = ana.fetch("differences")
      diff_codes = diffs.map { |d| d["code"] }
      expect(diff_codes).to include(
        "paid_rest_included_as_work",
        "on_duty_meal_included_as_work",
        "meal_waiver_eligible_effective",
        "meal_waiver_ineligible_over_6h",
        "overnight_split_shift_over_14h_unattested"
      )

      ineligible_diff = diffs.find { |d| d["code"] == "meal_waiver_ineligible_over_6h" }
      expect(ineligible_diff).to include(
        "severity" => "exception",
        "work_date" => "2026-12-09",
        "compensable_preserved" => true
      )

      split_diff = diffs.find { |d| d["code"] == "overnight_split_shift_over_14h_unattested" && d["work_date"] == "2026-12-10" }
      expect(split_diff).to include(
        "severity" => "exception",
        "compensable_preserved" => true
      )
      expect(split_diff.dig("details", "span_hours")).to eq(18.0)
      expect(split_diff.dig("details", "emergency_approved")).to eq(false)
    end
  end

  describe "Overtime crossing a pay-period cutoff while review is pending or denied_unauthorized" do
    let!(:period_1) do
      TenantScope.with_company(company.id) do
        create(:pay_period,
          company: company,
          start_date: Date.new(2026, 12, 1),
          end_date: Date.new(2026, 12, 9),
          pay_date: Date.new(2026, 12, 15),
          status: "draft")
      end
    end
    let!(:period_2) do
      TenantScope.with_company(company.id) do
        create(:pay_period,
          company: company,
          start_date: Date.new(2026, 12, 10),
          end_date: Date.new(2026, 12, 23),
          pay_date: Date.new(2026, 12, 29),
          status: "draft")
      end
    end

    it "counts and pays known worked OT across a period cutoff when OT authorization is pending AND when denied_unauthorized" do
      # Workweek Sun 2026-12-06..Sat 2026-12-12 crosses the cutoff between period_1 (ends Dec 9) and period_2 (starts Dec 10).
      # Period 1 days: Mon 10h, Tue 10h, Wed 10h = 30h regular.
      # Period 2 days: Thu 10h (reaches 40h regular), Fri 6h (6h weekly OT!).
      s_mon = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00"))
      s_tue = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "18:00:00"))
      s_wed = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "18:00:00"))
      s_thu = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00"))
      s_fri = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "14:00:00"))

      # Approve Mon-Thu as approved OT/regular, leave Fri OT authorization PENDING
      [ s_mon, s_tue, s_wed, s_thu ].each { |s| approve_shift!(s, overtime_authorization_status: "approved") }
      approve_shift!(s_fri) # defaults to "pending" because weekly OT is flagged!

      post "/api/v1/admin/pay_periods/#{period_2.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      pending_body = response.parsed_body
      pending_digest = pending_body.dig("manifest", "manifest_digest")
      ana_pending = pending_body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }

      expect(ana_pending.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 10.0,
        "overtime_hours" => 6.0,
        "total_hours" => 16.0
      )
      # 10h * $20 + 6h * $30 = $200 + $180 = $380.00
      expect(ana_pending.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_regular_pay" => 200.0,
        "estimated_overtime_pay" => 180.0,
        "estimated_gross_pay" => 380.0
      )
      expect(ana_pending.fetch("review_disposition")).to include(
        "has_pending_overtime_authorization" => true,
        "has_denied_overtime_authorization" => false
      )
      pending_diff = ana_pending.fetch("differences").find { |d| d["code"] == "overtime_authorization_pending_preserved" }
      expect(pending_diff).to include(
        "work_date" => "2026-12-11",
        "compensable_preserved" => true
      )
      expect(pending_diff.dig("details", "crosses_period_boundary")).to eq(true)
      expect(pending_diff.dig("details", "overtime_hours")).to eq(6.0)

      # Now reviewer DENIES overtime authorization on Fri as unauthorized -> STILL compensable & paid!
      approve_shift!(s_fri, overtime_authorization_status: "denied_unauthorized", action_key: "deny-fri-ot")

      post "/api/v1/admin/pay_periods/#{period_2.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      denied_body = response.parsed_body
      expect(denied_body.dig("manifest", "manifest_digest")).not_to eq(pending_digest)
      ana_denied = denied_body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }

      expect(ana_denied.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 10.0,
        "overtime_hours" => 6.0,
        "total_hours" => 16.0
      )
      expect(ana_denied.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_regular_pay" => 200.0,
        "estimated_overtime_pay" => 180.0,
        "estimated_gross_pay" => 380.0
      )
      expect(ana_denied.fetch("review_disposition")).to include(
        "has_pending_overtime_authorization" => false,
        "has_denied_overtime_authorization" => true
      )
      denied_diff = ana_denied.fetch("differences").find { |d| d["code"] == "overtime_authorization_denied_preserved" }
      expect(denied_diff).to include(
        "severity" => "exception",
        "work_date" => "2026-12-11",
        "compensable_preserved" => true
      )
      expect(denied_diff.dig("details", "crosses_period_boundary")).to eq(true)
      expect(denied_diff.dig("details", "overtime_hours")).to eq(6.0)
    end
  end

  describe "Configured daily and weekly overtime thresholds (no pyramiding / OT counted once)" do
    before do
      TenantScope.with_company(company.id) do
        @workweek.update!(daily_overtime_threshold_hours: 8.0, weekly_overtime_threshold_hours: 40.0)
      end
    end

    it "pays daily overtime for a day over its daily threshold in a workweek still under its weekly threshold" do
      # Mon 10h (8h reg + 2h daily OT), Tue-Thu 8h each (24h reg) -> 34h total (< 40h weekly!)
      s_mon = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00"))
      s_tue = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00"))
      s_wed = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "16:00:00"))
      s_thu = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00"))

      # ShiftReview should also flag daily OT on Monday even though total week is 34h < 40h
      get "/api/v1/admin/timekeeping_reviews/shifts/#{s_mon.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "compensable_time", "overtime_flagged")).to eq(true)

      [ s_mon, s_tue, s_wed, s_thu ].each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }

      expect(ana.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 32.0,
        "overtime_hours" => 2.0,
        "daily_overtime_hours" => 2.0,
        "weekly_overtime_hours" => 0.0,
        "total_hours" => 34.0
      )
      # 32 * $20 + 2 * $30 = $640 + $60 = $700.00
      expect(ana.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_regular_pay" => 640.0,
        "estimated_overtime_pay" => 60.0,
        "estimated_gross_pay" => 700.0
      )

      ww = ana.fetch("workweeks").sole
      expect(ww).to include(
        "daily_overtime_threshold_hours" => 8.0,
        "weekly_overtime_threshold_hours" => 40.0,
        "daily_overtime_hours" => 2.0,
        "weekly_overtime_hours" => 0.0,
        "overtime_hours" => 2.0,
        "overtime_counted_once" => true
      )

      ot_diff = ana.fetch("differences").find { |d| d["code"] == "daily_overtime_applied" }
      expect(ot_diff).to be_present
      expect(ot_diff.fetch("details")).to include(
        "daily_overtime_hours" => 2.0,
        "weekly_overtime_hours" => 0.0,
        "total_overtime_hours" => 2.0,
        "overtime_counted_once" => true
      )
    end

    it "counts earned overtime ONCE (no pyramiding) when BOTH daily and weekly thresholds are exceeded" do
      # Mon 10h (8h reg + 2h daily OT), Tue-Fri 8h each (32h reg -> 40h regular total), Sat 4h (4h weekly OT)
      # Total = 46h -> 40h regular + 6h OT (2h daily + 4h weekly), NEVER 8h OT!
      shifts = [
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-12", "08:00:00"), out_at: guam_ts("2026-12-12", "12:00:00"))
      ]
      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      first_digest = response.parsed_body.dig("manifest", "manifest_digest")
      ana = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }

      expect(ana.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 40.0,
        "overtime_hours" => 6.0,
        "daily_overtime_hours" => 2.0,
        "weekly_overtime_hours" => 4.0,
        "total_hours" => 46.0
      )
      # 40 * $20 + 6 * $30 = $800 + $180 = $980.00
      expect(ana.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_regular_pay" => 800.0,
        "estimated_overtime_pay" => 180.0,
        "estimated_gross_pay" => 980.0
      )

      days_by_date = ana.fetch("days").index_by { |d| d["work_date"] }
      expect(days_by_date.fetch("2026-12-07")).to include(
        "regular_hours" => 8.0,
        "overtime_hours" => 2.0,
        "daily_overtime_hours" => 2.0,
        "weekly_overtime_hours" => 0.0
      )
      expect(days_by_date.fetch("2026-12-12")).to include(
        "regular_hours" => 0.0,
        "overtime_hours" => 4.0,
        "daily_overtime_hours" => 0.0,
        "weekly_overtime_hours" => 4.0
      )

      # Replay produces the exact same manifest_digest with zero extra revisions
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(first_digest)
    end
  end

  describe "Covered 29 CFR 778.115 weighted average mixed-rate calculation vs unsupported profiles" do
    it "computes exact 29 CFR 778.115 weighted average regular rate for covered mid-week rate changes and preserves exact conservation across period boundaries" do
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          pay_rate: 25.00,
          reason: "Mid-week promotion to $25/hr"
        ).call!
      end

      # Mon-Wed: 24h @ $20/hr ($480.00); Thu-Fri: 20h @ $25/hr ($500.00) -> 44h total (40h reg + 4h OT)
      # Workweek straight-time = $980.00; weighted average regular rate = $980 / 44 = $22.272727...
      # Half-time OT premium = 0.5 * ($980 / 44) * 4 = $490 / 11 = $44.545454... -> $44.55
      # Total gross = $980.00 + $44.55 = $1,024.55
      shifts = [
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "18:00:00"))
      ]
      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      # 1. Full workweek inside one pay period
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      luis = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == mixed_covered_worker.id }

      expect(luis.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 40.0,
        "overtime_hours" => 4.0,
        "total_hours" => 44.0
      )
      expect(luis.fetch("pay_preview")).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "calculation_method" => "weighted_average_29_cfr_778_115",
        "pay_rate" => nil,
        "effective_regular_rate" => 22.2727,
        "estimated_straight_time_pay" => 980.0,
        "estimated_overtime_premium_pay" => 44.55,
        "estimated_gross_pay" => 1024.55
      )
      expect(luis.dig("pay_preview", "rate_segments")).to match([
        a_hash_including("rate" => 20.0, "workweek_worked_hours" => 24.0, "workweek_straight_time_pay" => 480.0),
        a_hash_including("rate" => 25.0, "workweek_worked_hours" => 20.0, "workweek_straight_time_pay" => 500.0)
      ])
      expect(luis.fetch("differences").map { |d| d["code"] }).to include("mixed_rate_weighted_average_applied")

      # 2. Same workweek split across two pay periods (cutoff between Dec 9 and Dec 10) -> exact cent conservation!
      p1, p2 = TenantScope.with_company(company.id) do
        [
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft"),
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29), status: "draft")
        ]
      end

      get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p1_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(p1_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => 22.2727,
        "estimated_straight_time_pay" => 480.0,
        "estimated_overtime_premium_pay" => 0.0,
        "estimated_gross_pay" => 480.0
      )

      get "/api/v1/admin/pay_periods/#{p2.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p2_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(p2_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => 22.2727,
        "estimated_straight_time_pay" => 500.0,
        "estimated_overtime_premium_pay" => 44.55,
        "estimated_gross_pay" => 544.55
      )
      expect((p1_pay["estimated_gross_pay"] + p2_pay["estimated_gross_pay"]).round(2)).to eq(1024.55)
    end

    it "supports mid-week effective-dated single-active EmployeeWageRate version transitions" do
      front_desk = mixed_wage_transition_worker.employee_wage_rates.sole
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: mixed_wage_transition_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          wage_rate_edits: [ { id: front_desk.id, rate: 22.00 } ],
          reason: "Mid-week wage rate step increase"
        ).call!
      end

      # Mon-Wed: 24h @ $18 ($432); Thu-Fri: 20h @ $22 ($440) -> 44h total (40h reg + 4h OT)
      # Weighted regular rate = $872 / 44 = $19.818181... -> 19.8182
      # OT half-time premium = 0.5 * ($872 / 44) * 4 = $436 / 11 = $39.6363... -> $39.64
      # Gross = $872.00 + $39.64 = $911.64
      shifts = [
        create_completed_shift!(employee: mixed_wage_transition_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00")),
        create_completed_shift!(employee: mixed_wage_transition_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00")),
        create_completed_shift!(employee: mixed_wage_transition_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "16:00:00")),
        create_completed_shift!(employee: mixed_wage_transition_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00")),
        create_completed_shift!(employee: mixed_wage_transition_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "18:00:00"))
      ]
      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{mixed_wage_transition_worker.id}",
        headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      tia = response.parsed_body.fetch("employees").sole

      expect(tia.fetch("pay_preview")).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => 19.8182,
        "estimated_straight_time_pay" => 872.0,
        "estimated_overtime_premium_pay" => 39.64,
        "estimated_gross_pay" => 911.64
      )
    end

    it "keeps unsupported mixed-rate and exempt salary profiles strictly OFF while preserving compensable hours and differences" do
      # Unsupported mixed-rate: 44h worked (40h reg + 4h OT) with 2 concurrent active rates on the same date
      unsupported_shifts = [
        create_completed_shift!(employee: mixed_unsupported_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00")),
        create_completed_shift!(employee: mixed_unsupported_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "18:00:00")),
        create_completed_shift!(employee: mixed_unsupported_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "18:00:00")),
        create_completed_shift!(employee: mixed_unsupported_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00")),
        create_completed_shift!(employee: mixed_unsupported_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "12:00:00"))
      ]
      unsupported_shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      # Exempt salary worker: 8h worked
      salary_shift = create_completed_shift!(employee: salary_exempt_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(salary_shift)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)

      mina = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == mixed_unsupported_worker.id }
      expect(mina.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "unsupported_mixed_rate",
        "estimated_gross_pay" => nil
      )
      # Compensable worked/regular/OT hours MUST still be preserved!
      expect(mina.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 40.0,
        "overtime_hours" => 4.0,
        "total_hours" => 44.0
      )
      suppressed_diff = mina.fetch("differences").find { |d| d["code"] == "pay_preview_suppressed_hours_preserved" }
      expect(suppressed_diff).to include("compensable_preserved" => true)
      expect(suppressed_diff.fetch("details")).to include(
        "rate_profile_status" => "unsupported_mixed_rate",
        "preserved_total_hours" => 44.0,
        "preserved_regular_hours" => 40.0,
        "preserved_overtime_hours" => 4.0
      )

      sam = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == salary_exempt_worker.id }
      expect(sam.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "unsupported_pay_basis",
        "estimated_gross_pay" => nil
      )
      expect(sam.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 8.0,
        "overtime_hours" => 0.0,
        "total_hours" => 8.0
      )
      expect(sam.fetch("differences").map { |d| d["code"] }).to include("pay_preview_suppressed_hours_preserved")

      # Switched-off live client remains strictly OFF
      live_period = TenantScope.with_company(home_company.id) do
        create(:pay_period, company: home_company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24), status: "draft")
      end
      get "/api/v1/admin/pay_periods/#{live_period.id}/native_hours_preview", headers: staff_headers(org_admin, target_company: home_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end
end
