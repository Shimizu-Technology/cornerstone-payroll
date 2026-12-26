# frozen_string_literal: true

require "rails_helper"

# W-B1: the no-question lunch default on the phone clock, the worker's
# append-only "I worked during lunch" report and the supervisor's
# "Mark lunch paid (worked)" correction.
RSpec.describe "Lunch policy default, worked-lunch reports and mark lunch paid", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Lunch Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-lunch-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-lunch-demo" })
  end
  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_lunch_org_admin")
  end
  let(:reviewer) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Marco Reviewer", clerk_id: "user_lunch_reviewer")
  end
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.lunch@demo-clock.example", clerk_id: "user_lunch_worker")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.lunch@demo-clock.example"
    travel_to(guam.local(2026, 12, 7, 7))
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

    in_company do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Sunday Guam workweek")
      EmployeeWorkProfile.create!(company: company, employee: employee, effective_on: Date.new(2026, 1, 1), pay_basis: "hourly",
        overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current)
    end

    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Lunch Group", code: "LUNCH" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created), response.body
    group_id = response.parsed_body.dig("review_group", "id")
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}", params: { review_group_id: group_id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers", params: { user_id: reviewer.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created), response.body
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def staff_headers(user)
    { "X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id))
  end

  def worker_headers
    bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def at(local, &block)
    travel_to(guam.parse(local), &block)
  end

  def clock(path, local, **body)
    at(local) { post "/api/v1/employee/clock/#{path}", params: { action_key: "k-#{SecureRandom.hex(5)}" }.merge(body).to_json, headers: worker_headers }
    response
  end

  # A phone shift with one lunch; returns [shift_id, break_id].
  def shift_with_lunch!(day: "2026-12-07", in_at: "08:00", lunch: %w[12:00 12:45], out_at: "17:00", out_day: day,
                        lunch_end_day: day, relief: :unasked)
    expect(clock("in", "#{day} #{in_at}")).to have_http_status(:created), response.body
    shift_id = response.parsed_body.dig("shift", "id")
    expect(clock("breaks/start", "#{day} #{lunch[0]}", break_type: "unpaid_meal")).to have_http_status(:created), response.body
    break_id = response.parsed_body.dig("break", "id")
    body = relief == :unasked ? {} : { fully_relieved: relief }
    expect(clock("breaks/end", "#{lunch_end_day} #{lunch[1]}", **body)).to have_http_status(:ok), response.body
    expect(clock("out", "#{out_day} #{out_at}")).to have_http_status(:ok), response.body if out_at
    [ shift_id, break_id ]
  end

  def break_row(id)
    in_company { TimekeepingBreak.find(id) }
  end

  def review_state(shift_id, local: "2026-12-08 09:00")
    at(local) do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["shift"]
    end
  end

  def approve!(shift_id)
    source = review_state(shift_id)["source_revision"]
    at("2026-12-08 09:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
        params: { action_key: "ok-#{SecureRandom.hex(4)}", review_status: "approved", reason: "Hours checked",
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
      expect(response).to have_http_status(:created), response.body
    end
  end

  def report!(break_id, key: "report-#{SecureRandom.hex(4)}", local: "2026-12-07 17:05", note: nil)
    at(local) do
      post "/api/v1/employee/clock/breaks/worked_lunch_reports", params: { action_key: key, break_id: break_id, note: note }.compact.to_json,
        headers: worker_headers
    end
    response
  end

  def mark_paid!(shift_id, break_id, local: "2026-12-08 09:30")
    source = review_state(shift_id, local: local)["source_revision"]
    at(local) do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/lunch_paid",
        params: { action_key: "paid-#{SecureRandom.hex(4)}", break_id: break_id,
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
    end
    response
  end

  def decisions_count(shift_id)
    in_company { TimekeepingShiftReviewDecision.where(shift_id: shift_id).count }
  end

  # A phone shift with two 30-minute lunches; returns [shift_id, [first_break_id, second_break_id]].
  def shift_with_two_lunches!(day: "2026-12-07")
    expect(clock("in", "#{day} 08:00")).to have_http_status(:created), response.body
    shift_id = response.parsed_body.dig("shift", "id")
    lunches = [ %w[11:00 11:30], %w[14:00 14:30] ].map do |start, finish|
      expect(clock("breaks/start", "#{day} #{start}", break_type: "unpaid_meal")).to have_http_status(:created), response.body
      break_id = response.parsed_body.dig("break", "id")
      expect(clock("breaks/end", "#{day} #{finish}")).to have_http_status(:ok), response.body
      break_id
    end
    expect(clock("out", "#{day} 17:00")).to have_http_status(:ok), response.body
    [ shift_id, lunches ]
  end

  def correct!(shift_id, in_at:, out_at:, unpaid:, local: "2026-12-08 09:00")
    source = review_state(shift_id, local: local)["source_revision"]
    at(local) do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
        params: { action_key: "fix-#{SecureRandom.hex(4)}", corrected_clocked_in_at: guam.parse(in_at).iso8601,
          corrected_clocked_out_at: guam.parse(out_at).iso8601, corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: unpaid, reason: "Break totals checked",
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "the no-question default" do
    it "shows lunch only with the question off, and saves a lunch over the minimum unpaid by company policy" do
      at("2026-12-07 07:30") { get "/api/v1/employee/clock", headers: worker_headers }
      expect(response.parsed_body).to include("break_types" => %w[unpaid_meal], "meal_relief_question" => false)
      expect(response.parsed_body["break_options"].map { |option| option.values_at("id", "name", "paid") })
        .to eq([ [ "built_in:unpaid_meal", "Lunch", false ] ])

      _, lunch = shift_with_lunch!
      expect(break_row(lunch)).to have_attributes(paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
        meal_relief_source: "company_policy")
      expect(clock("in", "2026-12-07 17:30")).to have_http_status(:created)
      expect(clock("breaks/start", "2026-12-07 17:40", break_type: "paid_rest").parsed_body["code"]).to eq("break_type_not_allowed")
      expect(clock("out", "2026-12-07 17:50")).to have_http_status(:ok)

      at("2026-12-07 17:01") { get "/api/v1/employee/clock", headers: worker_headers }
      expect(response.parsed_body["reportable_lunches"].map { |row| row["break_id"] }).to eq([ lunch.to_s ])
    end

    it "makes a short lunch unpaid at any length and keeps an explicit 'I did work' answer" do
      _, short = shift_with_lunch!(lunch: %w[12:00 12:20])
      expect(break_row(short)).to have_attributes(paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
        minimum_unpaid_meal_seconds: 0, meal_relief_source: "company_policy")
      _, minute = shift_with_lunch!(day: "2026-12-08", lunch: %w[12:00 12:01])
      expect(break_row(minute)).to have_attributes(paid: false, duration_seconds: 60, meal_relief_source: "company_policy")

      _, worked = shift_with_lunch!(day: "2026-12-09", lunch: %w[12:00 12:20], relief: false)
      expect(break_row(worked)).to have_attributes(paid: true, fully_relieved: false)
      expect(break_row(worked).meal_relief_source).to be_nil
    end

    it "keeps the 30-minute rule for a lunch started before the change and ended after it" do
      expect(clock("in", "2026-12-07 08:00")).to have_http_status(:created)
      # The code before Dec 26, 2026 recorded a 30-minute minimum at break start.
      stub_const("TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS", 1800)
      old = clock("breaks/start", "2026-12-07 12:00", break_type: "unpaid_meal").parsed_body.dig("break", "id")
      expect(break_row(old).minimum_unpaid_meal_seconds).to eq(1800)
      stub_const("TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS", 0)
      expect(clock("breaks/end", "2026-12-07 12:20")).to have_http_status(:ok), response.body
      expect(break_row(old)).to have_attributes(paid: true, qualifying_unpaid_meal: false, fully_relieved: nil, meal_relief_source: nil)
      expect(clock("out", "2026-12-07 17:00")).to have_http_status(:ok)
    end

    it "pays a lunch with no answer when the company turns the question on" do
      in_company { TimekeepingPolicySetting.create!(company: company, meal_relief_question: true) }
      at("2026-12-07 07:30") { get "/api/v1/employee/clock", headers: worker_headers }
      expect(response.parsed_body).to include("meal_relief_question" => true)
      _, lunch = shift_with_lunch!
      expect(break_row(lunch)).to have_attributes(paid: true, fully_relieved: nil)
      _, relieved = shift_with_lunch!(day: "2026-12-08", relief: true)
      expect(break_row(relieved)).to have_attributes(paid: false, fully_relieved: true)
      expect(break_row(relieved).meal_relief_source).to be_nil
    end

    it "applies on every phone path: clock-out from lunch, outage recovery and missed clock-out recovery" do
      expect(clock("in", "2026-12-07 08:00")).to have_http_status(:created)
      lunch = clock("breaks/start", "2026-12-07 12:00", break_type: "unpaid_meal").parsed_body.dig("break", "id")
      expect(clock("out", "2026-12-07 12:40", end_active_break: true, break_id: lunch)).to have_http_status(:ok), response.body
      expect(break_row(lunch)).to have_attributes(paid: false, meal_relief_source: "company_policy")

      at("2026-12-09 09:00") do
        post "/api/v1/employee/clock/recoveries", params: {
          action_key: "outage-lunch", recovery_kind: "outage_shift", recovery_source: "outage", reason: "Network outage",
          clocked_in_at: "2026-12-08T08:00:00+10:00", clocked_out_at: "2026-12-08T16:00:00+10:00",
          breaks: [ { break_type: "unpaid_meal", started_at: "2026-12-08T12:00:00+10:00", ended_at: "2026-12-08T12:30:00+10:00" },
                    { break_type: "unpaid_meal", started_at: "2026-12-08T14:00:00+10:00", ended_at: "2026-12-08T14:20:00+10:00" } ]
        }.to_json, headers: worker_headers
      end
      expect(response).to have_http_status(:created), response.body
      recovered = in_company { TimekeepingBreak.where(start_work_date: Date.new(2026, 12, 8)).order(:started_at).to_a }
      expect(recovered.map { |brk| [ brk.paid, brk.meal_relief_source, brk.minimum_unpaid_meal_seconds ] })
        .to eq([ [ false, "company_policy", 0 ], [ false, "company_policy", 0 ] ])

      expect(clock("in", "2026-12-09 10:00")).to have_http_status(:created)
      shift_id = response.parsed_body.dig("shift", "id")
      open_lunch = clock("breaks/start", "2026-12-09 13:00", break_type: "unpaid_meal").parsed_body.dig("break", "id")
      at("2026-12-10 08:00") do
        post "/api/v1/employee/clock/recoveries", params: {
          action_key: "missed-out-lunch", recovery_kind: "missed_clock_out", recovery_source: "missed_punch", shift_id: shift_id,
          clocked_out_at: "2026-12-09T17:00:00+10:00", reason: "Forgot to clock out", active_break_id: open_lunch,
          active_break_ended_at: "2026-12-09T13:45:00+10:00"
        }.to_json, headers: worker_headers
      end
      expect(response).to have_http_status(:ok), response.body
      expect(break_row(open_lunch)).to have_attributes(paid: false, meal_relief_source: "company_policy")
    end

    it "applies to staff-assisted lunches, live and recorded, and keeps a staff 'not relieved' answer" do
      expect(clock("in", "2026-12-07 08:00")).to have_http_status(:created)
      shift_id = response.parsed_body.dig("shift", "id")
      staff_post = lambda do |path, body, local|
        at(local) { post "/api/v1/admin/timekeeping_team/#{path}", params: body.to_json, headers: staff_headers(reviewer) }
        response
      end
      expect(staff_post.call("staff_assisted_break_starts", { employee_id: employee.id, shift_id: shift_id, action_key: "s-l1",
        break_type: "unpaid_meal", started_at: "2026-12-07T12:00:00+10:00", reason: "Lunch" }, "2026-12-07 12:01"))
        .to have_http_status(:created), response.body
      ended = staff_post.call("staff_assisted_break_ends", { employee_id: employee.id, shift_id: shift_id, action_key: "s-l1-end",
        ended_at: "2026-12-07T12:40:00+10:00", reason: "Back" }, "2026-12-07 12:41")
      expect(ended).to have_http_status(:ok), response.body
      expect(break_row(ended.parsed_body.dig("break", "id"))).to have_attributes(paid: false, meal_relief_source: "company_policy")
      expect(clock("out", "2026-12-07 17:00")).to have_http_status(:ok)

      recorded = staff_post.call("staff_assisted_entries", {
        employee_id: employee.id, action_key: "s-entry", reason: "Timesheet", recovery_source: "missed_punch",
        clocked_in_at: "2026-12-08T08:00:00+10:00", clocked_out_at: "2026-12-08T16:00:00+10:00",
        breaks: [ { break_type: "unpaid_meal", started_at: "2026-12-08T12:00:00+10:00", ended_at: "2026-12-08T12:30:00+10:00" },
                  { break_type: "unpaid_meal", started_at: "2026-12-08T14:00:00+10:00", ended_at: "2026-12-08T14:30:00+10:00",
                    fully_relieved: false } ]
      }, "2026-12-09 09:00")
      expect(recorded).to have_http_status(:created), response.body
      rows = in_company { TimekeepingBreak.where(start_work_date: Date.new(2026, 12, 8)).order(:started_at).to_a }
      expect(rows.map { |brk| [ brk.paid, brk.meal_relief_source ] }).to eq([ [ false, "company_policy" ], [ true, nil ] ])
    end

    it "sends a long lunch to review without inventing the worker's answer" do
      _, lunch = shift_with_lunch!(lunch: %w[12:00 13:45])
      expect(break_row(lunch)).to have_attributes(paid: true, fully_relieved: nil)
      review = in_company { TimekeepingShiftException.find_by!(exception_type: "long_break_review") }
      expect(review.metadata).to include("break_id" => lunch.to_s)
      expect(review.metadata["worker_said_relieved"]).to be_nil
    end

    it "starts a company break type by id and snapshots its name" do
      in_company do
        Timekeeping::BreakTypes.save!(company: company, expected_version: 1, authorize: ->(_locked) { org_admin }, break_types: [
          { name: "Dinner", kind: "unpaid_meal", expected_minutes: 45 }
        ])
      end
      type = in_company { TimekeepingBreakType.find_by!(company_id: company.id, name: "Dinner") }
      expect(clock("in", "2026-12-07 08:00")).to have_http_status(:created)
      expect(clock("breaks/start", "2026-12-07 12:00", company_break_type_id: "999999").parsed_body["code"]).to eq("break_type_not_allowed")
      expect(clock("breaks/start", "2026-12-07 12:00", company_break_type_id: type.id.to_s, break_type: "paid_rest")
        .parsed_body["code"]).to eq("break_type_mismatch")
      expect(clock("breaks/start", "2026-12-07 12:00", company_break_type_id: type.id.to_s)).to have_http_status(:created)
      expect(response.parsed_body["break"]).to include("break_type" => "unpaid_meal", "break_type_label" => "Dinner",
        "company_break_type_id" => type.id.to_s, "minimum_unpaid_meal_seconds" => 0)
      # Today's Who's working names the break the way the worker's phone does (WG-Fix-2).
      at("2026-12-07 12:05") { get "/api/v1/admin/timekeeping_today/whos_working", headers: staff_headers(reviewer) }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["working"].sole).to include("break_type" => "unpaid_meal", "break_type_label" => "Dinner")
      expect(clock("breaks/end", "2026-12-07 12:40")).to have_http_status(:ok)
      expect(response.parsed_body["break"]).to include("paid" => false, "qualifying_unpaid_meal" => true)
    end
  end

  describe "the worker's 'I worked during lunch' report" do
    it "is append-only: it never changes the break or writes a decision, and takes back an earlier approval" do
      shift, lunch = shift_with_lunch!
      approve!(shift)
      expect(review_state(shift)["current_review_status"]).to eq("approved")
      before_break = break_row(lunch).attributes
      decisions = decisions_count(shift)

      expect(report!(lunch, key: "worked-1", note: "Covered the front desk")).to have_http_status(:created), response.body
      expect(response.parsed_body["lunch_report"]).to include("break_id" => lunch.to_s, "status" => "waiting_for_manager",
        "capture_channel" => "phone")
      expect(break_row(lunch).attributes).to eq(before_break)
      expect(decisions_count(shift)).to eq(decisions)
      exception = in_company { TimekeepingShiftException.find_by!(exception_type: "meal_interruption_report") }
      expect(exception).to have_attributes(authority_kind: "worker_report", shift_id: shift.to_i)
      expect(exception.evidence_summary).to include("Covered the front desk")
      expect(AuditLog.where(company_id: company.id, action: "timekeeping_shift#worked_during_lunch_reported").count).to eq(1)

      state = review_state(shift)
      expect(state["current_review_status"]).to eq("pending")
      source = state["lunch_paid_sources"].sole
      expect(source).to include("break_id" => lunch.to_s, "marked_paid" => false, "meal_relief_source" => "company_policy")
      expect(source.dig("worker_report", "status")).to eq("waiting")

      expect(report!(lunch, key: "worked-1", note: "Covered the front desk")).to have_http_status(:ok)
      expect(report!(lunch, key: "worked-2")).to have_http_status(:ok)
      expect(response.parsed_body.dig("lunch_report", "id")).to eq(exception.id.to_s)
      expect(in_company { TimekeepingShiftException.where(exception_type: "meal_interruption_report").count }).to eq(1)
      expect(break_row(lunch).attributes).to eq(before_break)
      expect(decisions_count(shift)).to eq(decisions)

      at("2026-12-07 17:10") { get "/api/v1/employee/clock", headers: worker_headers }
      expect(response.parsed_body["reportable_lunches"]).to eq([])
    end

    it "refuses a paid lunch, a rest break and a used action key" do
      _, short = shift_with_lunch!(lunch: %w[12:00 12:20], relief: false)
      expect(report!(short).parsed_body["code"]).to eq("lunch_already_paid")
      _, lunch = shift_with_lunch!(day: "2026-12-08")
      expect(report!(lunch, key: "dup", local: "2026-12-08 17:05")).to have_http_status(:created)
      expect(report!(short, key: "dup", local: "2026-12-08 17:06").parsed_body["code"]).to eq("action_key_conflict")
    end

    {
      "period_locked" => -> { allow(Timekeeping::PeriodLocks).to receive(:covering_lock).and_return(Object.new) },
      "native_time_not_active" => lambda {
        allow(Timekeeping::PeriodOwnershipFence).to receive(:native_block).and_return(
          Timekeeping::PeriodOwnershipFence::Block.new(code: "native_time_not_active", message: "Handled elsewhere", state: "legacy",
            activation_generation: 1, native_effective_on: Date.new(2027, 1, 1)))
      },
      "entry_in_saved_export" => -> { allow(Timekeeping::HoursReport::ExportGuard).to receive(:covering).and_return([ Object.new ]) },
      "payroll_applied" => -> { allow(Timekeeping::WorkedDuringMeal).to receive(:payroll_applied?).and_return(true) }
    }.each do |code, guard|
      it "refuses with 'ask your manager' once the time is out of the worker's hands (#{code})" do
        shift, lunch = shift_with_lunch!
        before_break = break_row(lunch).attributes
        instance_exec(&guard)
        expect(report!(lunch)).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq(code)
        expect(response.parsed_body["error"] || response.parsed_body["message"]).to include("Ask your manager")
        expect(in_company { TimekeepingShiftException.where(exception_type: "meal_interruption_report") }).to be_empty
        expect(break_row(lunch).attributes).to eq(before_break)
        expect(decisions_count(shift)).to eq(0)
      end

      it "counts the corrected dates for the '#{code}' guard, so a shift corrected into a closed day can't be reopened" do
        shift, lunch = shift_with_lunch!
        correct!(shift, in_at: "2026-12-07 08:00", out_at: "2026-12-08 02:00", unpaid: 45 * 60)
        approve!(shift)
        next_day = Date.new(2026, 12, 8)
        case code
        when "period_locked"
          allow(Timekeeping::PeriodLocks).to receive(:covering_lock) { |to:, **| to >= next_day ? Object.new : nil }
        when "native_time_not_active"
          allow(Timekeeping::PeriodOwnershipFence).to receive(:native_block) do |work_dates:, **|
            next unless work_dates.include?(next_day)

            Timekeeping::PeriodOwnershipFence::Block.new(code: "native_time_not_active", message: "Handled elsewhere", state: "legacy",
              activation_generation: 1, native_effective_on: Date.new(2027, 1, 1))
          end
        when "entry_in_saved_export"
          allow(Timekeeping::HoursReport::ExportGuard).to receive(:covering) { |work_dates:, **| work_dates.include?(next_day) ? [ Object.new ] : [] }
        when "payroll_applied"
          allow(Timekeeping::WorkedDuringMeal).to receive(:payroll_applied?) { |_company, dates| dates.include?(next_day) }
        end

        expect(report!(lunch, local: "2026-12-08 09:30")).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq(code)
        expect(in_company { TimekeepingShiftException.where(exception_type: "meal_interruption_report") }).to be_empty
        expect(review_state(shift)["current_review_status"]).to eq("approved")
      end
    end

    it "refuses a report for a lunch a manager already marked paid, and leaves it off the reportable list" do
      shift, lunch = shift_with_lunch!
      expect(mark_paid!(shift, lunch)).to have_http_status(:created), response.body
      approve!(shift)

      expect(report!(lunch, local: "2026-12-08 10:00")).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("lunch_already_paid")
      expect(in_company { TimekeepingShiftException.where(exception_type: "meal_interruption_report") }).to be_empty
      expect(review_state(shift)["current_review_status"]).to eq("approved")
      at("2026-12-08 10:00") { get "/api/v1/employee/clock", headers: worker_headers }
      expect(response.parsed_body["reportable_lunches"]).to eq([])
    end

    it "still replays a report recorded before the manager marked the lunch paid" do
      shift, lunch = shift_with_lunch!
      expect(report!(lunch, key: "before-paid")).to have_http_status(:created)
      expect(mark_paid!(shift, lunch)).to have_http_status(:created), response.body
      expect(report!(lunch, key: "before-paid", local: "2026-12-08 10:00")).to have_http_status(:ok), response.body
      expect(in_company { TimekeepingShiftException.where(exception_type: "meal_interruption_report").count }).to eq(1)
    end
  end

  describe "Mark lunch paid (worked)" do
    it "pays the lunch through a normal correction and resolves the worker's report" do
      shift, lunch = shift_with_lunch!
      before = review_state(shift).dig("effective", "worked_seconds")
      expect(report!(lunch)).to have_http_status(:created)

      expect(mark_paid!(shift, lunch)).to have_http_status(:created), response.body
      state = review_state(shift)
      expect(state.dig("effective", "worked_seconds")).to eq(before + 45 * 60)
      expect(state.dig("effective", "worked_meal_break_ids")).to eq([ lunch.to_s ])
      source = state["lunch_paid_sources"].sole
      expect(source).to include("marked_paid" => true)
      expect(source.dig("worker_report", "status")).to eq("resolved_paid")
      correction = in_company { TimekeepingShiftCorrection.where(shift_id: shift).sole }
      expect(correction.metadata).to include("worked_meal_break_ids" => [ lunch ], "correction_kind" => "lunch_paid_worked")
      expect(break_row(lunch)).to have_attributes(paid: false)

      expect(mark_paid!(shift, lunch, local: "2026-12-08 09:40").parsed_body["code"]).to eq("lunch_already_paid")
      approve!(shift)
      expect(review_state(shift)["current_review_status"]).to eq("approved")
    end

    it "replays an exact retry of the same action key and refuses the key with a different lunch or reason" do
      shift, lunch = shift_with_lunch!
      source = review_state(shift)["source_revision"]
      expected = { expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
                   expected_revision_token: source["revision_token"] }
      send_paid = lambda do |**body|
        at("2026-12-08 09:30") do
          post "/api/v1/admin/timekeeping_reviews/shifts/#{shift}/lunch_paid",
            params: { action_key: "paid-retry", break_id: lunch }.merge(expected, body).to_json, headers: staff_headers(reviewer)
        end
        response
      end

      expect(send_paid.call).to have_http_status(:created), response.body
      first_correction = response.parsed_body.dig("correction", "id")
      expect(send_paid.call).to have_http_status(:ok), response.body
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("correction", "id")).to eq(first_correction)
      expect(in_company { TimekeepingShiftCorrection.where(shift_id: shift).count }).to eq(1)

      expect(send_paid.call(reason: "Covered the front desk")).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("action_key_conflict")
      expect(send_paid.call(break_id: lunch.to_i + 1000)).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("action_key_conflict")
    end

    it "refuses a reviewer outside the worker's review group the same way whatever the shift's state" do
      paid_shift, paid_lunch = shift_with_lunch!
      expect(mark_paid!(paid_shift, paid_lunch)).to have_http_status(:created), response.body
      expect(clock("in", "2026-12-09 08:00")).to have_http_status(:created)
      open_shift = response.parsed_body.dig("shift", "id")
      outsider = create(:user, role: :accountant, organization: organization, company: company, name: "Lee Outside",
        clerk_id: "user_lunch_outsider")
      CompanyAssignment.create!(user: outsider, company: company)

      refusals = [ [ paid_shift, paid_lunch ], [ open_shift, paid_lunch ], [ 99_999_999, paid_lunch ] ].map do |shift_id, break_id|
        at("2026-12-09 09:30") do
          post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/lunch_paid",
            params: { action_key: "outsider-#{SecureRandom.hex(4)}", break_id: break_id, expected_correction_revision: 0,
              expected_decision_number: 0, expected_revision_token: "x" * 64 }.to_json,
            headers: staff_headers(outsider)
        end
        [ response.status, response.parsed_body["code"] ]
      end
      expect(refusals.uniq.size).to eq(1), refusals.inspect
      status, code = refusals.first
      expect(status).to be_in([ 403, 404 ])
      expect(code).not_to be_in(%w[shift_not_found shift_not_completed lunch_already_paid])
    end

    it "with two unpaid lunches, pays only the selected one" do
      shift, (first, second) = shift_with_two_lunches!
      before = review_state(shift).dig("effective", "worked_seconds")
      expect(mark_paid!(shift, first)).to have_http_status(:created), response.body
      effective = review_state(shift)["effective"]
      expect(effective["worked_seconds"]).to eq(before + 30 * 60)
      expect(effective["unpaid_break_seconds"]).to eq(30 * 60)
      expect(mark_paid!(shift, second, local: "2026-12-08 09:40")).to have_http_status(:created), response.body
      expect(review_state(shift).dig("effective", "worked_seconds")).to eq(before + 60 * 60)
    end

    it "keeps a prior correction that already removed the unpaid time, never lowering worked time" do
      shift, (first, _second) = shift_with_two_lunches!
      correct!(shift, in_at: "2026-12-07 08:00", out_at: "2026-12-07 17:00", unpaid: 0)
      before = review_state(shift).dig("effective", "worked_seconds")
      expect(before).to eq(9 * 3600)

      expect(mark_paid!(shift, first)).to have_http_status(:created), response.body
      effective = review_state(shift)["effective"]
      expect(effective["worked_seconds"]).to eq(9 * 3600)
      expect(effective["unpaid_break_seconds"]).to eq(0)
      expect(effective["worked_meal_break_ids"]).to eq([ first.to_s ])
    end

    it "refuses, writing nothing, when a prior aggregate correction can't be mapped to the lunches" do
      shift, (first, _second) = shift_with_two_lunches!
      correct!(shift, in_at: "2026-12-07 08:00", out_at: "2026-12-07 17:00", unpaid: 45 * 60)
      corrections = in_company { TimekeepingShiftCorrection.where(shift_id: shift).count }

      expect(mark_paid!(shift, first)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("lunch_paid_ambiguous_unpaid_total")
      expect(in_company { TimekeepingShiftCorrection.where(shift_id: shift).count }).to eq(corrections)
      expect(review_state(shift).dig("effective", "unpaid_break_seconds")).to eq(45 * 60)
    end

    it "marks a lunch that crosses midnight paid" do
      shift, lunch = shift_with_lunch!(day: "2026-12-07", in_at: "20:00", lunch: %w[23:40 00:25], lunch_end_day: "2026-12-08",
        out_at: "04:00", out_day: "2026-12-08")
      expect(break_row(lunch)).to have_attributes(paid: false, start_work_date: Date.new(2026, 12, 7))
      before = review_state(shift).dig("effective", "worked_seconds")

      expect(mark_paid!(shift, lunch)).to have_http_status(:created), response.body
      expect(review_state(shift).dig("effective", "worked_seconds")).to eq(before + 45 * 60)
    end
  end
end
