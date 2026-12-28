# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207150000_add_meal_intervals_to_shift_corrections")

# p1.08 B6 (spec 8.13, 11.3 PR B6): a manager corrects a long break by naming the real meal interval.
RSpec.describe "Timekeeping long-break corrections (p1.08 B6)", type: :request do
  include EmployeeLinkHelpers
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Long Break Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-long-break-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-long-break-demo" })
  end
  let(:home_company) { create(:company, organization: organization, name: "Home Live Co", payroll_environment: "live") }
  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_b6_org_admin")
  end
  let(:manager_north) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Marco North", clerk_id: "user_b6_mgr_north")
  end
  let(:employee_a) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly", pay_rate: 20.00)
  end
  let!(:pay_period) do
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24), status: "draft")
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

    TenantScope.with_company(company.id) do
      @activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      EmployeeWorkProfile.create!(
        company: company, employee: employee_a, effective_on: Date.new(2026, 1, 1), pay_basis: "hourly",
        overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current
      )
      north_group = TimekeepingReviewGroup.create!(company: company, name: "North Group", code: "NORTH", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: north_group, user: manager_north,
        assigned_by_user: org_admin, assigned_at: Time.current, status: "active")
      @subject_a = TimekeepingClockSubject.create!(company: company, employee: employee_a)
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: @subject_a, employee: employee_a, review_group: north_group, version: 1,
        assigned_at: guam_zone.local(2026, 12, 1, 0, 0), assigned_by_user: org_admin, status: "active"
      )
    end
  end

  def staff_headers(user)
    {
      "X-Company-Id" => company.id.to_s,
      "X-Organization-Id" => company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id))
  end

  def guam_ts(date_str, time_str)
    guam_zone.parse("#{date_str} #{time_str}").utc
  end

  def iso(date_str, time_str)
    guam_zone.parse("#{date_str} #{time_str}").iso8601(6)
  end

  # Before B3's M7, main's type check refuses long_break_review; drop it inside this example's
  # transaction (rolled back afterwards) so the same specs pass before and after M7 lands.
  def allow_long_break_review_type!
    connection = ActiveRecord::Base.connection
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conname = 'timekeeping_shift_exceptions_type_check'
        AND conrelid = 'timekeeping_shift_exceptions'::regclass
    SQL
    return if definition.nil? || definition.include?("long_break_review")

    connection.execute("ALTER TABLE timekeeping_shift_exceptions DROP CONSTRAINT timekeeping_shift_exceptions_type_check")
  end

  # Fits both main's constraints and M7's: a manual-recovery worker report naming its break.
  # work_date is the break's start date: main's meal-waiver unique index (replaced by M7b) would
  # otherwise refuse two reviews on one shift and date.
  def create_long_break_review!(shift:, brk:, worker_said_relieved: false)
    TenantScope.with_company(company.id) do
      allow_long_break_review_type!
      exception = TimekeepingShiftException.new(
        company: company, clock_subject: @subject_a, employee_id: employee_a.id, shift: shift,
        module_switch: @activation, actor_user: org_admin, exception_type: "long_break_review",
        authority_kind: "worker_report", capture_channel: "manual_recovery",
        work_date: brk.start_work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
        reason: "Break was longer than its limit", evidence_summary: "Long-break rule",
        recorded_at: brk.ended_at, client_action_key: "lbr-#{brk.id}-#{SecureRandom.hex(4)}",
        metadata: {
          "break_id" => brk.id, "open_seconds" => brk.duration_seconds, "threshold_seconds" => 5400,
          "worker_answer" => worker_said_relieved ? "none" : "still_on_break",
          "worker_said_relieved" => worker_said_relieved
        }
      )
      exception.save!(validate: false)
      exception
    end
  end

  def create_completed_shift!(in_at:, out_at:, breaks:)
    TenantScope.with_company(company.id) do
      in_date = PayrollBusinessClock.date_for(in_at)
      ww_start = in_date - (in_date.wday % 7).days
      durations = breaks.map { |b| TimekeepingBreak.actual_interval_seconds(b[:started_at], b[:ended_at]) }
      paid = breaks.zip(durations).select { |b, _| b[:paid] }.sum(&:last)
      unpaid = breaks.zip(durations).reject { |b, _| b[:paid] }.sum(&:last)
      shift = TimekeepingShift.create!(
        company: company, clock_subject: @subject_a, module_switch: @activation, status: "completed",
        entry_source: "manual_recovery", timezone: "Pacific/Guam", clocked_in_at: in_at, clocked_out_at: out_at,
        clock_in_work_date: in_date, clock_out_work_date: PayrollBusinessClock.date_for(out_at),
        workweek_started_on: ww_start, paid_break_seconds: paid, unpaid_break_seconds: unpaid,
        worked_seconds: TimekeepingShift.rounded_interval_seconds(in_at, out_at) - unpaid
      )
      rows = breaks.each_with_index.map do |b, idx|
        start_date = PayrollBusinessClock.date_for(b[:started_at])
        TimekeepingBreak.create!(
          company: company, clock_subject: @subject_a, employee_id: employee_a.id, shift: shift,
          module_switch: @activation, actor_user: org_admin, capture_channel: "manual_recovery",
          break_type: b[:break_type], status: "completed", paid: b[:paid],
          qualifying_unpaid_meal: b.fetch(:qualifying_unpaid_meal, false), fully_relieved: b[:fully_relieved],
          started_at: b[:started_at], ended_at: b[:ended_at], start_work_date: start_date,
          end_work_date: PayrollBusinessClock.date_for(b[:ended_at]),
          workweek_started_on: start_date - (start_date.wday % 7).days, timezone: "Pacific/Guam",
          start_action_key: "b6-brk-s-#{shift.id}-#{idx}", end_action_key: "b6-brk-e-#{shift.id}-#{idx}",
          minimum_unpaid_meal_seconds: b.fetch(:minimum, 1800), duration_seconds: durations[idx]
        )
      end
      [ shift, rows ]
    end
  end

  # Spec 8.13 worked example: Mon 9:30 PM to Tue 6:00 AM Guam, a 15-minute paid rest, and a meal
  # recorded 11:30 PM to 4:05 AM (16 500 s) that the long-break rule saved as paid.
  def create_overnight_example!(worker_said_relieved: false, minimum: 1800)
    shift, (rest, meal) = create_completed_shift!(
      in_at: guam_ts("2026-12-07", "21:30:00"), out_at: guam_ts("2026-12-08", "06:00:00"),
      breaks: [
        { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-07", "22:30:00"), ended_at: guam_ts("2026-12-07", "22:45:00") },
        { break_type: "unpaid_meal", paid: true, fully_relieved: nil, minimum: minimum,
          started_at: guam_ts("2026-12-07", "23:30:00"), ended_at: guam_ts("2026-12-08", "04:05:00") }
      ]
    )
    review = create_long_break_review!(shift: shift, brk: meal, worker_said_relieved: worker_said_relieved)
    { shift: shift, rest: rest, meal: meal, review: review }
  end

  # The worked example plus a second flagged break: a 45-minute rest Tue 4:30-5:15 AM (2 700 s, paid).
  # Recorded paid total 900 + 16 500 + 2 700 = 20 100.
  def create_two_break_example!
    shift, (rest, meal, long_rest) = create_completed_shift!(
      in_at: guam_ts("2026-12-07", "21:30:00"), out_at: guam_ts("2026-12-08", "06:00:00"),
      breaks: [
        { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-07", "22:30:00"), ended_at: guam_ts("2026-12-07", "22:45:00") },
        { break_type: "unpaid_meal", paid: true, fully_relieved: nil,
          started_at: guam_ts("2026-12-07", "23:30:00"), ended_at: guam_ts("2026-12-08", "04:05:00") },
        { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-08", "04:30:00"), ended_at: guam_ts("2026-12-08", "05:15:00") }
      ]
    )
    create_long_break_review!(shift: shift, brk: meal)
    create_long_break_review!(shift: shift, brk: long_rest)
    { shift: shift, rest: rest, meal: meal, long_rest: long_rest }
  end

  def connection
    ApplicationRecord.connection
  end

  def shift_detail(shift)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("shift")
  end

  def post_correction(shift, action_key:, clocked_in_at:, clocked_out_at:, revision: nil, **extra)
    revision ||= shift_detail(shift).fetch("source_revision")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/corrections",
      headers: staff_headers(manager_north),
      params: {
        action_key: action_key,
        corrected_clocked_in_at: clocked_in_at,
        corrected_clocked_out_at: clocked_out_at,
        reason: "Manager confirmed the real meal with the worker",
        expected_correction_revision: revision.fetch("correction_revision"),
        expected_decision_number: revision.fetch("decision_number"),
        expected_revision_token: revision.fetch("revision_token")
      }.merge(extra).to_json
    response.parsed_body
  end

  def approve_shift!(shift)
    revision = shift_detail(shift).fetch("source_revision")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/decisions",
      headers: staff_headers(manager_north),
      params: {
        review_status: "approved", reason: "Verified long-break correction",
        expected_correction_revision: revision["correction_revision"],
        expected_decision_number: revision["decision_number"],
        expected_revision_token: revision["revision_token"],
        action_key: "b6-approve-#{shift.id}-#{SecureRandom.hex(4)}"
      }.to_json
    expect(response).to have_http_status(:created), response.body
  end

  def projected_days
    post "/api/v1/admin/pay_periods/#{pay_period.id}/native_hours_preview", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("employees").find { |e| e["employee_id"] == employee_a.id }.fetch("days").index_by { |d| d["work_date"] }
  end

  def real_meal(meal, from: "2026-12-07 23:30:00", to: "2026-12-08 00:15:00", relief_basis: "confirmed_with_worker")
    {
      started_at: guam_zone.parse(from).iso8601(6),
      ended_at: guam_zone.parse(to).iso8601(6),
      source_break_id: meal.id,
      relief_basis: relief_basis
    }
  end

  def expect_worked_example_projection(days)
    monday = days.fetch("2026-12-07").fetch("break_summary")
    tuesday = days.fetch("2026-12-08").fetch("break_summary")
    expect(monday).to include(
      "paid_rest_seconds" => 900, "paid_meal_seconds" => 0, "paid_break_seconds" => 900,
      "qualifying_unpaid_meal_seconds" => 1800, "qualifying_unpaid_meal_count" => 1, "unpaid_break_seconds" => 1800
    )
    expect(tuesday).to include(
      "paid_rest_seconds" => 0, "paid_meal_seconds" => 0, "paid_break_seconds" => 0,
      "qualifying_unpaid_meal_seconds" => 900, "qualifying_unpaid_meal_count" => 1, "unpaid_break_seconds" => 900
    )
    expect(tuesday["paid_break_seconds"]).not_to be_nil
  end

  describe "the overnight worked example (spec 8.13)" do
    it "deducts the real meal on the right dates, drops the phantom paid break and keeps it through revision 2" do
      ex = create_overnight_example!
      shift, meal = ex.values_at(:shift, :meal)
      expect([ shift.paid_break_seconds, shift.unpaid_break_seconds, shift.worked_seconds ]).to eq([ 17_400, 0, 30_600 ])

      detail = shift_detail(shift)
      expect(detail.fetch("long_break_corrections")).to contain_exactly(
        include("source_break_id" => meal.id.to_s, "exception_ids" => [ ex[:review].id.to_s ],
          "duration_seconds" => 16_500, "worker_said_relieved" => false, "break_type" => "unpaid_meal")
      )

      body = post_correction(shift, action_key: "b6-overnight-r1",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(meal) ])
      expect(response).to have_http_status(:created), response.body

      correction = body.fetch("correction")
      expect(correction).to include(
        "corrected_paid_break_seconds" => 900, "corrected_unpaid_break_seconds" => 2700, "corrected_worked_seconds" => 27_900
      )
      stored_interval = {
        "started_at" => "2026-12-07T13:30:00Z", "ended_at" => "2026-12-07T14:15:00Z", "duration_seconds" => 2700,
        "source_break_id" => meal.id, "relief_basis" => "confirmed_with_worker"
      }
      expect(correction.fetch("unpaid_meal_intervals")).to eq([ stored_interval ])
      expect(correction.dig("metadata", "unpaid_meal_intervals_source")).to eq("request")
      expect(body.dig("shift", "effective", "unpaid_meal_intervals")).to eq([ stored_interval ])
      expect(body.dig("shift", "policy_summary", "qualifying_unpaid_meal_taken")).to be(true)
      expect(body.dig("shift", "policy_summary", "workday_worked_breakdown")).to eq("2026-12-07" => 7200, "2026-12-08" => 20_700)
      expect(body.dig("shift", "corrections").last.fetch("unpaid_meal_intervals")).to eq([ stored_interval ])
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftCorrection.find(correction["id"]).corrected_unpaid_meal_intervals).to eq([ stored_interval ])
      end

      approve_shift!(shift)
      days = projected_days
      expect_worked_example_projection(days)
      expect(days.dig("2026-12-07", "worked_seconds")).to eq(7200)
      expect(days.dig("2026-12-08", "worked_seconds")).to eq(20_700)
      expect(days.dig("2026-12-07", "contributing_shifts", 0, "unpaid_meal_intervals")).to eq([ stored_interval ])

      # Revision 2 fixes only the clock-out: the interval carries forward, no 422, same break projection.
      body = post_correction(shift, action_key: "b6-overnight-r2",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "05:30:00"))
      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("correction")).to include(
        "revision_number" => 2, "corrected_paid_break_seconds" => 900, "corrected_unpaid_break_seconds" => 2700,
        "corrected_worked_seconds" => 26_100, "unpaid_meal_intervals" => [ stored_interval ]
      )
      expect(body.dig("correction", "metadata", "unpaid_meal_intervals_source")).to eq("carried_forward")
      expect(body.dig("shift", "policy_summary", "qualifying_unpaid_meal_taken")).to be(true)
      approve_shift!(shift)
      expect_worked_example_projection(projected_days)

      # Moving the clock-out before the interval ends revalidates the carried interval.
      post_correction(shift, action_key: "b6-overnight-r3-bad",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "00:10:00"))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("meal_interval_outside_shift")

      # An explicit [] clears the intervals and falls back to the shift's recorded totals.
      body = post_correction(shift, action_key: "b6-overnight-r3-clear",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [])
      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("correction")).to include(
        "revision_number" => 3, "corrected_paid_break_seconds" => 17_400, "corrected_unpaid_break_seconds" => 0,
        "corrected_worked_seconds" => 30_600, "unpaid_meal_intervals" => []
      )
      expect(body.dig("correction", "metadata", "unpaid_meal_intervals_source")).to eq("cleared")
      expect(body.dig("shift", "effective", "unpaid_meal_intervals")).to eq([])
      expect(body.dig("shift", "policy_summary", "qualifying_unpaid_meal_taken")).to be(false)
    end

    it "still refuses an aggregate unpaid deduction without intervals on the same shift" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-aggregate",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        corrected_paid_break_seconds: 900, corrected_unpaid_break_seconds: 2700)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("ambiguous_cross_date_unpaid_break")
    end

    it "uses the source break minimum for corrections and the review payload" do
      ex = create_overnight_example!(minimum: 2700)
      shift, meal = ex.values_at(:shift, :meal)
      expect(shift_detail(shift).fetch("breaks").last["minimum_unpaid_meal_seconds"]).to eq(2700)
      times = { clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00") }
      post_correction(shift, action_key: "short-45", **times, unpaid_meal_intervals: [ real_meal(meal, to: "2026-12-08 00:14:59.9") ])
      expect(response.parsed_body["code"]).to eq("meal_interval_too_short")
      post_correction(shift, action_key: "exact-45", **times, unpaid_meal_intervals: [ real_meal(meal) ])
      expect(response).to have_http_status(:created)
    end

    it "refuses every interval the rule doesn't allow" do
      ex = create_overnight_example!
      shift, rest, meal = ex.values_at(:shift, :rest, :meal)
      revision = shift_detail(shift).fetch("source_revision")
      full_shift = { clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00") }

      cases = {
        "meal_interval_too_short" => [ full_shift, [ real_meal(meal, to: "2026-12-07 23:59:59.6") ] ],
        "meal_interval_outside_break" => [ full_shift, [ real_meal(meal, from: "2026-12-07 23:00:00", to: "2026-12-07 23:45:00") ] ],
        "meal_interval_outside_shift" => [
          full_shift.merge(clocked_out_at: iso("2026-12-08", "02:00:00")),
          [ real_meal(meal, from: "2026-12-08 02:30:00", to: "2026-12-08 03:15:00") ]
        ],
        "meal_interval_overlap" => [
          full_shift, [ real_meal(meal), real_meal(meal, from: "2026-12-08 00:00:00", to: "2026-12-08 00:45:00") ]
        ],
        "meal_interval_review_required" => [
          full_shift, [ real_meal(rest, from: "2026-12-07 22:30:00", to: "2026-12-07 22:45:00") ]
        ],
        "meal_interval_relief_basis_invalid" => [ full_shift, [ real_meal(meal, relief_basis: "worker_answer_at_kiosk") ] ],
        "invalid_meal_intervals" => [ full_shift, [ real_meal(meal, relief_basis: "manager_guess") ] ]
      }
      cases.each_with_index do |(code, (times, intervals)), index|
        post_correction(shift, action_key: "b6-refuse-#{index}", revision: revision, **times, unpaid_meal_intervals: intervals)
        expect(response).to have_http_status(:unprocessable_entity), "#{code}: #{response.body}"
        expect(response.parsed_body["code"]).to eq(code)
      end

      post_correction(shift, action_key: "b6-refuse-mismatch", revision: revision, **full_shift,
        unpaid_meal_intervals: [ real_meal(meal) ], corrected_unpaid_break_seconds: 1800)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("meal_intervals_total_mismatch")
      expect(response.parsed_body["expected_unpaid_break_seconds"]).to eq(2700)

      post_correction(shift, action_key: "b6-refuse-shape", revision: revision, **full_shift, unpaid_meal_intervals: { "a" => 1 })
      expect(response.parsed_body["code"]).to eq("invalid_meal_intervals")

      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftCorrection.where(shift_id: shift.id).count).to eq(0)
      end
    end

    it "accepts the matching sent unpaid total and an explicit paid total as sent" do
      ex = create_overnight_example!
      body = post_correction(ex[:shift], action_key: "b6-explicit",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal]) ], corrected_unpaid_break_seconds: 2700, corrected_paid_break_seconds: 600)
      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("correction")).to include("corrected_paid_break_seconds" => 600, "corrected_unpaid_break_seconds" => 2700)
    end

    it "puts the intervals in the request fingerprint: the same body replays, a different interval is a new revision" do
      ex = create_overnight_example!
      shift, meal = ex.values_at(:shift, :meal)
      revision = shift_detail(shift).fetch("source_revision")
      times = { clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00") }

      first = post_correction(shift, action_key: "b6-fp", revision: revision, **times, unpaid_meal_intervals: [ real_meal(meal) ])
      expect(response).to have_http_status(:created)
      replay = post_correction(shift, action_key: "b6-fp", revision: revision, **times, unpaid_meal_intervals: [ real_meal(meal) ])
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(replay.dig("correction", "id")).to eq(first.dig("correction", "id"))

      post_correction(shift, action_key: "b6-fp", revision: revision, **times,
        unpaid_meal_intervals: [ real_meal(meal, to: "2026-12-08 00:30:00") ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("action_key_conflict")

      second = post_correction(shift, action_key: "b6-fp-2", **times, unpaid_meal_intervals: [ real_meal(meal, to: "2026-12-08 00:30:00") ])
      expect(response).to have_http_status(:created), response.body
      expect(second.dig("correction", "revision_number")).to eq(2)
      expect(second.dig("correction", "corrected_unpaid_break_seconds")).to eq(3600)
      expect(second.dig("correction", "corrected_paid_break_seconds")).to eq(900)
      expect(second.dig("shift", "source_revision", "material_evidence_fingerprint"))
        .not_to eq(first.dig("shift", "source_revision", "material_evidence_fingerprint"))
    end

    it "stores whole-second durations equal to TimekeepingBreak.actual_interval_seconds for fractional times" do
      ex = create_overnight_example!
      from = "2026-12-07 23:30:00.250"
      to = "2026-12-08 00:15:00.900"
      body = post_correction(ex[:shift], action_key: "b6-fraction",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal], from: from, to: to) ])
      expect(response).to have_http_status(:created), response.body
      expected = TimekeepingBreak.actual_interval_seconds(guam_zone.parse(from), guam_zone.parse(to))
      expect(expected).to eq(2700)
      interval = body.dig("correction", "unpaid_meal_intervals", 0)
      expect(interval).to include("started_at" => "2026-12-07T13:30:00.250000Z", "ended_at" => "2026-12-07T14:15:00.900000Z",
        "duration_seconds" => expected)
      expect(body.dig("correction", "corrected_unpaid_break_seconds")).to eq(expected)
    end
  end

  describe "paid totals across revisions with two flagged breaks" do
    let(:times) { { clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00") } }

    def second_rest_meal(long_rest)
      real_meal(long_rest, from: "2026-12-08 04:30:00", to: "2026-12-08 05:00:00")
    end

    it "adds a second replaced break: [A] then [A, B]" do
      ex = create_two_break_example!
      expect(ex[:shift].paid_break_seconds).to eq(20_100)
      first = post_correction(ex[:shift], action_key: "b6-add-1", **times, unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(first.fetch("correction")).to include("corrected_paid_break_seconds" => 3600, "corrected_unpaid_break_seconds" => 2700)
      expect(first.dig("correction", "metadata", "paid_break_base_seconds")).to eq(20_100)

      second = post_correction(ex[:shift], action_key: "b6-add-2", **times,
        unpaid_meal_intervals: [ real_meal(ex[:meal]), second_rest_meal(ex[:long_rest]) ])
      expect(response).to have_http_status(:created), response.body
      expect(second.fetch("correction")).to include("corrected_paid_break_seconds" => 900, "corrected_unpaid_break_seconds" => 4500)
    end

    it "swaps the replaced break: [A] then [B] gives A back as a paid break" do
      ex = create_two_break_example!
      post_correction(ex[:shift], action_key: "b6-swap-1", **times, unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created), response.body

      swapped = post_correction(ex[:shift], action_key: "b6-swap-2", **times, unpaid_meal_intervals: [ second_rest_meal(ex[:long_rest]) ])
      expect(response).to have_http_status(:created), response.body
      # 20 100 recorded paid - 2 700 replaced rest = 17 400.
      expect(swapped.fetch("correction")).to include("corrected_paid_break_seconds" => 17_400, "corrected_unpaid_break_seconds" => 1800)
    end

    it "never adds back more than was deducted after a clamped paid total" do
      ex = create_two_break_example!
      post_correction(ex[:shift], action_key: "b6-clamp-1", **times, corrected_paid_break_seconds: 600, corrected_unpaid_break_seconds: 0)
      expect(response).to have_http_status(:created), response.body

      clamped = post_correction(ex[:shift], action_key: "b6-clamp-2", **times, unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created), response.body
      expect(clamped.fetch("correction")).to include("corrected_paid_break_seconds" => 0)
      expect(clamped.dig("correction", "metadata", "paid_break_base_seconds")).to eq(600)

      # The old relative formula gave 0 - 2 700 + 16 500 = 13 800 here: paid time the reviewer never allowed.
      swapped = post_correction(ex[:shift], action_key: "b6-clamp-3", **times, unpaid_meal_intervals: [ second_rest_meal(ex[:long_rest]) ])
      expect(response).to have_http_status(:created), response.body
      expect(swapped.fetch("correction")).to include("corrected_paid_break_seconds" => 0, "corrected_unpaid_break_seconds" => 1800)
    end
  end

  describe "fingerprints and evidence" do
    let(:service) { Timekeeping::ShiftReview.new }

    it "adds intervals to the material evidence only when present, so pre-M9 fingerprints still match" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-material",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created)

      TenantScope.with_company(company.id) do
        with_intervals = TimekeepingShiftCorrection.find_by!(shift_id: ex[:shift].id)
        moved = with_intervals.dup.tap do |c|
          c.id = with_intervals.id
          c.corrected_unpaid_meal_intervals = [ with_intervals.corrected_unpaid_meal_intervals.first.merge("ended_at" => "2026-12-07T14:30:00Z", "duration_seconds" => 3600) ]
        end
        cleared = with_intervals.dup.tap do |c|
          c.id = with_intervals.id
          c.corrected_unpaid_meal_intervals = []
        end
        fingerprint = lambda do |correction|
          service.send(:compute_material_evidence_fingerprint,
            shift: ex[:shift], latest_correction: correction, breaks: [ ex[:rest], ex[:meal] ], punches: [],
            recovery_events: [], applicable_exceptions: [], material_neighbors: [], policy_facts: {}, threshold_predicates: {})
        end
        expect(fingerprint.call(with_intervals)).not_to eq(fingerprint.call(moved))
        expect(fingerprint.call(with_intervals)).not_to eq(fingerprint.call(cleared))
        expect(service.send(:material_correction_evidence, cleared)).not_to have_key(:unpaid_meal_intervals)
        expect(service.send(:material_correction_evidence, with_intervals).fetch(:unpaid_meal_intervals))
          .to eq([ [ "2026-12-07T13:30:00.000000Z", "2026-12-07T14:15:00.000000Z", 2700, ex[:meal].id, "confirmed_with_worker" ] ])
      end
    end

    it "includes a neighbour's intervals in the material-neighbour evidence" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-neighbour",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created)
      neighbour, = create_completed_shift!(in_at: guam_ts("2026-12-08", "08:00:00"), out_at: guam_ts("2026-12-08", "12:00:00"), breaks: [])

      captured = nil
      allow(service).to receive(:compute_material_evidence_fingerprint).and_wrap_original do |original, **kwargs|
        captured = kwargs[:material_neighbors]
        original.call(**kwargs)
      end
      TenantScope.with_company(company.id) do
        service.material_snapshot_for_shift(company: company, shift: neighbour.reload, now: Time.current)
      end
      overnight_entry = captured.find { |entry| entry[:id] == ex[:shift].id }
      expect(overnight_entry.fetch(:unpaid_meal_intervals))
        .to eq([ [ "2026-12-07T13:30:00.000000Z", "2026-12-07T14:15:00.000000Z", 2700, ex[:meal].id, "confirmed_with_worker" ] ])
    end
  end

  describe "the same-day path" do
    it "uses the same correction and gives the same totals, with the kiosk answer as relief basis" do
      shift, (rest, meal) = create_completed_shift!(
        in_at: guam_ts("2026-12-09", "08:00:00"), out_at: guam_ts("2026-12-09", "17:00:00"),
        breaks: [
          { break_type: "paid_rest", paid: true, started_at: guam_ts("2026-12-09", "10:00:00"), ended_at: guam_ts("2026-12-09", "10:15:00") },
          { break_type: "unpaid_meal", paid: true, fully_relieved: nil,
            started_at: guam_ts("2026-12-09", "12:00:00"), ended_at: guam_ts("2026-12-09", "14:00:00") }
        ]
      )
      create_long_break_review!(shift: shift, brk: meal, worker_said_relieved: true)
      expect(shift_detail(shift).dig("long_break_corrections", 0, "worker_said_relieved")).to be(true)

      body = post_correction(shift, action_key: "b6-same-day",
        clocked_in_at: iso("2026-12-09", "08:00:00"), clocked_out_at: iso("2026-12-09", "17:00:00"),
        unpaid_meal_intervals: [
          real_meal(meal, from: "2026-12-09 12:00:00", to: "2026-12-09 12:45:00", relief_basis: "worker_answer_at_kiosk")
        ])
      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("correction")).to include(
        "corrected_paid_break_seconds" => 900, "corrected_unpaid_break_seconds" => 2700, "corrected_worked_seconds" => 29_700
      )
      expect(body.dig("shift", "policy_summary", "qualifying_unpaid_meal_taken")).to be(true)
      expect(rest.duration_seconds).to eq(900)

      approve_shift!(shift)
      day = projected_days.fetch("2026-12-09")
      expect(day.fetch("break_summary")).to include(
        "paid_rest_seconds" => 900, "paid_meal_seconds" => 0, "paid_break_seconds" => 900,
        "qualifying_unpaid_meal_seconds" => 2700, "qualifying_unpaid_meal_count" => 1, "unpaid_break_seconds" => 2700
      )
      expect(day["worked_seconds"]).to eq(29_700)
    end
  end

  describe "M9 on a real database" do
    let(:migration) { AddMealIntervalsToShiftCorrections.new }

    it "refuses a non-array value" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-m9-check",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"))
      expect(response).to have_http_status(:created)
      TenantScope.with_company(company.id) do
        source = TimekeepingShiftCorrection.find_by!(shift_id: ex[:shift].id)
        copy = source.dup.tap do |c|
          c.revision_number = 2
          c.supersedes_correction = source
          c.action_key = "b6-m9-object"
          c.corrected_unpaid_meal_intervals = { "started_at" => "x" }
        end
        expect do
          ApplicationRecord.transaction(requires_new: true) { copy.save!(validate: false) }
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_shift_corrections_meal_intervals_check/)
      end
    end

    it "refuses to roll back while a correction keeps meal intervals, with RLS forced and no company scope" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-m9-retained",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created)

      ApplicationRecord.with_connection do |connection|
        expect do
          ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
        end.to raise_error(ActiveRecord::IrreversibleMigration, /unpaid meal intervals must be retained/)
        expect(connection.column_exists?(:timekeeping_shift_corrections, :corrected_unpaid_meal_intervals)).to be(true)
      end
    end

    # Not :rls: like the kiosk rollback spec, this tests PostgreSQL's own policies, not the app's query guard.
    it "fails closed under forced RLS: the runtime role can't see the row and can't roll back" do
      ex = create_overnight_example!
      post_correction(ex[:shift], action_key: "b6-m9-runtime",
        clocked_in_at: iso("2026-12-07", "21:30:00"), clocked_out_at: iso("2026-12-08", "06:00:00"),
        unpaid_meal_intervals: [ real_meal(ex[:meal]) ])
      expect(response).to have_http_status(:created)

      enforce_as_runtime_role!
      retained_sql = "SELECT EXISTS (SELECT 1 FROM timekeeping_shift_corrections WHERE corrected_unpaid_meal_intervals <> '[]'::jsonb)"
      # The runtime role sees the row only inside its company; with no company it's refused outright.
      TenantScope.with_company(company.id) { expect(connection.select_value(retained_sql)).to be(true) }
      expect do
        ApplicationRecord.transaction(requires_new: true) { connection.select_value(retained_sql) }
      end.to raise_error(ActiveRecord::StatementInvalid, /RLS context missing/)
      # down under a role without BYPASSRLS errors instead of reading past the policy, so it can't drop the column.
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security|RLS context missing/)

      connection.execute("RESET ROLE")
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /unpaid meal intervals must be retained/)
      expect(connection.column_exists?(:timekeeping_shift_corrections, :corrected_unpaid_meal_intervals)).to be(true)
    end
  end
  describe "a lunch left open when the shift closes itself (piece 1b)" do
    def open_shift_on_lunch!(in_at:, lunch_at:)
      TenantScope.with_company(company.id) do
        work_date = PayrollBusinessClock.date_for(in_at)
        shift = TimekeepingShift.create!(
          company: company, clock_subject: @subject_a, module_switch: @activation, status: "on_break", timezone: "Pacific/Guam",
          clocked_in_at: in_at, clock_in_work_date: work_date, workweek_started_on: work_date - work_date.wday
        )
        TimekeepingBreak.create!(
          company: company, clock_subject: @subject_a, employee: employee_a, shift: shift, module_switch: @activation,
          actor_user: org_admin, break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "active",
          started_at: lunch_at, start_work_date: work_date, workweek_started_on: work_date - work_date.wday,
          timezone: "Pacific/Guam", start_action_key: "auto-lunch-#{SecureRandom.hex(4)}", minimum_unpaid_meal_seconds: 0
        )
        shift
      end
    end

    it "flags the lunch for review with nobody on record, and once settled and approved the lunch leaves the payroll hours" do
      shift = open_shift_on_lunch!(in_at: guam_ts("2026-12-18", "06:00:00"), lunch_at: guam_ts("2026-12-18", "12:00:00"))
      Timekeeping::StuckShifts.new.close_overdue!(company: company, shift_id: shift.id)

      lunch = TenantScope.with_company(company.id) do
        shift.reload
        expect(shift.clocked_out_at).to eq(guam_ts("2026-12-18", "18:00:00"))
        brk = shift.breaks.sole
        # Six hours is past the 90-minute limit: saved paid until a reviewer settles it.
        expect(brk).to have_attributes(paid: true, fully_relieved: nil, duration_seconds: 6 * 3600, end_capture_channel: nil)
        review = shift.shift_exceptions.sole
        expect(review).to have_attributes(exception_type: "long_break_review", capture_channel: "system", actor_user_id: nil,
          employee_account_link_id: nil, employee_id: employee_a.id, actor_label: "System")
        expect(review.metadata).to include("break_id" => brk.id.to_s, "threshold_seconds" => 90 * 60)
        brk
      end

      detail = shift_detail(shift)
      expect(detail.fetch("has_exceptions")).to be(true)
      expect(detail.fetch("exceptions").map { |exc| exc.values_at("exception_type", "actor_label") }).to eq([ [ "long_break_review", "System" ] ])
      expect(detail.fetch("long_break_corrections").pluck("source_break_id")).to eq([ lunch.id.to_s ])

      # The reviewer puts the real 30-minute lunch inside the long break and the real clock-out time.
      body = post_correction(shift, action_key: "auto-close-settle", clocked_in_at: iso("2026-12-18", "06:00:00"),
        clocked_out_at: iso("2026-12-18", "17:00:00"),
        unpaid_meal_intervals: [ real_meal(lunch, from: "2026-12-18 12:00:00", to: "2026-12-18 12:30:00") ])
      expect(response).to have_http_status(:created), response.body
      expect(body.dig("correction", "corrected_worked_seconds")).to eq((10 * 3600) + 1800)
      approve_shift!(shift)

      day = projected_days.fetch("2026-12-18")
      expect(day["worked_seconds"]).to eq((10 * 3600) + 1800)
      expect(day.fetch("break_summary")).to include("unpaid_break_seconds" => 1800, "paid_break_seconds" => 0)
    end

    it "leaves shifts closed automatically before this change as they were" do
      shift, = create_completed_shift!(in_at: guam_ts("2026-12-17", "06:00:00"), out_at: guam_ts("2026-12-17", "18:00:00"),
        breaks: [ { break_type: "unpaid_meal", paid: true, started_at: guam_ts("2026-12-17", "12:00:00"), ended_at: guam_ts("2026-12-17", "18:00:00"), minimum: 0 } ])
      expect(Timekeeping::StuckShifts.new.close_overdue!(company: company, shift_id: shift.id)).to be_nil
      TenantScope.with_company(company.id) do
        expect(shift.reload.shift_exceptions).to be_empty
        expect(shift.breaks.sole).to have_attributes(paid: true)
      end
    end
  end
end
