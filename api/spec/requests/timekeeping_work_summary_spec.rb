# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

# p2.04 (#836): a worker's own hours for a pay period by client, category and
# task, with CSV and PDF downloads that match the screen, for linked
# employees and time-only contributors.
RSpec.describe "Timekeeping pay-period work summary and downloads", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor Summary Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-summary-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-summary" })
  end
  let!(:home_company) { create(:company, organization: organization, name: "Summary Home Live Co", payroll_environment: "live") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ws_admin", email: "admin@demo-summary.example") }
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Rita Reviewer", clerk_id: "user_ws_reviewer")
  end
  let!(:employee) do
    TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@demo-summary.example") }
  end
  let!(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ws_worker", email: "ana@demo-summary.example") }
  let!(:link) do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:other_employee) do
    TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ben", last_name: "Reyes", email: "ben@demo-summary.example") }
  end
  let!(:other_worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ws_other", email: "ben@demo-summary.example") }
  let!(:other_link) do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: other_employee, user: other_worker, status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:contributor) do
    create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ws_contributor",
      name: "=Owner Hours", email: "owner@demo-summary.example")
  end

  let(:origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:feed) do
    work_choices_feed(clients: work_choices_feed["clients"] + [
      { "id" => 3, "name" => "=HYPERLINK(\"http://x\")", "client_type" => "business", "system_kind" => nil, "status" => "active",
        "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 3 }
    ])
  end

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |k| ENV[k] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "ana@demo-summary.example,ben@demo-summary.example,owner@demo-summary.example,intruder@demo-summary.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 7, 0))
    example.run
  ensure
    travel_back
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    CompanyAssignment.create!(user: reviewer, company: company, granted_by: org_admin)
    refresh_practice_choices!(company, feed)
    setup_review_group!
    in_company do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29),
        pay_date: Date.new(2026, 12, 4))
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 30), end_date: Date.new(2026, 12, 13),
        pay_date: Date.new(2026, 12, 18))
      # A voided run isn't a pay period to pick.
      create(:pay_period, :voided, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 2),
        pay_date: Date.new(2026, 12, 2))
    end
  end

  def staff_headers(user)
    { "X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id))
  end

  def link_headers(target_link = link, user = worker)
    bearer(user.clerk_id, azp: origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Employee-Link-Id" => target_link.id.to_s, "Origin" => origin, "CONTENT_TYPE" => "application/json")
  end

  def grant_headers(grant_id, user = contributor)
    bearer(user.clerk_id, azp: origin).merge("X-Time-Only-Grant-Id" => grant_id.to_s, "Origin" => origin, "CONTENT_TYPE" => "application/json")
  end

  def choice_id(kind, source_id)
    practice_choice(company, kind, source_id).id.to_s
  end

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def setup_review_group!
    post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Main Office", code: "MO" }.to_json, headers: staff_headers(org_admin)
    @site_id = response.parsed_body.dig("site", "id")
    post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Practice", code: "PR" }.to_json, headers: staff_headers(org_admin)
    @category_id = response.parsed_body.dig("work_category", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Tax Team", code: "TAX" }.to_json, headers: staff_headers(org_admin)
    @group_id = response.parsed_body.dig("review_group", "id")
    [ employee, other_employee ].each do |person|
      put "/api/v1/admin/timekeeping_assignments/workers/#{person.id}",
        params: { review_group_id: @group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
    end
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{@group_id}/reviewers", params: { user_id: reviewer.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
  end

  def clock_session!(key, in_at, out_at, headers: -> { link_headers }, practice_choice: nil)
    shift_id = nil
    travel_to(in_at) do
      body = { action_key: "#{key}-in", site_id: @site_id, work_category_id: @category_id }
      body[:practice_choice] = practice_choice if practice_choice
      post "/api/v1/employee/clock/in", params: body.to_json, headers: headers.call
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")
    end
    travel_to(out_at) do
      post "/api/v1/employee/clock/out", params: { action_key: "#{key}-out" }.to_json, headers: headers.call
      expect(response).to have_http_status(:ok), response.body
    end
    shift_id
  end

  def approve_shift!(shift_id)
    travel_to(guam.local(2026, 12, 5, 9, 0)) { decide_shift!(shift_id) }
  end

  def decide_shift!(shift_id)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    source = response.parsed_body.dig("shift", "source_revision")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions", headers: staff_headers(reviewer), params: {
      review_status: "approved", reason: "Checked against the calendar", expected_correction_revision: source["correction_revision"],
      expected_decision_number: source["decision_number"], expected_revision_token: source["revision_token"], action_key: "approve-#{shift_id}"
    }.to_json
    expect(response).to have_http_status(:created), response.body
  end

  def correct_shift!(shift_id, in_at, out_at)
    travel_to(guam.local(2026, 12, 6, 9, 0)) do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(reviewer)
      source = response.parsed_body.dig("shift", "source_revision")
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections", headers: staff_headers(reviewer), params: {
        action_key: "correct-#{shift_id}", corrected_clocked_in_at: in_at.iso8601, corrected_clocked_out_at: out_at.iso8601,
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, reason: "Worker stayed late after the phone died.",
        expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
        expected_revision_token: source["revision_token"]
      }.to_json
      expect(response).to have_http_status(:created), response.body
    end
  end

  def alpha_bookkeeping(minutes, **extra)
    { minutes: minutes, client_id: choice_id("client", 2), category_id: choice_id("category", 10) }.merge(extra)
  end

  def internal_meeting(minutes)
    { minutes: minutes, client_id: choice_id("client", 1), category_id: choice_id("category", 11) }
  end

  # Ana's work in the current period (Nov 30 to Dec 13), plus one session in
  # the previous one and Ben's own session.
  def record_ana_period!
    clock_session!("previous", guam.local(2026, 11, 20, 8, 0), guam.local(2026, 11, 20, 9, 0))
    @approved_shift = clock_session!("a", guam.local(2026, 12, 1, 8, 0), guam.local(2026, 12, 1, 10, 0),
      practice_choice: { client_id: choice_id("client", 2), category_id: choice_id("category", 10), task_id: choice_id("task", 20) })
    @split_shift = clock_session!("b", guam.local(2026, 12, 2, 9, 0), guam.local(2026, 12, 2, 12, 0))
    travel_to(guam.local(2026, 12, 2, 12, 5)) do
      post "/api/v1/employee/work_lines/splits", headers: link_headers,
        params: { shift_id: @split_shift, action_key: "split-b", lines: [ alpha_bookkeeping(60), internal_meeting(120) ] }.to_json
      expect(response).to have_http_status(:created), response.body
    end
    clock_session!("c", guam.local(2026, 12, 3, 13, 0), guam.local(2026, 12, 3, 14, 30))
    clock_session!("formula", guam.local(2026, 12, 3, 15, 0), guam.local(2026, 12, 3, 15, 20),
      practice_choice: { client_id: choice_id("client", 3) })
    travel_to(guam.local(2026, 12, 4, 17, 0)) do
      post "/api/v1/employee/work_lines/day_logs", headers: link_headers,
        params: { action_key: "day-d", work_date: "2026-12-04", lines: [ alpha_bookkeeping(30), internal_meeting(45) ] }.to_json
      expect(response).to have_http_status(:created), response.body
    end
    clock_session!("ben", guam.local(2026, 12, 2, 8, 0), guam.local(2026, 12, 2, 16, 0), headers: -> { link_headers(other_link, other_worker) })
    approve_shift!(@approved_shift)
  end

  # Headers are built at request time, so the session token is current.
  def summary_get(path = "/api/v1/employee/work_summary", headers: -> { link_headers }, period: nil)
    travel_to(guam.local(2026, 12, 8, 9, 0)) do
      get path, params: period ? { period: period } : {}, headers: headers.call
    end
  end

  def flat_rows(body)
    body["clients"].flat_map do |client|
      client["categories"].flat_map do |category|
        category["tasks"].map { |task| [ client["name"], category["name"], task["name"], task["minutes"] ] }
      end
    end
  end

  def all_keys(value)
    case value
    when Hash then value.keys + value.values.flat_map { |child| all_keys(child) }
    when Array then value.flat_map { |child| all_keys(child) }
    else []
    end
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
  end

  describe "a linked employee" do
    before { record_ana_period! }

    it "groups the period's hours by client, category and task, with each minute's review status" do
      summary_get
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body

      expect(body["worker"]).to eq("name" => "Ana Cruz", "kind" => "employee")
      expect(body["period"]).to include("key" => "2026-11-30..2026-12-13", "source" => "pay_run", "current" => true)
      expect(body["periods"].map { |row| row["key"] }).to eq([ "2026-11-30..2026-12-13", "2026-11-16..2026-11-29" ])
      expect(flat_rows(body)).to eq([
        [ "=HYPERLINK(\"http://x\")", "Uncategorized", "No task", 20 ],
        [ "Alpha Co", "Bookkeeping", "Bank reconciliation", 120 ],
        [ "Alpha Co", "Bookkeeping", "No task", 90 ],
        [ "Internal – Cornerstone", "Meetings with Dafne", "No task", 165 ],
        [ "Unassigned", "Uncategorized", "No task", 90 ]
      ])
      expect(body["clients"].map { |row| row.slice("name", "internal", "unassigned", "minutes") }).to include(
        { "name" => "Internal – Cornerstone", "internal" => true, "unassigned" => false, "minutes" => 165 },
        { "name" => "Unassigned", "internal" => false, "unassigned" => true, "minutes" => 90 }
      )

      totals = body["totals"]
      expect(totals).to include("minutes" => 485, "hours" => "8.08")
      expect(totals["by_status"].transform_values { |value| value["minutes"] }).to eq(
        "approved" => 120, "pending" => 365, "needs_correction" => 0, "denied" => 0
      )
      expect(totals["by_source"].transform_values { |value| value["minutes"] }).to eq("clock" => 410, "day_log" => 75)
      expect(body["notes"]).to include("Includes finished shifts and time you sent through Log my day.",
        "Time marked Approved has been reviewed. See Pay for your pay stubs.")
      expect(all_keys(body).select { |key| key.split("_").intersect?(%w[rate wage wages gross salary pay ssn tax]) }).to be_empty
    end

    it "shows the previous pay period when chosen and refuses a period it didn't list" do
      summary_get(period: "2026-11-16..2026-11-29")
      expect(response).to have_http_status(:ok)
      expect(flat_rows(response.parsed_body)).to eq([ [ "Unassigned", "Uncategorized", "No task", 60 ] ])

      [ "2026-12-01..2026-12-02", "2026-11-30..2026-12-14", "garbage" ].each do |period|
        summary_get(period: period)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_pay_period")
      end
    end

    it "downloads a CSV and a PDF with the same totals as the screen, with formulas neutralized" do
      summary_get
      screen = response.parsed_body

      summary_get("/api/v1/employee/work_summary/csv")
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/csv")
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Disposition"]).to eq(
        "attachment; filename=\"work-summary-2026-11-30-to-2026-12-13.csv\"; filename*=UTF-8''work-summary-2026-11-30-to-2026-12-13.csv"
      )
      csv = CSV.parse(response.body)
      header_index = csv.index { |row| row.first == "Client" }
      expect(csv[header_index]).to eq([ "Client", "Category", "Task", "Minutes", "Hours", "Approved hours", "Pending review hours",
                                        "Needs correction hours", "Denied hours" ])
      body_rows = csv[(header_index + 1)...csv.index { |row| row.first == "Total" }]
      expect(body_rows.map { |row| [ row[0], row[1], row[2], row[3].to_i ] }).to eq(flat_rows(screen).map do |client, category, task, minutes|
        [ client.start_with?("=") ? "'#{client}" : client, category, task, minutes ]
      end)
      total = csv.find { |row| row.first == "Total" }
      expect(total[3..]).to eq([ "485", "8.08", "2.00", "6.08", "0.00", "0.00" ])
      expect(csv.flatten.compact.select { |cell| cell.start_with?("=", "+", "-", "@") }).to be_empty

      summary_get("/api/v1/employee/work_summary/pdf")
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Content-Disposition"]).to start_with("attachment; filename=\"work-summary-2026-11-30-to-2026-12-13.pdf\"")
      text = pdf_text(response.body)
      expect(text).to include("Work summary", "Ana Cruz", "Harbor Summary Demo", "Nov 30 – Dec 13, 2026", "Bank reconciliation",
        "Internal – Cornerstone", "Total hours 8.08", "Demo company. Not a real payroll record.")
      expect(text).to match(/Total 8\.08 2\.00 6\.08 0\.00 0\.00/)

      audits = AuditLog.where(action: "timekeeping_work_summary_downloaded", user_id: worker.id).order(:id)
      expect(audits.map { |row| row.metadata.slice("format", "period", "total_minutes") }).to eq([
        { "format" => "csv", "period" => "2026-11-30..2026-12-13", "total_minutes" => 485 },
        { "format" => "pdf", "period" => "2026-11-30..2026-12-13", "total_minutes" => 485 }
      ])
    end

    it "keeps corrected time whole: a re-timed split shows the difference as Unassigned, and a re-timed approval waits again" do
      correct_shift!(@split_shift, guam.local(2026, 12, 2, 9, 0), guam.local(2026, 12, 2, 12, 20))
      correct_shift!(@approved_shift, guam.local(2026, 12, 1, 8, 0), guam.local(2026, 12, 1, 10, 0))

      summary_get
      body = response.parsed_body
      expect(flat_rows(body)).to include([ "Unassigned", "Clock correction", "Not yet re-split", 20 ])
      expect(body.dig("totals", "minutes")).to eq(505)
      expect(body.dig("totals", "by_status", "approved", "minutes")).to eq(0)
      expect(body.dig("totals", "by_status", "pending", "minutes")).to eq(505)
      expect(body["notes"]).to include(a_string_including("changed a session's worked time after it was split"))
    end

    it "never shows an approval as approved once a neighboring session changes the evidence it was made on" do
      # A second session the same day pushes it past the 5-hour meal line (2h + 3.5h).
      # Recorded directly: the clock refuses to start a session before later ones.
      in_company do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "manual_recovery",
          clocked_in_at: guam.local(2026, 12, 1, 13, 0).utc, clocked_out_at: guam.local(2026, 12, 1, 16, 30).utc,
          clock_in_work_date: Date.new(2026, 12, 1), clock_out_work_date: Date.new(2026, 12, 1),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", worked_seconds: 12_600
        )
      end

      summary_get
      body = response.parsed_body
      expect(body["totals"]).to include("minutes" => 695)
      expect(body.dig("totals", "by_status", "approved", "minutes")).to eq(0)
      expect(body.dig("totals", "by_status", "pending", "minutes")).to eq(695)

      summary_get("/api/v1/employee/work_summary/csv")
      total = CSV.parse(response.body).find { |row| row.first == "Total" }
      expect(total[3..]).to eq([ "695", "11.58", "0.00", "11.58", "0.00", "0.00" ])

      summary_get("/api/v1/employee/work_summary/pdf")
      expect(pdf_text(response.body)).to match(/Total 11\.58 0\.00 11\.58 0\.00 0\.00/)
    end

    it "keeps an approval approved when an ordinary session later in the week changes nothing it was approved on" do
      clock_session!("late", guam.local(2026, 12, 3, 16, 0), guam.local(2026, 12, 3, 16, 30))

      summary_get
      body = response.parsed_body
      expect(body["totals"]).to include("minutes" => 515)
      expect(body.dig("totals", "by_status", "approved", "minutes")).to eq(120)
      expect(body.dig("totals", "by_status", "pending", "minutes")).to eq(395)

      summary_get("/api/v1/employee/work_summary/csv")
      total = CSV.parse(response.body).find { |row| row.first == "Total" }
      expect(total[3..]).to eq([ "515", "8.58", "2.00", "6.58", "0.00", "0.00" ])

      summary_get("/api/v1/employee/work_summary/pdf")
      expect(pdf_text(response.body)).to match(/Total 8\.58 2\.00 6\.58 0\.00 0\.00/)
    end

    it "keeps the names recorded with the work after a client is archived or merged" do
      archived = work_choices_feed
      archived["clients"].find { |row| row["id"] == 2 }["status"] = "archived"
      refresh_practice_choices!(company, archived)
      summary_get
      expect(flat_rows(response.parsed_body).map(&:first)).to include("Alpha Co")

      merged = work_choices_feed
      merged["clients"].find { |row| row["id"] == 2 }.merge!("status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      refresh_practice_choices!(company, merged)
      summary_get
      expect(flat_rows(response.parsed_body).map(&:first)).to include("Alpha Co")
    end

    it "notes a session that is still open and leaves its time out" do
      travel_to(guam.local(2026, 12, 7, 8, 0)) do
        post "/api/v1/employee/clock/in", params: { action_key: "open-in", site_id: @site_id, work_category_id: @category_id }.to_json,
          headers: link_headers
        expect(response).to have_http_status(:created), response.body
      end
      summary_get
      expect(response.parsed_body["notes"]).to include("1 shift is still open. The hours will show here when you clock out.")
      expect(response.parsed_body.dig("totals", "minutes")).to eq(485)
    end

    it "downloads an empty period as a CSV and a PDF" do
      empty = { headers: -> { link_headers(other_link, other_worker) }, period: "2026-11-16..2026-11-29" }
      summary_get("/api/v1/employee/work_summary/csv", **empty)
      expect(response).to have_http_status(:ok)
      expect(CSV.parse(response.body).find { |row| row.first == "Total" }[3..]).to eq([ "0", "0.00", "0.00", "0.00", "0.00", "0.00" ])

      summary_get("/api/v1/employee/work_summary/pdf", **empty)
      expect(response).to have_http_status(:ok)
      expect(pdf_text(response.body)).to include("No hours recorded in this period.", "Total hours 0.00")
    end

    it "never shows another worker's hours, whatever the request names" do
      summary_get(headers: -> { link_headers(other_link, other_worker) })
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["worker"]["name"]).to eq("Ben Reyes")
      expect(flat_rows(body)).to eq([ [ "Unassigned", "Uncategorized", "No task", 480 ] ])

      travel_to(guam.local(2026, 12, 8, 9, 0)) do
        get "/api/v1/employee/work_summary", params: { employee_id: employee.id, clock_subject_id: 1, user_id: worker.id },
          headers: link_headers(other_link, other_worker)
      end
      expect(response.parsed_body.dig("totals", "minutes")).to eq(480)

      # Ana's link with Ben's sign-in, and Ben's link with Ana's, open nothing.
      [ -> { link_headers(link, other_worker) }, -> { link_headers(other_link, worker) } ].each do |headers|
        %w[/api/v1/employee/work_summary /api/v1/employee/work_summary/csv /api/v1/employee/work_summary/pdf].each do |path|
          summary_get(path, headers: headers)
          expect(response).to have_http_status(:not_found)
          expect(response.body).not_to include("Ana Cruz", "Ben Reyes")
        end
      end
    end

    it "is switched off with the phone clock" do
      in_company do
        latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
      end
      %w[/api/v1/employee/work_summary /api/v1/employee/work_summary/csv /api/v1/employee/work_summary/pdf].each do |path|
        summary_get(path)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "module_switched_off")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end
  end

  describe "a time-only contributor" do
    let!(:grant_id) do
      post "/api/v1/admin/timekeeping_time_only_grants", params: { user_id: contributor.id, reason: "Owner time for client costing" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.dig("grant", "id")
    end

    before do
      travel_to(guam.local(2026, 12, 3, 18, 0)) do
        [ [ "t1", "2026-12-02", 50 ], [ "t2", "2026-12-03", 25 ], [ "t3", "2026-11-25", 40 ] ].each do |key, date, minutes|
          post "/api/v1/employee/time_only/entries", headers: grant_headers(grant_id),
            params: { action_key: key, work_date: date, minutes: minutes, description: "-Review of client files" }.to_json
          expect(response).to have_http_status(:created), response.body
        end
      end
    end

    it "sees only their own entries on this grant, with no employment or pay data" do
      summary_get("/api/v1/employee/time_only/summary", headers: -> { grant_headers(grant_id) })
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body["worker"]).to eq("name" => "=Owner Hours", "kind" => "time_only")
      expect(body["statuses"]).to eq([ { "key" => "submitted", "label" => "Submitted" } ])
      expect(flat_rows(body)).to eq([ [ "Unassigned", "Uncategorized", "No task", 75 ] ])
      expect(body["totals"]).to include("minutes" => 75, "hours" => "1.25")
      expect(all_keys(body).select { |key| key.split("_").intersect?(%w[rate wage wages gross salary pay ssn tax employee]) }).to be_empty

      # Pay runs aren't theirs to see: the periods are calendar months, not the company's pay periods.
      expect(body["periods"].map { |row| row.values_at("key", "source") }.first(2)).to eq([
        [ "2026-12-01..2026-12-31", "month" ], [ "2026-11-01..2026-11-30", "month" ]
      ])
      expect(body.to_json).not_to include("pay_run", "2026-11-16", "2026-11-29", "2026-12-13")

      summary_get("/api/v1/employee/time_only/summary", headers: -> { grant_headers(grant_id) }, period: "2026-11-01..2026-11-30")
      expect(response.parsed_body.dig("totals", "minutes")).to eq(40)

      summary_get("/api/v1/employee/time_only/summary", headers: -> { grant_headers(grant_id) }, period: "2026-11-16..2026-11-29")
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "never reads pay runs, and records a download audit row for each file" do
      expect(PayPeriod).not_to receive(:where)
      %w[summary summary/csv summary/pdf].each do |path|
        summary_get("/api/v1/employee/time_only/#{path}", headers: -> { grant_headers(grant_id) })
        expect(response).to have_http_status(:ok), response.body
      end
      audits = AuditLog.where(action: "timekeeping_work_summary_downloaded", user_id: contributor.id).order(:id)
      expect(audits.map { |row| row.metadata.slice("format", "period", "total_minutes") }).to eq([
        { "format" => "csv", "period" => "2026-12-01..2026-12-31", "total_minutes" => 75 },
        { "format" => "pdf", "period" => "2026-12-01..2026-12-31", "total_minutes" => 75 }
      ])
    end

    it "downloads matching CSV and PDF totals with the name neutralized" do
      summary_get("/api/v1/employee/time_only/summary/csv", headers: -> { grant_headers(grant_id) })
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body)
      expect(csv.find { |row| row.first == "Worker" }).to eq([ "Worker", "'=Owner Hours" ])
      expect(csv.find { |row| row.first == "Total" }[3..]).to eq([ "75", "1.25", "1.25" ])

      summary_get("/api/v1/employee/time_only/summary/pdf", headers: -> { grant_headers(grant_id) })
      expect(response).to have_http_status(:ok)
      expect(pdf_text(response.body)).to include("=Owner Hours", "Total hours 1.25", "Time for costing only.")
    end

    it "refuses another login's grant, an employee link and a switched-off phone clock" do
      other = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ws_intruder",
        email: "intruder@demo-summary.example")
      %w[/api/v1/employee/time_only/summary /api/v1/employee/time_only/summary/csv /api/v1/employee/time_only/summary/pdf].each do |path|
        summary_get(path, headers: -> { grant_headers(grant_id, other) })
        expect(response).to have_http_status(:not_found)
        expect(response.body).to be_empty
      end
      # The contributor has no employee link, so the employee summary opens nothing.
      summary_get(headers: -> { bearer(contributor.clerk_id, azp: origin).merge("Origin" => origin, "X-Employee-Link-Id" => link.id.to_s) })
      expect(response).to have_http_status(:not_found)

      in_company do
        latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
      end
      summary_get("/api/v1/employee/time_only/summary", headers: -> { grant_headers(grant_id) })
      expect(response).to have_http_status(:not_found)
    end
  end
end
