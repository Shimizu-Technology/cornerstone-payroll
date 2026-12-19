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
        verified_mixed = [ mixed_covered_worker, mixed_wage_transition_worker ].include?(emp)
        EmployeeWorkProfile.create!(
          company: company,
          employee: emp,
          effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly",
          overtime_status: "nonexempt",
          mixed_rate_pay_basis: verified_mixed ? "weighted_average_778_115" : nil,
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
      # Also leave Mon with pending OT status to prove CR-4: a day with 0h OT does NOT emit day-level pending OT notice!
      approve_shift!(s_mon) # 0h OT day in a 46h week -> pending OT auth on shift, 0h OT on Mon
      [ s_tue, s_wed, s_thu ].each { |s| approve_shift!(s, overtime_authorization_status: "approved") }
      approve_shift!(s_fri) # defaults to "pending" because weekly OT is flagged!

      # Assert Period 1 first: Mon-Wed = 30h regular, 0h OT, $600.00 gross, NO day-level pending OT notice on 0h-OT Mon!
      post "/api/v1/admin/pay_periods/#{period_1.id}/native_hours_preview", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana_p1 = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == hourly_worker.id }
      expect(ana_p1.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 30.0,
        "overtime_hours" => 0.0,
        "total_hours" => 30.0
      )
      expect(ana_p1.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_straight_time_pay" => 600.0,
        "estimated_overtime_premium_pay" => 0.0,
        "estimated_regular_pay" => 600.0,
        "estimated_overtime_pay" => 0.0,
        "estimated_gross_pay" => 600.0
      )
      expect(ana_p1.fetch("differences").map { |d| d["code"] }).not_to include("overtime_authorization_pending_preserved")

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
      expect(response.parsed_body.dig("shift", "compensable_time")).to include(
        "overtime_flagged" => true,
        "overtime_authorization_status" => "pending",
        "daily_overtime_seconds" => 7200,
        "daily_overtime_threshold_seconds" => 28_800
      )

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

    it "applies non-default weekly overtime threshold (36h weekly, nil daily) in both ShiftReview and preview" do
      TenantScope.with_company(company.id) do
        @workweek.update!(weekly_overtime_threshold_hours: 36.0, daily_overtime_threshold_hours: nil)
      end

      # Mon-Thu 8h each (32h) + Fri 6h = 38h total -> 36h regular + 2h weekly OT, 0h daily OT
      shifts = [
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "14:00:00"))
      ]

      # ShiftReview flags pending OT on Friday at 38h (> 36h threshold)
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shifts.last.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "compensable_time")).to include(
        "overtime_flagged" => true,
        "overtime_authorization_status" => "pending",
        "weekly_overtime_threshold_seconds" => 36 * 3600,
        "weekly_overtime_seconds" => 2 * 3600
      )

      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").sole
      expect(ana.fetch("compensable_hours")).to include(
        "allocation_complete" => true,
        "regular_hours" => 36.0,
        "overtime_hours" => 2.0,
        "daily_overtime_hours" => 0.0,
        "weekly_overtime_hours" => 2.0,
        "total_hours" => 38.0
      )
      # 36 * $20 + 2 * $30 = $720 + $60 = $780.00 (straight-time $760 + OT premium $20 = $780)
      expect(ana.fetch("pay_preview")).to include(
        "supported" => true,
        "estimated_straight_time_pay" => 760.0,
        "estimated_overtime_premium_pay" => 20.0,
        "estimated_regular_pay" => 720.0,
        "estimated_overtime_pay" => 60.0,
        "estimated_gross_pay" => 780.0
      )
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
        "estimated_regular_pay" => 880.0,
        "estimated_overtime_pay" => 144.55,
        "estimated_gross_pay" => 1024.55
      )
      expect((luis.dig("pay_preview", "estimated_regular_pay") + luis.dig("pay_preview", "estimated_overtime_pay")).round(2)).to eq(1024.55)
      expect((luis.dig("pay_preview", "estimated_straight_time_pay") + luis.dig("pay_preview", "estimated_overtime_premium_pay")).round(2)).to eq(1024.55)
      expect(luis.dig("pay_preview", "rate_segments")).to match([
        a_hash_including("rate" => 20.0, "workweek_worked_hours" => 24.0, "workweek_straight_time_pay" => 480.0),
        a_hash_including("rate" => 25.0, "workweek_worked_hours" => 20.0, "workweek_straight_time_pay" => 500.0)
      ])
      expect(luis.fetch("differences").map { |d| d["code"] }).to include(
        "mixed_rate_weighted_average_applied",
        "mixed_rate_pay_path_dependency"
      )

      # 2. Same workweek split across two pay periods (cutoff between Dec 9 and Dec 10) -> exact cent conservation!
      p1, p2 = TenantScope.with_company(company.id) do
        [
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft"),
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29), status: "draft")
        ]
      end

      # Period 1 has no overtime by its Dec 9 cutoff, so the later $25 days
      # can't change its pay: it is priced at its own $20 rate.
      get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p1_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(p1_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_single_rate",
        "effective_regular_rate" => 20.0,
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

      # Two concurrent rates and shifts with no work category: held rather
      # than guessing which rate pays them (#1324).
      mina = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == mixed_unsupported_worker.id }
      expect(mina.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "missing_work_category",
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
        "rate_profile_status" => "missing_work_category",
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

    it "keeps an ordinary mid-week raise WITHOUT verified mixed_rate_pay_basis strictly OFF while preserving hours" do
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: hourly_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          pay_rate: 25.00,
          reason: "Ordinary mid-week raise without weighted mixed-rate opt-in"
        ).call!
      end

      s_mon = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      s_thu = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00"))
      [ s_mon, s_thu ].each { |s| approve_shift!(s) }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").sole
      expect(ana.fetch("compensable_hours")).to include("allocation_complete" => true, "regular_hours" => 16.0, "total_hours" => 16.0)
      expect(ana.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "unsupported_mixed_rate",
        "estimated_gross_pay" => nil
      )
    end

    it "keeps a rate change strictly BETWEEN two workweeks single-rate per workweek without mislabeling or blocking" do
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: hourly_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 13), # Sunday start of Week 2!
          pay_rate: 25.00,
          reason: "Between-workweek rate increase"
        ).call!
      end

      # Week 1 (Dec 6-12): 44h @ $20 (40h reg $800 + 4h OT $120 = $920)
      # Week 2 (Dec 13-19): 40h @ $25 (40h reg $1,000 + 0h OT = $1,000)
      shifts = [
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "12:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-14", "08:00:00"), out_at: guam_ts("2026-12-14", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-15", "08:00:00"), out_at: guam_ts("2026-12-15", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-16", "08:00:00"), out_at: guam_ts("2026-12-16", "18:00:00")),
        create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-17", "08:00:00"), out_at: guam_ts("2026-12-17", "18:00:00"))
      ]
      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").sole
      expect(ana.fetch("pay_preview")).to include(
        "supported" => true,
        "rate_profile_status" => "verified_single_rate",
        "calculation_method" => "single_rate",
        "pay_rate" => nil,
        "effective_regular_rate" => nil,
        "estimated_straight_time_pay" => 1880.0,
        "estimated_overtime_premium_pay" => 40.0,
        "estimated_regular_pay" => 1800.0,
        "estimated_overtime_pay" => 120.0,
        "estimated_gross_pay" => 1920.0
      )
      expect(ana.dig("pay_preview", "workweek_rate_calculations")).to match([
        a_hash_including("workweek_started_on" => "2026-12-06", "effective_regular_rate" => 20.0, "period_gross_pay" => 920.0),
        a_hash_including("workweek_started_on" => "2026-12-13", "effective_regular_rate" => 25.0, "period_gross_pay" => 1000.0)
      ])
    end

    it "suppresses provisional boundary mixed-rate pay before workweek completion, then conserves cents and reports prior-period OT true-up once complete" do
      TenantScope.with_company(company.id) do
        @workweek.update!(daily_overtime_threshold_hours: 8.0, weekly_overtime_threshold_hours: 40.0)
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          pay_rate: 25.00,
          reason: "Mid-week promotion to $25/hr"
        ).call!
      end

      p1, p2 = TenantScope.with_company(company.id) do
        [
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft"),
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29), status: "draft")
        ]
      end

      # Period 1 day: Mon Dec 7 10h @ $20/hr (8h reg + 2h daily OT)
      s_mon = create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00"))
      approve_shift!(s_mon, overtime_authorization_status: "approved")

      # (a) Preview Period 1 BEFORE Period 2 / workweek end (Dec 9 < Dec 12) -> provisional suppression!
      travel_to(guam_zone.local(2026, 12, 9, 18, 0)) do
        get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
        expect(response).to have_http_status(:ok)
        provisional = response.parsed_body.fetch("employees").sole
        expect(provisional.fetch("compensable_hours")).to include(
          "allocation_complete" => true,
          "regular_hours" => 8.0,
          "overtime_hours" => 2.0,
          "total_hours" => 10.0
        )
        expect(provisional.fetch("pay_preview")).to include(
          "supported" => false,
          "rate_profile_status" => "provisional_mixed_rate_boundary_workweek",
          "estimated_gross_pay" => nil
        )
        expect(provisional.fetch("differences").map { |d| d["code"] }).to include("pay_preview_suppressed_hours_preserved")
      end

      # (b) Period 2 day added: Thu Dec 10 10h @ $25/hr (8h reg + 2h daily OT); previewed after full week (Dec 19)
      # Full workweek: 10h @ $20 ($200) + 10h @ $25 ($250) = 20h, $450 straight-time -> final weighted rate = $22.50/hr!
      # Full workweek OT premium = 0.5 * $22.50 * 4h = $45.00 -> full workweek gross = $495.00!
      # Period 1 partial rate was $20.00/hr -> Period 1 partial OT premium on 2h was $20.00 vs final $22.50 -> true-up delta = +$2.50!
      s_thu = create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00"))
      approve_shift!(s_thu, overtime_authorization_status: "approved")
      approve_shift!(s_mon, overtime_authorization_status: "approved", action_key: "reapprove-mon-after-thu")

      get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p1_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(p1_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => 22.5,
        "estimated_straight_time_pay" => 200.0,
        "estimated_overtime_premium_pay" => 22.5,
        "estimated_gross_pay" => 222.5
      )

      get "/api/v1/admin/pay_periods/#{p2.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p2_emp = response.parsed_body.fetch("employees").sole
      p2_pay = p2_emp.fetch("pay_preview")
      expect(p2_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => 22.5,
        "estimated_straight_time_pay" => 250.0,
        "estimated_overtime_premium_pay" => 22.5,
        "estimated_gross_pay" => 272.5
      )
      expect((p1_pay["estimated_gross_pay"] + p2_pay["estimated_gross_pay"]).round(2)).to eq(495.0)
      expect(p2_pay.fetch("workweek_rate_calculations").sole).to include(
        "prior_period_overtime_hours" => 2.0,
        "prior_period_partial_regular_rate" => 20.0,
        "effective_regular_rate" => 22.5,
        "prior_period_ot_true_up" => 2.5
      )
      expect(p2_emp.fetch("differences").map { |d| d["code"] }).to include("weighted_rate_boundary_true_up")
    end

    it "keeps provisional boundary suppression active on ww_end and enables calculation on ww_end + 1 day" do
      TenantScope.with_company(company.id) do
        @workweek.update!(daily_overtime_threshold_hours: 8.0, weekly_overtime_threshold_hours: 40.0)
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          pay_rate: 25.00,
          reason: "Mid-week promotion to $25/hr"
        ).call!
      end

      p1 = TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft")
      end

      # Mon Dec 7 10h @ $20/hr: 8h reg + 2h daily OT before the Dec 9 cutoff,
      # so the $25 days after it would set that overtime's weighted rate.
      s_mon = create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00"))
      approve_shift!(s_mon, overtime_authorization_status: "approved")

      # Workweek is Sun Dec 6..Sat Dec 12 (ww_end = 2026-12-12 > p1.end_date = 2026-12-09).
      # On ww_end itself, shifts on that final day may still be unrecorded -> stay provisionally suppressed.
      travel_to(guam_zone.local(2026, 12, 12, 23, 0)) do
        get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
        expect(response).to have_http_status(:ok)
        on_ww_end = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
        expect(on_ww_end).to include(
          "supported" => false,
          "rate_profile_status" => "provisional_mixed_rate_boundary_workweek",
          "estimated_gross_pay" => nil
        )
      end

      # On ww_end + 1 day (Sun Dec 13), the boundary workweek is closed -> calculation succeeds.
      travel_to(guam_zone.local(2026, 12, 13, 0, 5)) do
        get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
        expect(response).to have_http_status(:ok)
        after_ww_end = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
        expect(after_ww_end).to include(
          "supported" => true,
          "estimated_gross_pay" => 220.0
        )
      end
    end

    it "prices a boundary workweek with no overtime by the cutoff before the week ends, whatever its later days hold" do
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

      p1 = TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft")
      end

      # Mon Dec 7 8h @ $20/hr with no overtime by the Dec 9 cutoff. A $25
      # shift after the cutoff is still unreviewed.
      s_mon = create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(s_mon)
      create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00"))

      travel_to(guam_zone.local(2026, 12, 12, 23, 0)) do
        get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
        expect(response).to have_http_status(:ok)
        row = response.parsed_body.fetch("employees").sole
        expect(row.fetch("compensable_hours")).to include("allocation_complete" => true, "regular_hours" => 8.0, "overtime_hours" => 0.0)
        expect(row.fetch("workweeks").sole).to include("incomplete_reason" => nil, "context_ended_on" => "2026-12-09")
        expect(row.fetch("pay_preview")).to include(
          "supported" => true,
          "rate_profile_status" => "verified_single_rate",
          "estimated_gross_pay" => 160.0
        )
        expect(response.parsed_body.dig("manifest", "boundary_workweek_revisions")).to eq([])
      end
    end

    it "unifies spanning-boundary and whole-week weighted mixed-rate regular/overtime split to the exact cent when OT falls on a higher-rate period" do
      # 30h @ $10 in Period 1 (Mon-Wed 10h each) + 15h @ $20 in Period 2 (Thu 10h, Fri 5h -> 5h weekly OT on $20 day).
      # Weighted rate = $600 / 45h = $13.3333.../hr; OT premium = 0.5 * (40/3) * 5 = $33.33; Gross = $633.33.
      # Split as Payroll time's rate buckets price it (#1324): regular hours at their own rates (30h x $10 +
      # 10h x $20 = $500.00); overtime pay is the rest, 5h x $20 + $33.33 premium = $133.33.
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 1),
          pay_rate: 10.00,
          reason: "Lower rate for Period 1 days"
        ).call!
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 10),
          pay_rate: 20.00,
          reason: "Higher rate for Period 2 days"
        ).call!
      end

      p1, p2 = TenantScope.with_company(company.id) do
        [
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft"),
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29), status: "draft")
        ]
      end

      shifts = [
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "18:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "18:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "13:00:00"))
      ]
      shifts.each { |s| approve_shift!(s, overtime_authorization_status: "approved") }

      # Whole-week preview (pay_period covers Dec 6..Dec 19)
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      whole_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(whole_pay).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "estimated_straight_time_pay" => 600.0,
        "estimated_overtime_premium_pay" => 33.33,
        "estimated_regular_pay" => 500.0,
        "estimated_overtime_pay" => 133.33,
        "estimated_gross_pay" => 633.33
      )

      # Spanning Period 1 + Period 2 previews
      get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p1_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")

      get "/api/v1/admin/pay_periods/#{p2.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p2_pay = response.parsed_body.fetch("employees").sole.fetch("pay_preview")

      expect(p1_pay).to include(
        "estimated_regular_pay" => 300.0,
        "estimated_overtime_pay" => 0.0,
        "estimated_gross_pay" => 300.0
      )
      expect(p2_pay).to include(
        "estimated_regular_pay" => 200.0,
        "estimated_overtime_pay" => 133.33,
        "estimated_gross_pay" => 333.33
      )
      expect((p1_pay["estimated_regular_pay"] + p2_pay["estimated_regular_pay"]).round(2)).to eq(whole_pay["estimated_regular_pay"])
      expect((p1_pay["estimated_overtime_pay"] + p2_pay["estimated_overtime_pay"]).round(2)).to eq(whole_pay["estimated_overtime_pay"])
      expect((p1_pay["estimated_gross_pay"] + p2_pay["estimated_gross_pay"]).round(2)).to eq(whole_pay["estimated_gross_pay"])
    end

    it "does NOT blend effective_regular_rate across multi-workweek periods and conserves straight-time cents across fractional-cent period boundaries" do
      # 1. Multi-workweek verified mixed-rate period with two different workweek weighted rates
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker, actor: org_admin, source: "admin",
          effective_on: Date.new(2026, 12, 10), pay_rate: 25.00, reason: "Week 1 rate step"
        ).call!
        EmployeeCompensationChangeService.new(
          employee: mixed_covered_worker, actor: org_admin, source: "admin",
          effective_on: Date.new(2026, 12, 17), pay_rate: 30.00, reason: "Week 2 rate step"
        ).call!
      end

      shifts = [
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-14", "08:00:00"), out_at: guam_ts("2026-12-14", "16:00:00")),
        create_completed_shift!(employee: mixed_covered_worker, in_at: guam_ts("2026-12-17", "08:00:00"), out_at: guam_ts("2026-12-17", "16:00:00"))
      ]
      shifts.each { |s| approve_shift!(s) }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{mixed_covered_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      multi = response.parsed_body.fetch("employees").sole.fetch("pay_preview")
      expect(multi).to include(
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "effective_regular_rate" => nil,
        "estimated_straight_time_pay" => 800.0,
        "estimated_overtime_premium_pay" => 0.0,
        "estimated_regular_pay" => 800.0,
        "estimated_overtime_pay" => 0.0,
        "estimated_gross_pay" => 800.0
      )
      expect(multi.fetch("workweek_rate_calculations")).to match([
        a_hash_including("workweek_started_on" => "2026-12-06", "effective_regular_rate" => 22.5, "period_straight_time_pay" => 360.0),
        a_hash_including("workweek_started_on" => "2026-12-13", "effective_regular_rate" => 27.5, "period_straight_time_pay" => 440.0)
      ])

      # 2. Fractional-cent straight-time conservation across period-spanning workweek:
      # 7.5h @ $19.5606... -> use exact $19.57/hr for 7.5h = $146.775 before cutoff + 7.5h @ $19.57 = $146.775 after cutoff = $293.55 total!
      # Independent rounding would yield $146.78 + $146.78 = $293.56 (1¢ drift); cumulative rounding MUST yield $146.78 + $146.77 = $293.55!
      frac_worker = TenantScope.with_company(company.id) do
        emp = create(:employee, company: company, department: nil, first_name: "Cora", last_name: "Cent", employment_type: "hourly", pay_rate: 19.57)
        EmployeeWorkProfile.create!(
          company: company, employee: emp, effective_on: Date.new(2026, 1, 1),
          pay_basis: "hourly", overtime_status: "nonexempt", timekeeping_mode: "manual",
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current
        )
        subj = TimekeepingClockSubject.create!(company: company, employee: emp)
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subj, employee: emp, review_group: @review_group, version: 1,
          assigned_at: guam_zone.local(2026, 12, 1, 0, 0), assigned_by_user: org_admin, status: "active"
        )
        @subjects[emp.id] = subj
        emp
      end

      p1, p2 = TenantScope.with_company(company.id) do
        [
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 9), pay_date: Date.new(2026, 12, 15), status: "draft"),
          create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29), status: "draft")
        ]
      end

      s1 = create_completed_shift!(employee: frac_worker, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "15:30:00"))
      s2 = create_completed_shift!(employee: frac_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "15:30:00"))
      [ s1, s2 ].each { |s| approve_shift!(s) }

      get "/api/v1/admin/pay_periods/#{p1.id}/native_hours_preview?employee_id=#{frac_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p1_gross = response.parsed_body.fetch("employees").sole.dig("pay_preview", "estimated_gross_pay")

      get "/api/v1/admin/pay_periods/#{p2.id}/native_hours_preview?employee_id=#{frac_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      p2_gross = response.parsed_body.fetch("employees").sole.dig("pay_preview", "estimated_gross_pay")

      expect(p1_gross).to eq(146.78)
      expect(p2_gross).to eq(146.77)
      expect((p1_gross + p2_gross).round(2)).to eq(293.55)
    end
  end

  describe "Blocker & fail-closed regression invariants" do
    it "preserves byte-identical default-threshold fingerprints for pre-existing approved review decisions and DailyTimeRecords" do
      shift = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(shift)

      # 1. Verify ShiftReview's material_evidence_fingerprint is byte-identical to pre-PR 35dca7695
      #    (5-element workweek_policy tuple without threshold fields) and satisfies decision_covers_current_material?.
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      current_fp = response.parsed_body.dig("shift", "source_revision", "material_evidence_fingerprint")

      decision = TimekeepingShiftReviewDecision.where(shift_id: shift.id).last!
      work_profile = EmployeeWorkProfile.for_date(hourly_worker.id, Date.new(2026, 12, 7))
      pre_pr_material_fp = Digest::SHA256.hexdigest(JSON.generate(
        shift_id: shift.id,
        status: shift.status,
        clocked_in_at: shift.clocked_in_at.utc.iso8601(6),
        clocked_out_at: shift.clocked_out_at.utc.iso8601(6),
        clock_in_work_date: shift.clock_in_work_date.iso8601,
        clock_out_work_date: shift.clock_out_work_date.iso8601,
        workweek_started_on: shift.workweek_started_on.iso8601,
        worked_seconds: shift.worked_seconds,
        paid_break_seconds: shift.paid_break_seconds,
        unpaid_break_seconds: shift.unpaid_break_seconds,
        correction: nil,
        punches: [],
        breaks: [],
        recovery_events: [],
        exceptions: [],
        material_neighbors: [],
        workweek_policy: [
          [ "2026-12-06", "2026-12-06", @workweek.id, 0, "confirmed" ],
          [ "2026-12-07", "2026-12-06", @workweek.id, 0, "confirmed" ]
        ],
        work_profile: {
          "pay_basis" => work_profile.pay_basis,
          "overtime_status" => work_profile.overtime_status,
          "confirmation_status" => work_profile.confirmation_status,
          "standard_weekly_hours" => work_profile.standard_weekly_hours&.to_f
        },
        threshold_predicates: {
          overtime_flagged: false,
          workweek_overtime_crossed: [ [ "2026-12-06", false ] ],
          workday_predicates: [ [ "2026-12-07", true, false, false ] ],
          split_shift_exceeds_14_hours: false,
          split_exceeding_pairs: []
        }
      ))
      expect(current_fp).to eq(pre_pr_material_fp)
      expect(decision.metadata["material_evidence_fingerprint"]).to eq(pre_pr_material_fp)
      expect(response.parsed_body.dig("shift", "source_revision", "decision_covers_current_material")).to eq(true)
      expect(response.parsed_body.dig("shift", "current_review_status")).to eq("approved")

      # 2. Seed a pre-existing DailyTimeRecord with the exact pre-PR 35dca7695 default-threshold
      #    projection_fingerprint and verify persisting replay does NOT supersede (revision stays 1, replayed: true).
      pre_pr_projection_evidence = {
        "schema_version" => Timekeeping::NativeDayProjection::SCHEMA_VERSION,
        "clock_subject_id" => @subjects[hourly_worker.id].id,
        "work_date" => "2026-12-07",
        "workweek_started_on" => "2026-12-06",
        "workweek_starts_on_weekday" => 0,
        "workweek_confirmation_status" => "confirmed",
        "exact_worked_seconds_rational" => "28800/1",
        "worked_seconds" => 28_800,
        "worked_hours_decimal" => "8.0",
        "work_profile" => {
          "employee_work_profile_id" => work_profile.id,
          "pay_basis" => "hourly",
          "overtime_status" => "nonexempt",
          "confirmation_status" => "confirmed",
          "exempt" => false
        },
        "contributing_shifts" => [
          {
            "shift_id" => shift.id,
            "correction_id" => nil,
            "correction_revision" => 0,
            "decision_id" => decision.id,
            "decision_number" => decision.decision_number,
            "review_status" => "approved",
            "overtime_authorization_status" => "not_applicable",
            "decision_current" => true,
            "reviewer_user_id" => decision.actor_user_id,
            "decided_at" => decision.decided_at.utc.iso8601(6),
            "material_evidence_fingerprint" => pre_pr_material_fp,
            "revision_token" => "s#{shift.id}:c0:d#{decision.decision_number}:e#{pre_pr_material_fp[0, 32]}",
            "day_worked_seconds" => 28_800,
            "effective_clocked_in_at" => shift.clocked_in_at.utc.iso8601(6),
            "effective_clocked_out_at" => shift.clocked_out_at.utc.iso8601(6),
            "crosses_midnight" => false,
            "breaks" => []
          }
        ],
        "break_summary" => {
          "paid_rest_seconds" => 0,
          "paid_meal_seconds" => 0,
          "on_duty_meal_seconds" => 0,
          "unpaid_meal_seconds" => 0,
          "qualifying_unpaid_meal_seconds" => 0,
          "qualifying_unpaid_meal_count" => 0,
          "paid_break_seconds" => 0,
          "unpaid_break_seconds" => 0
        },
        "meal_waiver" => {
          "work_date" => "2026-12-07",
          "worked_seconds" => 28_800,
          "meal_required" => true,
          "meal_waiver_eligible" => false,
          "worker_reported" => false,
          "employer_attested" => false,
          "pending_employer_attestation" => false,
          "effective" => false,
          "status" => "none"
        },
        "split_shift" => {
          "detected" => false,
          "overnight" => false,
          "span_seconds" => nil,
          "exceeds_14_hours" => false,
          "emergency_recorded" => false,
          "emergency_approved" => false,
          "emergency_pending_approval" => false,
          "related_shift_ids" => []
        },
        "overtime_disposition" => {
          "statuses" => [ "not_applicable" ],
          "any_pending" => false,
          "any_denied_unauthorized" => false,
          "all_approved_or_not_applicable" => true
        }
      }
      pre_pr_projection_fp = Digest::SHA256.hexdigest(JSON.generate(pre_pr_projection_evidence))

      seeded_dtr = TenantScope.with_company(company.id) do
        DailyTimeRecord.create!(
          company: company,
          employee: hourly_worker,
          employee_work_profile: work_profile,
          work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6),
          scheduled_hours: 0,
          actual_worked_hours: 8.0,
          pto_hours: 0,
          holiday_hours: 0,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          revision: 1,
          projection_fingerprint: pre_pr_projection_fp,
          projection_evidence: pre_pr_projection_evidence
        )
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      replayed_day = response.parsed_body.fetch("employees").sole.fetch("days").sole
      expect(replayed_day).to include(
        "daily_time_record_id" => seeded_dtr.id,
        "revision" => 1,
        "replayed" => true,
        "projection_fingerprint" => pre_pr_projection_fp
      )
      expect(DailyTimeRecord.where(employee_id: hourly_worker.id, work_date: Date.new(2026, 12, 7)).count).to eq(1)
    end

    it "fails closed on mixed exempt/nonexempt workweeks without resetting the 40h accumulator" do
      # Change salary_exempt_worker from nonexempt to exempt mid-week (Dec 10)
      TenantScope.with_company(company.id) do
        existing = EmployeeWorkProfile.find_by!(employee_id: salary_exempt_worker.id)
        existing.update!(
          overtime_status: "nonexempt",
          exemption_reason: nil,
          salary_covers_weekly_hours: 40,
          salary_coverage_reason: "Salary covers 40 regular hours per week",
          ends_on: Date.new(2026, 12, 9)
        )
        EmployeeWorkProfile.create!(
          company: company,
          employee: salary_exempt_worker,
          effective_on: Date.new(2026, 12, 10),
          pay_basis: "salary",
          overtime_status: "exempt",
          exemption_reason: "Promoted to exempt executive role mid-week",
          standard_weekly_hours: 40,
          timekeeping_mode: "manual",
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: org_admin,
          confirmed_at: Time.current
        )
      end

      s_mon = create_completed_shift!(employee: salary_exempt_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      s_thu = create_completed_shift!(employee: salary_exempt_worker, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "16:00:00"))
      [ s_mon, s_thu ].each { |s| approve_shift!(s) }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{salary_exempt_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      sam = response.parsed_body.fetch("employees").sole

      expect(sam.fetch("compensable_hours")).to include(
        "allocation_complete" => false,
        "regular_hours" => nil,
        "overtime_hours" => nil,
        "total_hours" => 16.0
      )
      expect(sam.fetch("workweeks").sole).to include(
        "allocation_complete" => false,
        "incomplete_reason" => "mixed_exemption_workweek",
        "overtime_counted_once" => nil
      )
      expect(sam.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "mixed_exemption_workweek",
        "estimated_gross_pay" => nil
      )
    end

    it "fails closed in BOTH ShiftReview and NativeHoursWorksheetPreview on a mid-week threshold change" do
      s_mon = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "18:00:00"))
      approve_shift!(s_mon)

      # Introduce a mid-week threshold change effective Wed Dec 9 (inside Sun Dec 6..Sat Dec 12 workweek)
      TenantScope.with_company(company.id) do
        @workweek.update!(ends_on: Date.new(2026, 12, 8))
        CompanyWorkweek.create!(
          company: company,
          starts_on_weekday: 0,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 12, 9),
          weekly_overtime_threshold_hours: 40.0,
          daily_overtime_threshold_hours: 8.0,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: org_admin,
          confirmed_at: Time.current,
          notes: "Mid-week threshold change test row"
        )
      end

      # ShiftReview fails closed: confirmation_status -> needs_confirmation, unconfirmed_workweek -> true, thresholds -> nil, stale approval!
      get "/api/v1/admin/timekeeping_reviews/shifts/#{s_mon.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      sr_shift = response.parsed_body.fetch("shift")
      expect(sr_shift.dig("pay_policy", "workweek")).to include(
        "confirmation_status" => "needs_confirmation",
        "unconfirmed_workweek" => true,
        "weekly_overtime_threshold_hours" => nil,
        "daily_overtime_threshold_hours" => nil
      )
      expect(sr_shift.dig("compensable_time", "unconfirmed_workweek")).to eq(true)
      expect(sr_shift["has_exceptions"]).to eq(true)
      expect(sr_shift.dig("source_revision", "decision_covers_current_material")).to eq(false)

      # Re-approve shift and verify preview also fails closed on mid-week threshold change
      approve_shift!(s_mon)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").sole
      expect(ana.fetch("workweeks").sole).to include(
        "allocation_complete" => false,
        "incomplete_reason" => "unconfirmed_workweek",
        "overtime_counted_once" => nil
      )
      expect(ana.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "unconfirmed_workweek"
      )
    end

    it "ties split-shift emergency attestation to the exact pair span so an attested 15.5h pair never marks an unattested 20h pair as attested" do
      # Shift 1: Mon 06:00-08:00 (2h)
      # Shift 2: Mon 19:30-21:30 (2h) -> 15.5h span with Shift 1 (ATTESTED)
      # Shift 3: Tue 00:00-02:00 (2h) -> 20.0h overnight span with Shift 1 (UNATTESTED)
      s1 = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "06:00:00"), out_at: guam_ts("2026-12-07", "08:00:00"))
      s2 = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-07", "19:30:00"), out_at: guam_ts("2026-12-07", "21:30:00"))
      s3 = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-08", "00:00:00"), out_at: guam_ts("2026-12-08", "02:00:00"))

      # Attest ONLY the (s1, s2) 15.5h pair!
      TenantScope.with_company(company.id) do
        pair_meta = Timekeeping::PolicyEvaluator.split_pair_metadata(
          first_shift: s1,
          second_shift: s2,
          related_shift: s2,
          span_seconds: (s2.clocked_out_at - s1.clocked_in_at).round,
          overnight: false
        )
        TimekeepingShiftException.create!(
          company: company, clock_subject: @subjects[hourly_worker.id], employee_id: hourly_worker.id,
          shift: s1, related_shift: s2, module_switch: @activation, actor_user: manager,
          exception_type: "split_shift_emergency", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          employer_consented: true, extraordinary_emergency: true,
          reason: "Typhoon shelter coverage for evening shift", evidence_summary: "Approved emergency attestation for s1-s2",
          recorded_at: s2.clocked_out_at, client_action_key: "attest-s1-s2", metadata: pair_meta
        )
      end

      [ s1, s2, s3 ].each { |s| approve_shift!(s) }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview?employee_id=#{hourly_worker.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body.fetch("employees").sole
      mon_day = ana.fetch("days").find { |d| d["work_date"] == "2026-12-07" }
      expect(mon_day.dig("split_shift", "exceeds_14_hours")).to eq(true)
      expect(mon_day.dig("split_shift", "emergency_approved")).to eq(false)

      mon_split_diffs = ana.fetch("differences").select { |d| d["work_date"] == "2026-12-07" && d["category"] == "split_shift" }
      approved_pair = mon_split_diffs.find { |d| d["code"] == "split_shift_over_14h_emergency_approved" }
      unattested_pair = mon_split_diffs.find { |d| d["code"] == "overnight_split_shift_over_14h_unattested" }
      expect(approved_pair).to be_present
      expect(approved_pair.dig("details", "span_hours")).to eq(15.5)
      expect(approved_pair.dig("details", "emergency_approved")).to eq(true)
      expect(unattested_pair).to be_present
      expect(unattested_pair.dig("details", "span_hours")).to eq(20.0)
      expect(unattested_pair.dig("details", "emergency_approved")).to eq(false)

      # Overnight split-shift pair is deduplicated across dates and attached only to the first shift's work_date.
      overnight_unattested_diffs = ana.fetch("differences").select { |d| d["code"] == "overnight_split_shift_over_14h_unattested" }
      expect(overnight_unattested_diffs.size).to eq(1)
      expect(overnight_unattested_diffs.sole["work_date"]).to eq("2026-12-07")
    end

    it "does not falsely flag pre-history days before a company's earliest non-Sunday CompanyWorkweek as a mid-week conflict in ShiftReview" do
      TenantScope.with_company(company.id) do
        CompanyWorkweek.where(company_id: company.id).delete_all
        # First-ever CompanyWorkweek starts on Monday (1), effective mid-week on Wed Dec 9, with 8h daily OT.
        CompanyWorkweek.create!(
          company: company,
          starts_on_weekday: 1,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 12, 9),
          weekly_overtime_threshold_hours: 40.0,
          daily_overtime_threshold_hours: 8.0,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: org_admin,
          confirmed_at: Time.current,
          notes: "Initial Monday-start workweek configuration"
        )
      end

      s_wed = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "18:00:00"))

      get "/api/v1/admin/timekeeping_reviews/shifts/#{s_wed.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      sr_shift = response.parsed_body.fetch("shift")
      expect(sr_shift.dig("pay_policy", "workweek")).to include(
        "confirmation_status" => "confirmed",
        "starts_on_weekday" => 1,
        "workweek_started_on" => "2026-12-07",
        "weekly_overtime_threshold_hours" => 40.0,
        "daily_overtime_threshold_hours" => 8.0
      )
      expect(sr_shift.dig("pay_policy", "workweek")).not_to include("unconfirmed_workweek" => true)
      expect(sr_shift.dig("compensable_time", "unconfirmed_workweek")).to eq(false)
      expect(sr_shift.dig("compensable_time", "overtime_flagged")).to eq(true)
    end

    it "keeps ShiftReview threshold in the same review scope as the subtotal when an out-of-group shift crosses into another workweek" do
      south_group = nil
      TenantScope.with_company(company.id) do
        south_group = TimekeepingReviewGroup.create!(company: company, name: "South Review", code: "SOUTH", status: "active", created_by_user: org_admin)
        # Week 1 (Dec 6-12): 40h weekly / nil daily; Week 2 (Dec 13-19): 36h weekly / 8h daily
        @workweek.update!(ends_on: Date.new(2026, 12, 12))
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 12, 13), weekly_overtime_threshold_hours: 36.0, daily_overtime_threshold_hours: 8.0,
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
          notes: "Week 2 custom thresholds"
        )
      end

      # Overnight shift in MAIN group: Sat Dec 12 22:00 -> Sun Dec 13 04:00 (2h in Week 1, 4h in Week 2)
      overnight = create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-12", "22:00:00"), out_at: guam_ts("2026-12-13", "04:00:00"))

      # Reassign worker to SOUTH (out of manager's scope) on Sun Dec 13 06:00 and add a 10h shift on Sun Dec 13 -> pushes Week 2 into daily OT!
      TenantScope.with_company(company.id) do
        a1 = TimekeepingWorkerAssignment.where(clock_subject_id: @subjects[hourly_worker.id].id, status: "active").sole
        a1.update!(status: "superseded", superseded_at: guam_ts("2026-12-13", "06:00:00"), superseded_by_user: org_admin)
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: @subjects[hourly_worker.id], employee: hourly_worker,
          review_group: south_group, version: 2, assigned_at: guam_ts("2026-12-13", "06:00:00"),
          assigned_by_user: org_admin, status: "active"
        )
      end
      create_completed_shift!(employee: hourly_worker, in_at: guam_ts("2026-12-13", "08:00:00"), out_at: guam_ts("2026-12-13", "18:00:00"))

      # Manager (MAIN only) views overnight shift:
      # Full-context overtime_flagged is true (because South pushed Week 2 into OT),
      # BUT visible subtotal and threshold MUST stay on scoped Week 1 (2026-12-06, 40h / nil), NOT leaking Week 2's 36h / 8h!
      get "/api/v1/admin/timekeeping_reviews/shifts/#{overnight.id}", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok)
      detail = response.parsed_body.fetch("shift")
      expect(detail.dig("compensable_time", "overtime_flagged")).to eq(true)
      expect(detail.dig("compensable_time", "includes_out_of_scope_shifts")).to eq(true)
      expect(detail.dig("compensable_time", "weekly_overtime_threshold_seconds")).to eq(40 * 3600)
      expect(detail.dig("compensable_time", "daily_overtime_threshold_seconds")).to be_nil
      expect(detail.dig("pay_policy", "workweek")).to include(
        "workweek_started_on" => "2026-12-06",
        "weekly_overtime_threshold_hours" => 40.0,
        "daily_overtime_threshold_hours" => nil
      )
    end
  end
end
