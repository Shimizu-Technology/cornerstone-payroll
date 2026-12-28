# frozen_string_literal: true

require "rails_helper"

# The manager's note on a lunch under 20 minutes (Dec 26, 2026): shown in time
# review, the team view and the hours report; gone once the lunch is marked
# paid or the worker reports working through it; never sent to the worker and
# never part of pay, approvals, revision tokens or export fingerprints.
RSpec.describe "Short lunch note for managers", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Quill Harbor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "quill-short-lunch-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "quill-short-lunch-demo" })
  end
  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Wren Admin", clerk_id: "user_sl_org_admin")
  end
  let(:reviewer) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Orrin Reviewer", clerk_id: "user_sl_reviewer")
  end
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Juniper", last_name: "Testwell", employment_type: "hourly") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Juniper Testwell",
      email: "juniper.sl@demo-clock.example", clerk_id: "user_sl_worker")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "juniper.sl@demo-clock.example"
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

    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Short Lunch Group", code: "SHORT" }.to_json,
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

  # A phone shift with one lunch (times may carry seconds); returns [shift_id, break_id].
  def shift_with_lunch!(day:, lunch:, in_at: "08:00", out_at: "17:00")
    expect(clock("in", "#{day} #{in_at}")).to have_http_status(:created), response.body
    shift_id = response.parsed_body.dig("shift", "id")
    expect(clock("breaks/start", "#{day} #{lunch[0]}", break_type: "unpaid_meal")).to have_http_status(:created), response.body
    expect(response.body).not_to include("short_lunch")
    break_id = response.parsed_body.dig("break", "id")
    expect(clock("breaks/end", "#{day} #{lunch[1]}")).to have_http_status(:ok), response.body
    expect(response.body).not_to include("short_lunch")
    expect(clock("out", "#{day} #{out_at}")).to have_http_status(:ok), response.body
    expect(response.body).not_to include("short_lunch")
    [ shift_id, break_id ]
  end

  def review_shift(shift_id, local: "2026-12-10 09:00")
    at(local) do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["shift"]
    end
  end

  def short_ids(shift)
    shift.fetch("short_lunches").map { |row| row["break_id"] }
  end

  def review_list(local: "2026-12-10 09:00")
    at(local) do
      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["shifts"].index_by { |row| row["id"] }
    end
  end

  def team_lunches(local: "2026-12-10 09:00")
    at(local) do
      get "/api/v1/admin/timekeeping_team/activity", params: { week_start: "2026-12-06" }, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["workers"].flat_map { |row| row["short_lunches"] }.map { |row| row["break_id"] }
    end
  end

  def hours_report(local: "2026-12-10 09:00")
    at(local) do
      get "/api/v1/admin/timekeeping_hours_report", params: { from: "2026-12-06", to: "2026-12-12" }, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body["report"]
    end
  end

  def source_revision(shift_id, local:)
    review_shift(shift_id, local: local)["source_revision"]
  end

  def mark_paid!(shift_id, break_id, local: "2026-12-10 09:30")
    source = source_revision(shift_id, local: local)
    at(local) do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/lunch_paid",
        params: { action_key: "paid-#{SecureRandom.hex(4)}", break_id: break_id,
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
    end
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  def correct!(shift_id, in_at:, out_at:, unpaid:, local: "2026-12-10 09:00")
    source = source_revision(shift_id, local: local)
    at(local) do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
        params: { action_key: "fix-#{SecureRandom.hex(4)}", corrected_clocked_in_at: guam.parse(in_at).iso8601,
          corrected_clocked_out_at: guam.parse(out_at).iso8601, corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: unpaid, reason: "Break totals checked",
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
    end
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  it "flags 12 minutes and 19:59 on every manager screen, never 20:00 or 30 minutes" do
    twelve_shift, twelve = shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    edge_shift, edge = shift_with_lunch!(day: "2026-12-08", lunch: %w[12:00:00 12:19:59])
    twenty_shift, = shift_with_lunch!(day: "2026-12-09", lunch: %w[12:00 12:20])
    thirty_shift, = shift_with_lunch!(day: "2026-12-10", lunch: %w[12:00 12:30], out_at: "16:00")

    detail = review_shift(twelve_shift, local: "2026-12-10 17:00")
    expect(detail["short_lunches"]).to eq([ {
      "break_id" => twelve.to_s, "shift_id" => twelve_shift.to_s, "work_date" => "2026-12-07", "label" => "Lunch",
      "started_at" => guam.parse("2026-12-07 12:00").utc.iso8601, "ended_at" => guam.parse("2026-12-07 12:12").utc.iso8601,
      "duration_seconds" => 720
    } ])
    expect(short_ids(review_shift(edge_shift, local: "2026-12-10 17:00"))).to eq([ edge.to_s ])
    expect(review_shift(edge_shift, local: "2026-12-10 17:00")["short_lunches"].sole["duration_seconds"]).to eq(1199)
    expect(review_shift(twenty_shift, local: "2026-12-10 17:00")["short_lunches"]).to eq([])
    expect(review_shift(thirty_shift, local: "2026-12-10 17:00")["short_lunches"]).to eq([])

    list = review_list(local: "2026-12-10 17:00")
    expect(list.transform_values { |row| short_ids(row) }).to eq(
      twelve_shift.to_s => [ twelve.to_s ], edge_shift.to_s => [ edge.to_s ], twenty_shift.to_s => [], thirty_shift.to_s => []
    )
    expect(team_lunches(local: "2026-12-10 17:00")).to eq([ twelve.to_s, edge.to_s ])
    report = hours_report(local: "2026-12-10 17:00")
    expect(report["targets"].values.flat_map { |target| target["short_lunches"] }.map { |row| row["break_id"] })
      .to contain_exactly(twelve.to_s, edge.to_s)
  end

  it "goes away once the lunch is marked paid, and stays off the pay it never changed" do
    shift_id, lunch = shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    before = review_shift(shift_id)
    expect(short_ids(before)).to eq([ lunch.to_s ])
    expect(before.dig("effective", "worked_seconds")).to eq(9 * 3600 - 720)

    result = mark_paid!(shift_id, lunch)
    expect(result.dig("shift", "short_lunches")).to eq([])
    after = review_shift(shift_id, local: "2026-12-10 10:00")
    expect(after["short_lunches"]).to eq([])
    expect(after.dig("effective", "worked_seconds")).to eq(9 * 3600)
    expect(team_lunches(local: "2026-12-10 10:00")).to eq([])
  end

  it "goes away when the worker reports working through it" do
    shift_id, lunch = shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    at("2026-12-07 17:05") do
      post "/api/v1/employee/clock/breaks/worked_lunch_reports", params: { action_key: "report-sl", break_id: lunch }.to_json,
        headers: worker_headers
    end
    expect(response).to have_http_status(:created), response.body
    expect(response.body).not_to include("short_lunch")
    expect(review_shift(shift_id)["short_lunches"]).to eq([])
  end

  it "judges the lunch a correction kept" do
    shift_id, lunch = shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    kept = correct!(shift_id, in_at: "2026-12-07 08:00", out_at: "2026-12-07 16:00", unpaid: 720)
    expect(kept.dig("shift", "short_lunches").map { |row| row["break_id"] }).to eq([ lunch.to_s ])

    dropped = correct!(shift_id, in_at: "2026-12-07 08:00", out_at: "2026-12-07 16:00", unpaid: 0, local: "2026-12-10 10:00")
    expect(dropped.dig("shift", "short_lunches")).to eq([])
    expect(review_shift(shift_id, local: "2026-12-10 10:30")["short_lunches"]).to eq([])
  end

  it "never reaches the worker's phone" do
    shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    at("2026-12-07 17:05") { get "/api/v1/employee/clock", headers: worker_headers }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["reportable_lunches"]).to be_present
    expect(response.body).not_to include("short_lunch")
  end

  it "leaves revision tokens, the review service, pay projection and the hours export fingerprint as they were" do
    shift_id, = shift_with_lunch!(day: "2026-12-07", lunch: %w[12:00 12:12])
    shift = review_shift(shift_id)
    expect(shift["short_lunches"]).to be_present

    allow(Timekeeping::ShortLunch).to receive(:by_shift_id).and_return({})
    plain = review_shift(shift_id)
    RSpec::Mocks.space.proxy_for(Timekeeping::ShortLunch).reset
    expect(plain["short_lunches"]).to eq([])
    expect(plain["source_revision"]).to eq(shift["source_revision"])
    expect(plain.except("short_lunches", "history")).to eq(shift.except("short_lunches", "history"))

    # The note never blocks approval, and pay projection never asks for it.
    source = shift["source_revision"]
    at("2026-12-10 09:05") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
        params: { action_key: "ok-#{SecureRandom.hex(4)}", review_status: "approved", reason: "Hours checked",
          expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
          expected_revision_token: source["revision_token"] }.to_json,
        headers: staff_headers(reviewer)
    end
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("shift", "current_review_status")).to eq("approved")
    expect(response.parsed_body.dig("shift", "short_lunches").map { |row| row["break_id"] }).to eq(shift["short_lunches"].map { |row| row["break_id"] })
    allow(Timekeeping::ShortLunch).to receive(:for_shift).and_raise("the short-lunch note is not pay input")
    projection = at("2026-12-10 09:00") do
      in_company do
        subject_id = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id).id
        Timekeeping::NativeDayProjection.new.project_subject_days!(
          company: company, actor: reviewer, clock_subject_id: subject_id,
          start_date: Date.new(2026, 12, 7), end_date: Date.new(2026, 12, 7), persist: false
        )
      end
    end
    expect(projection.projected_days.fetch(Date.new(2026, 12, 7))).to include(reported_seconds: 9 * 3600 - 720)
    RSpec::Mocks.space.proxy_for(Timekeeping::ShortLunch).reset

    with_note = hours_report
    allow(Timekeeping::ShortLunch).to receive(:by_shift_id).and_return({})
    without_note = hours_report
    expect(with_note["fingerprint"]).to eq(without_note["fingerprint"])
    expect(Timekeeping::HoursReport.snapshot(with_note)).to eq(Timekeeping::HoursReport.snapshot(without_note))
    expect(with_note.except("targets", "generated_at")).to eq(without_note.except("targets", "generated_at"))
    csv = ->(payload) { Timekeeping::HoursReport::CsvExport.new(payload, kind: "detail_csv", reference: "HR-1").generate }
    expect(csv.call(with_note)).to eq(csv.call(without_note))
    expect(csv.call(with_note)).not_to match(/short lunch/i)
  end
end
