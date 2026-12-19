# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin timekeeping native hours worksheet preview (p1.06 / #827)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:home_company) { create(:company, organization: organization, name: "Home Live Co", payroll_environment: "live") }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Preview Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-preview-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-preview-demo" })
  end
  let(:other_demo_company) do
    create(:company,
      organization: other_organization,
      name: "Other Preview Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-preview-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-preview-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p106_org_admin")
  end
  let(:manager_north) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Marco North", clerk_id: "user_p106_mgr_north")
  end
  let(:manager_south) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Sofia South", clerk_id: "user_p106_mgr_south")
  end
  let(:unassigned_manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Uma Unassigned", clerk_id: "user_p106_mgr_unassigned")
  end
  let(:cross_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_demo_company, name: "Cross Org", clerk_id: "user_p106_cross_org")
  end

  let(:employee_a) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly", pay_rate: 20.00)
  end
  let(:employee_b) do
    create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly", pay_rate: 22.00)
  end
  let(:employee_mixed) do
    emp = create(:employee, company: company, department: nil, first_name: "Mina", last_name: "Reyes", employment_type: "hourly", pay_rate: 18.00)
    EmployeeWageRate.create!(employee: emp, label: "Barista", rate: 18.00, is_primary: true, active: true)
    EmployeeWageRate.create!(employee: emp, label: "Shift Lead", rate: 24.00, is_primary: false, active: true)
    emp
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

    CompanyAssignment.create!(user: manager_north, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: manager_south, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: unassigned_manager, company: company, granted_by: org_admin)

    TenantScope.with_company(company.id) do
      @activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      @workweek = CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0, # Sunday 00:00 Guam
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek"
      )
      [ employee_a, employee_b, employee_mixed ].each do |emp|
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

      @north_group = TimekeepingReviewGroup.create!(company: company, name: "North Group", code: "NORTH", status: "active", created_by_user: org_admin)
      @south_group = TimekeepingReviewGroup.create!(company: company, name: "South Group", code: "SOUTH", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: @north_group, user: manager_north, assigned_by_user: org_admin, assigned_at: Time.current, status: "active")
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: @south_group, user: manager_south, assigned_by_user: org_admin, assigned_at: Time.current, status: "active")

      @subject_a = TimekeepingClockSubject.create!(company: company, employee: employee_a)
      @subject_b = TimekeepingClockSubject.create!(company: company, employee: employee_b)
      @subject_mixed = TimekeepingClockSubject.create!(company: company, employee: employee_mixed)

      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: @subject_a, employee: employee_a,
        review_group: @north_group, version: 1, assigned_at: guam_zone.local(2026, 12, 1, 0, 0),
        assigned_by_user: org_admin, status: "active"
      )
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: @subject_b, employee: employee_b,
        review_group: @south_group, version: 1, assigned_at: guam_zone.local(2026, 12, 1, 0, 0),
        assigned_by_user: org_admin, status: "active"
      )
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: @subject_mixed, employee: employee_mixed,
        review_group: @north_group, version: 1, assigned_at: guam_zone.local(2026, 12, 1, 0, 0),
        assigned_by_user: org_admin, status: "active"
      )
    end

    TenantScope.with_company(other_demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: cross_org_admin, expected_id: nil)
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

  def create_completed_shift!(subject:, in_at:, out_at:, breaks: [], exceptions: [], entry_source: "phone")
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
        entry_source: entry_source,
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
        link = EmployeeAccountLink.find_by(company_id: company.id, employee_id: subject.employee_id)
        TimekeepingBreak.create!(
          company: company,
          clock_subject: subject,
          employee_id: subject.employee_id,
          shift: shift,
          module_switch: @activation,
          actor_user: link ? link.user : manager_north,
          employee_account_link: link,
          capture_channel: link ? "phone" : "manual_recovery",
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
        link = EmployeeAccountLink.find_by(company_id: company.id, employee_id: subject.employee_id)
        channel = exc.fetch(:capture_channel, exc[:authority_kind] == "employer_attestation" ? "employer_review" : (link ? "phone" : "manual_recovery"))
        TimekeepingShiftException.create!(
          company: company,
          clock_subject: subject,
          employee_id: subject.employee_id,
          shift: shift,
          related_shift: exc[:related_shift],
          module_switch: @activation,
          actor_user: exc.fetch(:actor_user, channel == "phone" && link ? link.user : manager_north),
          employee_account_link: channel == "phone" ? link : nil,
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

  def approve_shift!(shift, actor: manager_north, overtime_authorization_status: nil, action_key: nil)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(actor)
    expect(response).to have_http_status(:ok), "Failed to read shift #{shift.id}: #{response.body}"
    source_rev = response.parsed_body.dig("shift", "source_revision")

    payload = {
      review_status: "approved",
      reason: "Verified shift for native hours preview",
      expected_correction_revision: source_rev["correction_revision"],
      expected_decision_number: source_rev["decision_number"],
      expected_revision_token: source_rev["revision_token"],
      action_key: action_key || "approve-shift-#{shift.id}-#{SecureRandom.hex(4)}"
    }
    payload[:overtime_authorization_status] = overtime_authorization_status if overtime_authorization_status.present?

    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/decisions",
      params: payload.to_json,
      headers: staff_headers(actor)
    expect(response).to have_http_status(:created), "Failed to approve shift #{shift.id}: #{response.body}"
    response.parsed_body
  end

  describe "J3 representative traces, revision/replay, stale review guard, and pay-profile suppression" do
    it "keeps zero corrected overnight breaks and whole-second paid rests in the combined day totals" do
      first_date = "2026-12-07"
      next_date = "2026-12-08"
      overnight = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts(first_date, "20:00:00"), out_at: guam_ts(next_date, "03:00:00"),
        breaks: [
          { break_type: "paid_rest", paid: true, started_at: guam_ts(first_date, "21:00:00"), ended_at: guam_ts(first_date, "21:10:00") },
          { break_type: "unpaid_meal", paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
            started_at: guam_ts(next_date, "01:00:00"), ended_at: guam_ts(next_date, "01:30:00") }
        ]
      )
      morning = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts(next_date, "08:00:00"), out_at: guam_ts(next_date, "16:00:00"),
        breaks: [
          { break_type: "paid_rest", paid: true, started_at: guam_ts(next_date, "10:00:00"), ended_at: guam_ts(next_date, "10:10:00.8") },
          { break_type: "unpaid_meal", paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
            started_at: guam_ts(next_date, "12:00:00"), ended_at: guam_ts(next_date, "12:30:00") }
        ]
      )

      [
        [ overnight, "#{next_date}T03:00:00+10:00", 0, 0 ],
        [ morning, "#{next_date}T15:30:00+10:00", 600, 1_800 ]
      ].each do |shift, clock_out, paid_break_seconds, unpaid_break_seconds|
        shift_path = "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}"
        get shift_path, headers: staff_headers(manager_north)
        revision = response.parsed_body.fetch("shift").fetch("source_revision")
        post "#{shift_path}/corrections", headers: staff_headers(manager_north), params: {
          corrected_clocked_in_at: shift.clocked_in_at.iso8601(6),
          corrected_clocked_out_at: clock_out,
          corrected_paid_break_seconds: paid_break_seconds,
          corrected_unpaid_break_seconds: unpaid_break_seconds,
          expected_correction_revision: revision.fetch("correction_revision"),
          expected_decision_number: revision.fetch("decision_number"),
          expected_revision_token: revision.fetch("revision_token"),
          action_key: "corrected-break-totals-#{shift.id}", reason: "Verified effective break compensation"
        }.to_json
        expect(response).to have_http_status(:created)
      end
      [ overnight, morning ].each { |shift| approve_shift!(shift) }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      days = response.parsed_body.fetch("employees").first.fetch("days").index_by { |day| day.fetch("work_date") }
      expect(days.fetch(first_date).fetch("break_summary")).to include("paid_break_seconds" => 0, "unpaid_break_seconds" => 0)
      expect(days.fetch(next_date).fetch("break_summary")).to include(
        "paid_rest_seconds" => 600, "paid_break_seconds" => 600,
        "unpaid_meal_seconds" => 1_800, "unpaid_break_seconds" => 1_800
      )
    end

    it "reports paid short meals and keeps excluded original breaks only in the raw trace after correction" do
      date = "2026-12-07"
      shift = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts(date, "08:00:00"), out_at: guam_ts(date, "16:00:00"),
        breaks: [
          { break_type: "unpaid_meal", paid: true, started_at: guam_ts(date, "10:00:00"), ended_at: guam_ts(date, "10:20:00") },
          { break_type: "unpaid_meal", paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
            started_at: guam_ts(date, "12:00:00"), ended_at: guam_ts(date, "12:30:00") }
        ]
      )
      approve_shift!(shift)
      preview_path = "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview"
      post preview_path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      first_day = response.parsed_body.fetch("employees").first.fetch("days").first
      expect(first_day.fetch("break_summary")).to include(
        "paid_meal_seconds" => 1200, "unpaid_meal_seconds" => 1800, "unpaid_break_seconds" => 1800
      )

      shift_path = "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}"
      get shift_path, headers: staff_headers(manager_north)
      revision = response.parsed_body.fetch("shift").fetch("source_revision")
      post "#{shift_path}/corrections", headers: staff_headers(manager_north), params: {
        corrected_clocked_in_at: "#{date}T13:00:00+10:00",
        corrected_clocked_out_at: "#{date}T16:00:00+10:00",
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0,
        expected_correction_revision: revision.fetch("correction_revision"),
        expected_decision_number: revision.fetch("decision_number"),
        expected_revision_token: revision.fetch("revision_token"),
        action_key: "approve-adjusted-afternoon", reason: "Verified afternoon-only shift"
      }.to_json
      expect(response).to have_http_status(:created)
      approve_shift!(shift)

      post preview_path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      revised_day = response.parsed_body.fetch("employees").first.fetch("days").first
      expect(revised_day.fetch("worked_seconds")).to eq(10_800)
      expect(revised_day.fetch("break_summary")).to include(
        "paid_meal_seconds" => 0, "unpaid_meal_seconds" => 0, "unpaid_break_seconds" => 0
      )
      expect(revised_day.fetch("contributing_shifts").first.fetch("breaks").pluck("paid")).to eq([ true, false ])
    end

    # p1.08 B5 (memo 4.3): the company's paid-meal view is presentation only.
    it "names the company's paid-meal view and keeps both meal buckets and the manifest whichever view is set" do
      date = "2026-12-07"
      shift = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts(date, "08:00:00"), out_at: guam_ts(date, "16:00:00"),
        breaks: [
          { break_type: "unpaid_meal", paid: true, started_at: guam_ts(date, "10:00:00"), ended_at: guam_ts(date, "10:20:00") },
          { break_type: "on_duty_meal", paid: true, started_at: guam_ts(date, "12:00:00"), ended_at: guam_ts(date, "12:30:00") }
        ]
      )
      approve_shift!(shift)
      preview_path = "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview"

      get preview_path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok), response.body
      separate = response.parsed_body
      expect(separate.fetch("meal_pay_reporting_mode")).to eq("separate")

      TenantScope.with_company(company.id) do
        Timekeeping::PolicySettings.update!(company: company, actor: manager_north,
          attributes: { "meal_pay_reporting_mode" => "combined" }, expected_version: 1)
      end
      get preview_path, headers: staff_headers(manager_north)
      combined = response.parsed_body
      expect(combined.fetch("meal_pay_reporting_mode")).to eq("combined")
      day = combined.fetch("employees").first.fetch("days").first
      expect(day.fetch("break_summary")).to include("paid_meal_seconds" => 1200, "on_duty_meal_seconds" => 1800)
      expect(combined.fetch("employees")).to eq(separate.fetch("employees"))
      expect(combined.dig("manifest", "manifest_digest")).to eq(separate.dig("manifest", "manifest_digest"))
    end

    it "replays an approved day while an open split neighbor's span grows" do
      prior_day = "2026-12-18"
      shift = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts(prior_day, "11:00:00"), out_at: guam_ts(prior_day, "12:00:00")
      )
      TenantScope.with_company(company.id) do
        TimekeepingShift.create!(
          company: company, clock_subject: @subject_a, module_switch: @activation, status: "working",
          entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: guam_ts("2026-12-19", "07:00:00"),
          clock_in_work_date: Date.new(2026, 12, 19), workweek_started_on: Date.new(2026, 12, 13)
        )
      end
      approve_shift!(shift)

      path = "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview"
      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      first_manifest = response.parsed_body.fetch("manifest")
      first_day = response.parsed_body.fetch("employees").first.fetch("days").find { |day| day["work_date"] == prior_day }
      expect(first_day.dig("split_shift", "span_seconds")).to be_nil
      expect(first_day.fetch("revision")).to eq(1)

      travel 5.minutes
      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(first_manifest.fetch("manifest_digest"))
      expect(response.parsed_body.dig("manifest", "daily_time_record_revisions")).to eq(first_manifest.fetch("daily_time_record_revisions"))
    end

    it "traces paid rests, on-duty meals, qualifying & ineligible waivers, overnight split shifts, pending OT over Guam workweek boundary, and suppresses mixed-rate pay preview" do
      # 1. Paid rest + On-duty meal on 2026-12-07 (Mon, 8h total elapsed, both breaks paid -> 8.0h worked)
      s_paid_breaks = create_completed_shift!(
        subject: @subject_a,
        in_at: guam_ts("2026-12-07", "08:00:00"),
        out_at: guam_ts("2026-12-07", "16:00:00"),
        breaks: [
          { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-07", "10:00:00"), ended_at: guam_ts("2026-12-07", "10:15:00") },
          { break_type: "on_duty_meal", paid: true, started_at: guam_ts("2026-12-07", "12:00:00"), ended_at: guam_ts("2026-12-07", "12:30:00") }
        ]
      )

      # 2. Qualifying meal waiver on 2026-12-08 (Tue, 5.5h <= 6h, worker consented + employer attested)
      s_qual_waiver = create_completed_shift!(
        subject: @subject_a,
        in_at: guam_ts("2026-12-08", "08:00:00"),
        out_at: guam_ts("2026-12-08", "13:30:00"),
        exceptions: [
          { exception_type: "meal_waiver", authority_kind: "worker_report", work_date: Date.new(2026, 12, 8), worker_consented: true, employer_consented: false },
          { exception_type: "meal_waiver", authority_kind: "employer_attestation", work_date: Date.new(2026, 12, 8), worker_consented: false, employer_consented: true }
        ]
      )

      # 3. Ineligible meal waiver on 2026-12-09 (Wed, 7h > 6h, waiver recorded but ineligible)
      s_inelig_waiver = create_completed_shift!(
        subject: @subject_a,
        in_at: guam_ts("2026-12-09", "08:00:00"),
        out_at: guam_ts("2026-12-09", "15:00:00"),
        exceptions: [
          { exception_type: "meal_waiver", authority_kind: "worker_report", work_date: Date.new(2026, 12, 9), worker_consented: true, employer_consented: false },
          { exception_type: "meal_waiver", authority_kind: "employer_attestation", work_date: Date.new(2026, 12, 9), worker_consented: false, employer_consented: true }
        ]
      )

      # 4. Regular full days Thu (10h) and Fri (10h) to reach 40.5h before Sat overnight split
      s_thu = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "18:00:00"))
      s_fri = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "18:00:00"))

      # 5. Overnight split shift spanning Guam workweek boundary (Sat 2026-12-12 08:00-12:00 [4h] + Sat 22:00 to Sun 2026-12-13 02:00 [2h Sat + 2h Sun], span 18h > 14h)
      # Week 1 (Sun 2026-12-06..Sat 2026-12-12): 8 + 5.5 + 7 + 10 + 10 + 6 = 46.5h -> 40.0h regular + 6.5h OT (OT auth PENDING!)
      # Week 2 (Sun 2026-12-13..Sat 2026-12-19): 2.0h regular + 0h OT
      s_split_1 = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-12", "08:00:00"), out_at: guam_ts("2026-12-12", "12:00:00"))
      s_split_2 = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-12", "22:00:00"), out_at: guam_ts("2026-12-13", "02:00:00"))
      TenantScope.with_company(company.id) do
        split_meta = {
          "related_shift_id" => s_split_1.id.to_s,
          "originating_shift_id" => s_split_1.id.to_s,
          "originating_shift_clocked_in_at" => s_split_1.clocked_in_at.utc.iso8601(6),
          "originating_shift_clocked_out_at" => s_split_1.clocked_out_at.utc.iso8601(6),
          "paired_shift_id" => s_split_2.id.to_s,
          "paired_shift_clocked_in_at" => s_split_2.clocked_in_at.utc.iso8601(6),
          "paired_shift_clocked_out_at" => s_split_2.clocked_out_at.utc.iso8601(6),
          "split_shift_span_seconds" => 18 * 3600,
          "overnight_split_shift" => true
        }
        TimekeepingShiftException.create!(
          company: company, clock_subject: @subject_a, employee_id: employee_a.id, shift: s_split_2, related_shift: s_split_1,
          module_switch: @activation, actor_user: manager_north,
          exception_type: "split_shift_emergency", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: Date.new(2026, 12, 12),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          employer_consented: true, extraordinary_emergency: true,
          reason: "Typhoon recovery coverage", evidence_summary: "Manager attested >14h split span",
          recorded_at: guam_ts("2026-12-13", "02:30:00"),
          client_action_key: "split-attest-#{s_split_2.id}-#{SecureRandom.hex(4)}",
          metadata: split_meta
        )
      end

      # 6. Mixed-rate worker shift on 2026-12-07 (8h worked)
      s_mixed = create_completed_shift!(subject: @subject_mixed, in_at: guam_ts("2026-12-07", "09:00:00"), out_at: guam_ts("2026-12-07", "17:00:00"))

      # Approve all shifts (leaving OT authorization PENDING on the OT-crossing shifts!)
      [ s_paid_breaks, s_qual_waiver, s_inelig_waiver, s_thu, s_fri, s_split_1, s_split_2, s_mixed ].each do |shift|
        approve_shift!(shift, actor: manager_north)
      end

      # Safe read-only GET before projection MUST NOT mutate DailyTimeRecord or PayrollItem!
      expect {
        get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      }.to change(DailyTimeRecord, :count).by(0)
        .and change(PayrollItem, :count).by(0)

      expect(response).to have_http_status(:ok)
      get_body = response.parsed_body
      expect(get_body["persisted"]).to eq(false)
      expect(get_body.dig("manifest", "projected_day_count")).to eq(0)
      expect(get_body.dig("manifest", "pending_projection_day_count")).to be > 0

      # Explicit authorized POST projects DailyTimeRecord revisions without touching payable paths
      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["persisted"]).to eq(true)

      expect(body["adapter_key"]).to eq("native_clock_preview")
      expect(body["preview_only"]).to eq(true)
      expect(body["payable"]).to eq(false)
      expect(body["demo_only"]).to eq(true)
      expect(PayrollTimeAllocation.count).to eq(0)

      ana = body["employees"].find { |e| e["employee_id"] == employee_a.id }
      expect(ana).to be_present

      # Total: Week 1 = 40h reg + 6.5h OT; Week 2 = 2.0h reg + 0h OT -> 42.0h reg, 6.5h OT, 48.5h total
      expect(ana.dig("compensable_hours", "regular_hours")).to eq(42.0)
      expect(ana.dig("compensable_hours", "overtime_hours")).to eq(6.5)
      expect(ana.dig("compensable_hours", "total_hours")).to eq(48.5)

      # Known compensable OT is included in pay preview AND review disposition separately shows OT pending!
      expect(ana.dig("pay_preview", "supported")).to eq(true)
      expect(ana.dig("pay_preview", "estimated_regular_pay")).to eq(840.0) # 42 * 20
      expect(ana.dig("pay_preview", "estimated_overtime_pay")).to eq(195.0) # 6.5 * 30
      expect(ana.dig("pay_preview", "estimated_gross_pay")).to eq(1035.0)
      expect(ana.dig("review_disposition", "has_pending_overtime_authorization")).to eq(true)
      expect(ana.dig("review_disposition", "all_days_approved")).to eq(true)

      # Verify Guam workweek boundary breakdown
      ww1 = ana["workweeks"].find { |w| w["workweek_started_on"] == "2026-12-06" }
      ww2 = ana["workweeks"].find { |w| w["workweek_started_on"] == "2026-12-13" }
      expect(ww1["worked_hours"]).to eq(46.5)
      expect(ww1["overtime_hours"]).to eq(6.5)
      expect(ww2["worked_hours"]).to eq(2.0)
      expect(ww2["overtime_hours"]).to eq(0.0)

      # Verify J3 day-level traces
      day_mon = ana["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(day_mon["revision"]).to eq(1)
      expect(day_mon["ledger_key"]).to eq("native_clock")
      expect(day_mon["source"]).to eq("native_clock")
      expect(day_mon.dig("break_summary", "paid_rest_seconds")).to eq(900)
      expect(day_mon.dig("break_summary", "on_duty_meal_seconds")).to eq(1800)

      day_tue = ana["days"].find { |d| d["work_date"] == "2026-12-08" }
      expect(day_tue.dig("meal_waiver", "status")).to eq("qualifying_effective")
      expect(day_tue.dig("meal_waiver", "effective")).to eq(true)

      day_wed = ana["days"].find { |d| d["work_date"] == "2026-12-09" }
      expect(day_wed.dig("meal_waiver", "status")).to eq("ineligible_over_6h")
      expect(day_wed.dig("meal_waiver", "effective")).to eq(false)

      day_sat = ana["days"].find { |d| d["work_date"] == "2026-12-12" }
      expect(day_sat["worked_hours"]).to eq(6.0) # 4h morning + 2h before midnight
      expect(day_sat.dig("split_shift", "detected")).to eq(true)
      expect(day_sat.dig("split_shift", "overnight")).to eq(true)
      expect(day_sat.dig("split_shift", "exceeds_14_hours")).to eq(true)
      expect(day_sat.dig("split_shift", "emergency_approved")).to eq(true)

      day_sun = ana["days"].find { |d| d["work_date"] == "2026-12-13" }
      expect(day_sun["worked_hours"]).to eq(2.0) # 2h after midnight into new Guam workweek

      # Two active rates and a shift with no work category: the estimate is
      # held rather than guessing which rate pays it (#1324).
      mina = body["employees"].find { |e| e["employee_id"] == employee_mixed.id }
      expect(mina).to be_present
      expect(mina.dig("compensable_hours", "total_hours")).to eq(8.0)
      expect(mina.dig("pay_preview", "supported")).to eq(false)
      expect(mina.dig("pay_preview", "rate_profile_status")).to eq("missing_work_category")
      expect(mina.dig("pay_preview", "estimated_gross_pay")).to be_nil

      # Replay produces the EXACT same result, DTR IDs, revisions, and manifest_digest
      first_digest = body.dig("manifest", "manifest_digest")
      first_mon_dtr_id = day_mon["daily_time_record_id"]
      initial_dtr_count = TenantScope.with_company(company.id) { DailyTimeRecord.native_clock.count }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      replay_body = response.parsed_body
      expect(replay_body.dig("manifest", "manifest_digest")).to eq(first_digest)
      expect(TenantScope.with_company(company.id) { DailyTimeRecord.native_clock.count }).to eq(initial_dtr_count)
      replay_mon = replay_body["employees"].find { |e| e["employee_id"] == employee_a.id }["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(replay_mon["daily_time_record_id"]).to eq(first_mon_dtr_id)
      expect(replay_mon["revision"]).to eq(1)
      expect(replay_mon["replayed"]).to eq(true)

      manager_north.update!(name: "Marco North Updated")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(first_digest)
      expect(TenantScope.with_company(company.id) { DailyTimeRecord.native_clock.count }).to eq(initial_dtr_count)

      # Read-only GET after projection also matches the exact same manifest_digest with zero DB writes
      expect {
        get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      }.not_to change(DailyTimeRecord, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(first_digest)

      # Now revise Monday's shift via manager correction (8h -> 7.5h)
      get "/api/v1/admin/timekeeping_reviews/shifts/#{s_paid_breaks.id}", headers: staff_headers(manager_north)
      rev_info = response.parsed_body.dig("shift", "source_revision")
      post "/api/v1/admin/timekeeping_reviews/shifts/#{s_paid_breaks.id}/corrections",
        params: {
          corrected_clocked_in_at: "2026-12-07T08:00:00+10:00",
          corrected_clocked_out_at: "2026-12-07T15:30:00+10:00",
          corrected_paid_break_seconds: 2700,
          corrected_unpaid_break_seconds: 0,
          reason: "Corrected end time by 30 minutes",
          expected_correction_revision: rev_info["correction_revision"],
          expected_decision_number: rev_info["decision_number"],
          expected_revision_token: rev_info["revision_token"],
          action_key: "correct-mon-shift-1"
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)

      # Before re-approval: preview MUST NOT serve stale review evidence as fresh!
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      stale_mon = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(stale_mon["status"]).to eq("held_stale_review")
      expect(stale_mon["hold_reasons"]).to include("stale_review_evidence")

      # Re-approve the corrected Monday shift -> preview changes ONCE (rev 1 -> rev 2)
      approve_shift!(s_paid_breaks, actor: manager_north, action_key: "reapprove-mon-shift")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      revised_body = response.parsed_body
      revised_digest = revised_body.dig("manifest", "manifest_digest")
      expect(revised_digest).not_to eq(first_digest)

      revised_mon = revised_body["employees"].find { |e| e["employee_id"] == employee_a.id }["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(revised_mon["revision"]).to eq(2)
      expect(revised_mon["supersedes_id"]).to eq(first_mon_dtr_id)
      expect(revised_mon["worked_hours"]).to eq(7.5)
      expect(revised_mon["replayed"]).to eq(false)

      # Replay after revision produces the EXACT same rev 2 and manifest_digest!
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(revised_digest)
      replayed_rev2 = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(replayed_rev2["revision"]).to eq(2)
      expect(replayed_rev2["daily_time_record_id"]).to eq(revised_mon["daily_time_record_id"])
      expect(replayed_rev2["replayed"]).to eq(true)
    end
  end

  describe "Tenant scope, reviewer scope, switch off (J4), and zero mutation of payable paths" do
    it "leaves a withdrawn manual entry out of the worksheet (AP-6)" do
      kept = create_completed_shift!(subject: @subject_b, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(kept, actor: manager_south)
      manual = create_completed_shift!(subject: @subject_b, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "12:00:00"),
        entry_source: "manual_recovery")

      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_south)
      expect(response).to have_http_status(:ok)
      days = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == employee_b.id }.fetch("days")
      expect(days.map { |day| day["work_date"] }).to include("2026-12-08")

      TenantScope.with_company(company.id) { manual.update!(status: "withdrawn", withdrawn_at: Time.current) }

      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_south)
      expect(response).to have_http_status(:ok)
      ben = response.parsed_body.fetch("employees").find { |e| e["employee_id"] == employee_b.id }
      expect(ben.fetch("days").map { |day| day["work_date"] }).to eq([ "2026-12-07" ])
      expect(ben.dig("compensable_hours", "total_hours")).to eq(8.0)
    end

    it "enforces review group scoping, company tenant isolation, and demo-only switch gating" do
      s_south = create_completed_shift!(subject: @subject_b, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(s_south, actor: manager_south)

      # North manager cannot see South worker's hours
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["employees"].map { |e| e["employee_id"] }).not_to include(employee_b.id)

      # Unassigned manager gets 403
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(unassigned_manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      # Cross-org admin gets 403
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(cross_org_admin, target_company: company)
      expect(response).to have_http_status(:forbidden)
      # Refusals inherited from Admin::BaseController are never cacheable either (audit SF-6).
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      # Real (non-demo) company has switch off and returns 404
      real_period = TenantScope.with_company(home_company.id) do
        create(:pay_period, company: home_company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24), status: "draft")
      end
      get "/api/v1/admin/pay_periods/#{real_period.id}/native_hours_preview", headers: staff_headers(org_admin, target_company: home_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      # The dark-gate 404 is never cacheable either (audit SF-6).
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
    end

    it "preserves external, manual, OCR, and schedule workflows when timekeeping is switched off (J4) and blocks crafted payable writes" do
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: @activation.id, reason: "Testing switch-off J4")
      end

      # Preview returns 404 and pay period flag is false
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/pay_periods/#{pay_period.id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_period", "native_hours_preview_available")).to eq(false)

      # HoursSources::Configuration preserves manual/OCR/external keys and never exposes native_clock as a primary source
      config_payload = HoursSources::Configuration.new(company).payload
      expect(config_payload[:available_primary_keys]).not_to include("native_clock", "native_clock_preview")
      configured_keys = [ config_payload.dig(:primary, :key), *config_payload[:secondary].pluck(:key) ]
      expect(configured_keys).to include("manual", "timecard_ocr")

      TenantScope.with_company(home_company.id) do
        create(:time_tracking_source, company: home_company, source_type: "aire_services")
        external_config = HoursSources::Configuration.new(home_company.reload).payload
        expect(external_config[:available_primary_keys]).to include("connected_app")
      end

      # Manual payroll item creation works normally when switch is off, while crafted native_clock source is rejected
      TenantScope.with_company(company.id) do
        item = PayrollItem.create!(
          company: company,
          pay_period: pay_period,
          employee: employee_a,
          employment_type: "hourly",
          pay_rate: 20.00,
          hours_worked: 40,
          overtime_hours: 0,
          hours_source_key: "manual"
        )
        expect(item).to be_persisted

        # Crafted native_clock source on HoursSources::Write is rejected
        writer = HoursSources::Write.new(actor: manager_north)
        expect { writer.accept?(item, source: "native_clock") }.to raise_error(ArgumentError, /Preview-only native clock/)
        expect { writer.accept?(item, source: "native_clock_preview") }.to raise_error(ArgumentError, /Preview-only native clock/)

        # Crafted native_clock source on PayrollItem validation is rejected
        item.hours_source_key = "native_clock"
        expect(item).not_to be_valid
        expect(item.errors[:hours_source_key]).to be_present

        # Existing authoritative DailyTimeRecord (schedule/manual) coexists distinctly from native_clock
        auth_dtr = DailyTimeRecord.create!(
          company: company,
          employee: employee_a,
          work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6),
          scheduled_hours: 8,
          actual_worked_hours: 8,
          source: "manual",
          ledger_key: "authoritative"
        )
        expect(auth_dtr).to be_persisted
      end
    end

    it "keeps native_clock DailyTimeRecords distinct from manual EmployeeTimeRecordsController and DailyTimeRecordRevisionService" do
      s = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(s, actor: manager_north)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)

      native_dtr = TenantScope.with_company(company.id) { DailyTimeRecord.current.native_clock.find_by!(employee_id: employee_a.id, work_date: Date.new(2026, 12, 7)) }

      # Authoritative schedule/manual record on same employee + date coexists cleanly
      authoritative_id = TenantScope.with_company(company.id) do
        auth_dtr = DailyTimeRecord.create!(
          company: company,
          employee: employee_a,
          work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6),
          scheduled_hours: 8,
          actual_worked_hours: 8,
          source: "schedule",
          ledger_key: "authoritative"
        )
        expect(auth_dtr.id).not_to eq(native_dtr.id)

        # DailyTimeRecordRevisionService refuses native_clock records
        expect {
          DailyTimeRecordRevisionService.call!(record: native_dtr, attributes: { actual_worked_hours: 9, override_reason: "Attempted manual override" })
        }.to raise_error(DailyTimeRecordRevisionService::Error, /Native clock projections/)
        auth_dtr.id
      end

      # EmployeeTimeRecordsController excludes native_clock records
      get "/api/v1/admin/employees/#{employee_a.id}/time_records", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      returned_ids = response.parsed_body.fetch("data").map { |r| r["id"] }
      expect(returned_ids).to include(authoritative_id)
      expect(returned_ids).not_to include(native_dtr.id)
    end
  end

  describe "Two-review-group visibility, cross-day split pairs, lift, revocation, and historical replay (Finding 2)" do
    it "never leaks hidden cross-day split neighbors, preserves global DTR revision on lift, and suppresses on revocation/replay" do
      # Worker A has North assignment for Dec 7 20:00-23:00 (3h), then reassigned to South for Dec 8 02:00-07:00 (5h)
      # Together they form an overnight split-shift pair (11h span across Guam dates).
      TenantScope.with_company(company.id) do
        a1 = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: @subject_a.id, version: 1).first!
        a1.update!(status: "superseded", superseded_at: guam_ts("2026-12-08", "00:00:00"), superseded_by_user: org_admin)
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: @subject_a, employee: employee_a,
          review_group: @south_group, version: 2,
          assigned_at: guam_ts("2026-12-08", "00:00:00"),
          assigned_by_user: org_admin, status: "active"
        )
      end

      s_north = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-07", "20:00:00"), out_at: guam_ts("2026-12-07", "23:00:00"))
      s_south = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-08", "02:00:00"), out_at: guam_ts("2026-12-08", "07:00:00"))
      approve_shift!(s_north, actor: manager_north)
      approve_shift!(s_south, actor: manager_south)

      # 1. North-only manager projects Dec 7 -> must NOT leak s_south ID, overnight split, or Dec 8!
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      north_only_body = response.parsed_body

      ana_north = north_only_body["employees"].find { |e| e["employee_id"] == employee_a.id }
      expect(ana_north["days"].map { |d| d["work_date"] }).to eq([ "2026-12-07" ])
      dec7_north = ana_north["days"].first
      expect(dec7_north["status"]).to eq("approved_projected")
      expect(dec7_north["revision"]).to eq(1)
      expect(dec7_north.dig("split_shift", "detected")).to eq(false)
      expect(dec7_north.dig("split_shift", "overnight")).to eq(false)
      expect(dec7_north.dig("split_shift", "span_seconds")).to be_nil
      expect(dec7_north.dig("split_shift", "related_shift_ids")).to eq([])
      expect(dec7_north.fetch("contributing_shifts").pluck("shift_id")).to eq([ s_north.id ])
      # Workweek has an inaccessible shift on Dec 8 -> fails closed without leaking 5h
      expect(ana_north.dig("compensable_hours", "allocation_complete")).to eq(false)
      expect(ana_north.dig("pay_preview", "supported")).to eq(false)
      expect(ana_north.dig("pay_preview", "rate_profile_status")).to eq("incomplete_workweek_context")

      dec7_dtr_id = dec7_north["daily_time_record_id"]

      # 2. Lift manager_north to ALSO have South group -> Dec 7 MUST replay rev 1 (no revision alternation!)
      south_grant = TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(
          company: company, review_group: @south_group, user: manager_north,
          assigned_by_user: org_admin, assigned_at: Time.current, status: "active"
        )
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      both_body = response.parsed_body
      ana_both = both_body["employees"].find { |e| e["employee_id"] == employee_a.id }
      expect(ana_both["days"].map { |d| d["work_date"] }).to eq([ "2026-12-07", "2026-12-08" ])

      dec7_both = ana_both["days"].find { |d| d["work_date"] == "2026-12-07" }
      expect(dec7_both["daily_time_record_id"]).to eq(dec7_dtr_id)
      expect(dec7_both["revision"]).to eq(1)
      expect(dec7_both["replayed"]).to eq(true)
      expect(dec7_both.dig("split_shift", "detected")).to eq(true)
      expect(dec7_both.dig("split_shift", "overnight")).to eq(true)
      expect(dec7_both.dig("split_shift", "related_shift_ids")).to eq([ s_south.id ])
      expect(ana_both.dig("compensable_hours", "allocation_complete")).to eq(true)
      expect(ana_both.dig("compensable_hours", "total_hours")).to eq(8.0)
      expect(ana_both.dig("pay_preview", "supported")).to eq(true)

      # 3. Revoke South grant -> historical replay against stored DTRs STILL suppresses s_south & Dec 8!
      TenantScope.with_company(company.id) do
        south_grant.update!(status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id)
      end

      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      ana_revoked_south = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }
      expect(ana_revoked_south["days"].map { |d| d["work_date"] }).to eq([ "2026-12-07" ])
      expect(ana_revoked_south["days"].first.dig("split_shift", "related_shift_ids")).to eq([])
      expect(ana_revoked_south["days"].first.dig("split_shift", "detected")).to eq(false)
      expect(ana_revoked_south["days"].first.fetch("contributing_shifts").pluck("shift_id")).to eq([ s_north.id ])
      expect(ana_revoked_south.dig("compensable_hours", "allocation_complete")).to eq(false)

      # 4. Revoke North grant -> 403 Forbidden on both GET and POST
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.active.where(company_id: company.id, user_id: manager_north.id)
          .update_all(status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id)
      end

      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "Complete workweek OT context, fail-closed held/inaccessible earlier days, unconfirmed workweek, and manifest rate binding (Finding 3)" do
    it "binds approved boundary workweek revisions while keeping the display within the period" do
      TenantScope.with_company(company.id) do
        pay_period.update!(start_date: Date.new(2026, 12, 8))
      end
      boundary_shift = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00")
      )
      period_shift = create_completed_shift!(
        subject: @subject_a, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "16:00:00")
      )
      approve_shift!(boundary_shift)
      approve_shift!(period_shift)

      path = "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview"
      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      first = response.parsed_body
      first_manifest = first.fetch("manifest")
      expect(first_manifest.fetch("boundary_workweek_revisions")).to match([
        a_hash_including("work_date" => "2026-12-07", "revision" => 1, "daily_time_record_id" => be_a(Integer))
      ])
      expect(first.fetch("employees").first.fetch("days").pluck("work_date")).to eq([ "2026-12-08" ])

      approve_shift!(boundary_shift)
      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      refreshed_manifest = response.parsed_body.fetch("manifest")
      expect(refreshed_manifest.fetch("boundary_workweek_revisions").first.fetch("revision")).to eq(2)
      expect(refreshed_manifest.fetch("daily_time_record_revisions")).to eq(first_manifest.fetch("daily_time_record_revisions"))
      expect(refreshed_manifest.fetch("manifest_digest")).not_to eq(first_manifest.fetch("manifest_digest"))

      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(refreshed_manifest.fetch("manifest_digest"))

      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: employee_a, actor: org_admin, source: "admin",
          effective_on: Date.new(2026, 12, 8), pay_rate: 25, reason: "Effective rate changes after boundary day"
        ).call!
      end
      post path, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("employees").first.fetch("pay_preview")).to include(
        "supported" => false,
        "rate_profile_status" => "unsupported_mixed_rate",
        "estimated_gross_pay" => nil
      )
      expect(response.parsed_body.dig("manifest", "manifest_digest")).not_to eq(refreshed_manifest.fetch("manifest_digest"))
    end

    it "fails closed when an earlier held day pushes a later visible approved day over 40h" do
      # Mon-Thu: 36h unapproved (held) in the same workweek; Fri: 8h approved -> true total 44h (4h OT!)
      create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "17:00:00")) # 9h unreviewed
      create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "17:00:00")) # 9h unreviewed
      create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "17:00:00")) # 9h unreviewed
      create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-10", "08:00:00"), out_at: guam_ts("2026-12-10", "17:00:00")) # 9h unreviewed
      s_fri = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "16:00:00")) # 8h
      approve_shift!(s_fri, actor: manager_north)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }

      expect(ana.dig("compensable_hours", "allocation_complete")).to eq(false)
      expect(ana.dig("compensable_hours", "regular_hours")).to be_nil
      expect(ana.dig("compensable_hours", "overtime_hours")).to be_nil
      expect(ana.dig("compensable_hours", "total_hours")).to eq(8.0)
      expect(ana.dig("pay_preview", "supported")).to eq(false)
      expect(ana.dig("pay_preview", "rate_profile_status")).to eq("incomplete_workweek_context")
      expect(ana.dig("review_disposition", "all_days_approved")).to eq(false)
      expect(ana.dig("review_disposition", "workweek_allocation_complete")).to eq(false)
    end

    it "fails closed when an earlier inaccessible day pushes a later visible day over 40h without leaking hidden hours" do
      # Worker A works 36h in South group Mon-Thu (approved by manager_south), then 8h in North group on Fri (approved by manager_north)
      TenantScope.with_company(company.id) do
        a1 = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: @subject_a.id, version: 1).first!
        a1.update!(status: "superseded", superseded_at: guam_ts("2026-12-06", "00:00:00"), superseded_by_user: org_admin)
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: @subject_a, employee: employee_a,
          review_group: @south_group, version: 2,
          assigned_at: guam_ts("2026-12-06", "00:00:00"),
          superseded_at: guam_ts("2026-12-11", "00:00:00"),
          superseded_by_user: org_admin,
          assigned_by_user: org_admin, status: "superseded"
        )
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: @subject_a, employee: employee_a,
          review_group: @north_group, version: 3,
          assigned_at: guam_ts("2026-12-11", "00:00:00"),
          assigned_by_user: org_admin, status: "active"
        )
      end

      [ "2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10" ].each do |day_str|
        s = create_completed_shift!(subject: @subject_a, in_at: guam_ts(day_str, "08:00:00"), out_at: guam_ts(day_str, "17:00:00"))
        approve_shift!(s, actor: manager_south)
      end
      s_fri = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-11", "08:00:00"), out_at: guam_ts("2026-12-11", "16:00:00"))
      approve_shift!(s_fri, actor: manager_north)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      raw_body = response.body
      ana = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }

      # Must fail closed on OT split & pay preview, NEVER leak 36h / 129600s / 44h!
      expect(ana.dig("compensable_hours", "allocation_complete")).to eq(false)
      expect(ana.dig("compensable_hours", "regular_hours")).to be_nil
      expect(ana.dig("compensable_hours", "overtime_hours")).to be_nil
      expect(ana.dig("compensable_hours", "total_hours")).to eq(8.0)
      expect(ana.dig("pay_preview", "supported")).to eq(false)
      expect(ana.dig("pay_preview", "rate_profile_status")).to eq("incomplete_workweek_context")
      expect(ana["days"].map { |d| d["work_date"] }).to eq([ "2026-12-11" ])
      expect(raw_body).not_to include("129600")
      expect(raw_body).not_to include("36.0")
    end

    it "fails closed on unconfirmed CompanyWorkweek and binds manifest_digest to pay rate changes" do
      s = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(s, actor: manager_north)

      # Confirmed workweek at $20/hr
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      digest_at_20 = response.parsed_body.dig("manifest", "manifest_digest")
      expect(response.parsed_body["employees"].first.dig("pay_preview", "estimated_gross_pay")).to eq(160.0)

      # Change effective hourly pay rate ($20 -> $25) -> manifest_digest MUST change even though DailyTimeRecord is unchanged!
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(
          employee: employee_a,
          actor: org_admin,
          source: "admin",
          effective_on: Date.new(2026, 12, 1),
          pay_rate: 25.0,
          reason: "Preview manifest binding rate update"
        ).call!
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      digest_at_25 = response.parsed_body.dig("manifest", "manifest_digest")
      expect(digest_at_25).not_to eq(digest_at_20)
      expect(response.parsed_body["employees"].first.dig("pay_preview", "estimated_gross_pay")).to eq(200.0)

      # Unconfirmed workweek -> cannot advertise verified_single_rate
      TenantScope.with_company(company.id) do
        @workweek.update_columns(confirmation_status: "needs_confirmation")
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      ana = response.parsed_body["employees"].find { |e| e["employee_id"] == employee_a.id }
      expect(ana.dig("pay_preview", "supported")).to eq(false)
      expect(ana.dig("pay_preview", "rate_profile_status")).to eq("unconfirmed_workweek")
      expect(ana.dig("compensable_hours", "allocation_complete")).to eq(false)
    end
  end

  describe "View As denial and demo-only gate after switch cycling (Findings 1 & 4)" do
    it "denies View As sessions on both GET and POST and preserves gates after switch cycles" do
      s = create_completed_shift!(subject: @subject_a, in_at: guam_ts("2026-12-07", "08:00:00"), out_at: guam_ts("2026-12-07", "16:00:00"))
      approve_shift!(s, actor: manager_north)

      allow(Current).to receive(:view_as_grant).and_return(double("ViewAsGrant", present?: true, company_id: company.id))
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:forbidden)
      allow(Current).to receive(:view_as_grant).and_call_original

      # Project once before cycling the switch
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      initial_digest = response.parsed_body.dig("manifest", "manifest_digest")
      initial_day = response.parsed_body.dig("employees", 0, "days", 0)
      initial_record_id = initial_day.fetch("daily_time_record_id")
      expect(initial_day.fetch("revision")).to eq(1)

      # Cycle switch off -> on
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: @activation.id, reason: "Cycle test")
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: @activation.id)
      end

      # Authorized reviewer still works after switch cycle without rewriting unchanged revisions; unassigned manager still gets 403
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      cycled_day = response.parsed_body.dig("employees", 0, "days", 0)
      expect(cycled_day.fetch("daily_time_record_id")).to eq(initial_record_id)
      expect(cycled_day.fetch("revision")).to eq(1)
      expect(cycled_day.fetch("replayed")).to eq(true)
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(initial_digest)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(unassigned_manager)
      expect(response).to have_http_status(:forbidden)
    end

    it "supersedes a stale current native_clock row with a zero-hour revision when an overnight shift is shortened off that day" do
      first_date = "2026-12-07"
      next_date = "2026-12-08"
      overnight = create_completed_shift!(
        subject: @subject_a,
        in_at: guam_ts(first_date, "22:00:00"),
        out_at: guam_ts(next_date, "02:00:00")
      )
      approve_shift!(overnight, actor: manager_north)

      # Initial POST projects 2h onto 2026-12-07 and 2h onto 2026-12-08
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)

      day2_rev1 = TenantScope.with_company(company.id) do
        DailyTimeRecord.current.find_by!(
          company_id: company.id,
          employee_id: employee_a.id,
          work_date: Date.parse(next_date),
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
        )
      end
      expect(day2_rev1.revision).to eq(1)
      expect(day2_rev1.actual_worked_hours).to eq(2.0.to_d)

      # Shorten the shift to end at 23:59 on day 1 and re-approve
      shift_path = "/api/v1/admin/timekeeping_reviews/shifts/#{overnight.id}"
      get shift_path, headers: staff_headers(manager_north)
      revision = response.parsed_body.fetch("shift").fetch("source_revision")
      post "#{shift_path}/corrections", headers: staff_headers(manager_north), params: {
        corrected_clocked_in_at: overnight.clocked_in_at.iso8601(6),
        corrected_clocked_out_at: "#{first_date}T23:59:00+10:00",
        corrected_paid_break_seconds: 0,
        corrected_unpaid_break_seconds: 0,
        expected_correction_revision: revision.fetch("correction_revision"),
        expected_decision_number: revision.fetch("decision_number"),
        expected_revision_token: revision.fetch("revision_token"),
        action_key: "shorten-overnight-#{overnight.id}",
        reason: "Actual clock-out was 23:59 before midnight"
      }.to_json
      expect(response).to have_http_status(:created)

      # Unapproved correction MUST hold day 2 instead of clearing the approved 2h ledger row
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      unapproved_days = response.parsed_body.fetch("employees").first.fetch("days").index_by { |d| d.fetch("work_date") }
      expect(unapproved_days.fetch(next_date)).to include("status" => "held_stale_review")
      expect(unapproved_days.fetch(next_date).fetch("hold_reasons")).to include("stale_review_evidence")
      expect(TenantScope.with_company(company.id) { day2_rev1.reload.superseded_at }).to be_nil

      approve_shift!(overnight, actor: manager_north)

      # Unauthorized reviewer outside North group cannot clear or inspect the stale row
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_south)
      expect(response).to have_http_status(:ok)
      expect(TenantScope.with_company(company.id) { day2_rev1.reload.superseded_at }).to be_nil

      # Read-only GET reports pending zero-hour projection without mutating the ledger
      get "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      get_days = response.parsed_body.fetch("employees").first.fetch("days").index_by { |d| d.fetch("work_date") }
      expect(get_days.fetch(next_date)).to include("worked_hours" => 0.0, "needs_projection" => true, "status" => "approved_unprojected")
      expect(TenantScope.with_company(company.id) { day2_rev1.reload.superseded_at }).to be_nil

      # POST supersedes day 2 with a traceable 0h revision (rev 2)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      first_clear_digest = response.parsed_body.dig("manifest", "manifest_digest")
      post_days = response.parsed_body.fetch("employees").first.fetch("days").index_by { |d| d.fetch("work_date") }
      expect(post_days.fetch(next_date)).to include("worked_hours" => 0.0, "revision" => 2, "needs_projection" => false, "replayed" => false)

      day2_rev2 = TenantScope.with_company(company.id) do
        expect(day2_rev1.reload.superseded_at).to be_present
        DailyTimeRecord.current.find_by!(
          company_id: company.id,
          employee_id: employee_a.id,
          work_date: Date.parse(next_date),
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
        )
      end
      expect(day2_rev2.revision).to eq(2)
      expect(day2_rev2.supersedes_id).to eq(day2_rev1.id)
      expect(day2_rev2.actual_worked_hours).to eq(0.0.to_d)

      # Replay POST is idempotent with the exact same revision and manifest_digest
      post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      replay_days = response.parsed_body.fetch("employees").first.fetch("days").index_by { |d| d.fetch("work_date") }
      expect(replay_days.fetch(next_date)).to include(
        "daily_time_record_id" => day2_rev2.id,
        "revision" => 2,
        "needs_projection" => false,
        "replayed" => true
      )
      expect(response.parsed_body.dig("manifest", "manifest_digest")).to eq(first_clear_digest)
    end
  end
end

# #1335: pricing a same-day shift by category, the preview holds when a
# correction took unpaid time off as a total with no recorded meal interval,
# since the categories pay different rates and it's unknown which one lost it.
RSpec.describe Timekeeping::NativeHoursWorksheetPreview, "category rates after an aggregate unpaid correction" do
  let(:zone) { Time.find_zone!("Pacific/Guam") }
  let(:clock_in) { zone.local(2026, 12, 8, 6).utc }
  let(:work_date) { Date.new(2026, 12, 8) }
  let(:employee) { Employee.new(id: 5, first_name: "Kai", last_name: "Cruz") }
  let(:rates) do
    [ EmployeeWageRate.new(id: 1, label: "Admin Duties", rate: 10, is_primary: true),
      EmployeeWageRate.new(id: 2, label: "Flight Hours", rate: 30) ]
  end
  let(:entry) { { projection_evidence: { "contributing_shifts" => [ { "shift_id" => 1, "day_worked_seconds" => 27_000 } ] } } }

  # 6 AM - 2 PM: Admin Duties, then Flight Hours from 10 AM.
  def shift_with(correction:, breaks: [], switch_to: [ 20, "Flight Hours" ])
    shift = TimekeepingShift.new(id: 1, status: "completed", clocked_in_at: clock_in, clocked_out_at: clock_in + 8.hours,
      clock_in_work_date: work_date, clock_out_work_date: work_date, timezone: "Pacific/Guam",
      workweek_started_on: Date.new(2026, 12, 6), worked_seconds: 28_800, paid_break_seconds: 0, unpaid_break_seconds: 0)
    shift.association(:work_choice_record).target =
      TimekeepingWorkChoiceRecord.new(work_category_id: 10, work_category_name_snapshot: "Admin Duties")
    shift.association(:work_category_switches).target = [
      TimekeepingWorkCategorySwitch.new(sequence_number: 1, from_work_category_id: 10, to_work_category_id: switch_to.first,
        to_work_category_name: switch_to.last, switched_at: clock_in + 4.hours)
    ]
    shift.association(:breaks).target = breaks
    shift.association(:corrections).target = [ correction ]
    shift
  end

  def shares(shift)
    preview = described_class.new
    matcher = ->(category, list, employee_id:) { [ list.find { |rate| rate.label == category["name"] }, "earning_label" ] }
    allow(preview).to receive_messages(category_rate_matcher: matcher, shifts_for_rates: { 1 => shift },
      work_categories: { 10 => [ "Admin Duties", nil ], 20 => [ "Flight Hours", nil ], 30 => [ "Admin Duties", nil ] })
    preview.send(:category_rate_shares, company_id: 1, employee: employee, work_date: work_date, entry: entry, rates: rates,
      now: zone.local(2026, 12, 9, 9).utc)
  end

  let(:aggregate) do
    TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in, corrected_clocked_out_at: clock_in + 8.hours,
      corrected_worked_seconds: 27_000, corrected_unpaid_break_seconds: 1800)
  end

  it "holds instead of prorating the 30 minutes across both rates" do
    expect(shares(shift_with(correction: aggregate))[:problem]&.first).to eq("unplaced_unpaid_time")
  end

  it "prices a correction whose meal interval places the unpaid time" do
    meal = { "started_at" => (clock_in + 2.hours).iso8601, "ended_at" => (clock_in + 150.minutes).iso8601,
             "source_break_id" => 7, "relief_basis" => "reviewer_confirmed" }
    placed = TimekeepingShiftCorrection.new(revision_number: 1, corrected_clocked_in_at: clock_in,
      corrected_clocked_out_at: clock_in + 8.hours, corrected_worked_seconds: 27_000, corrected_unpaid_break_seconds: 1800,
      corrected_unpaid_meal_intervals: [ meal ])
    short = TimekeepingBreak.new(id: 7, status: "completed", break_type: "unpaid_meal", paid: false, fully_relieved: false,
      started_at: clock_in + 2.hours, ended_at: clock_in + 2.hours + 10.minutes, duration_seconds: 600)

    # The meal came off Admin Duties: 3h30m at $10 and 4h at $30.
    expect(shares(shift_with(correction: placed, breaks: [ short ]))).to eq(rates: [ [ 10.to_d, "Admin Duties", 1, 12_600 ], [ 30.to_d, "Flight Hours", 2, 14_400 ] ])
  end

  it "prices the aggregate when both categories pay the same rate" do
    shift = shift_with(correction: aggregate, switch_to: [ 30, "Admin Duties" ])
    expect(shares(shift)).to eq(rates: [ [ 10.to_d, "Admin Duties", 1, 27_000 ] ])
  end
end
