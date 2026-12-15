# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

RSpec.describe "Timekeeping staff hours report, exports and protected corrections", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor Hours Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-hours-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-hours" })
  end
  let!(:home_company) { create(:company, organization: organization, name: "Hours Home Live Co", payroll_environment: "live") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_hr_admin", email: "admin@demo-hours.example") }
  let!(:owner) do
    create(:user, role: :admin, organization: organization, company: company, name: "Olive Owner", clerk_id: "user_hr_owner",
      email: "owner@demo-hours.example")
  end
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Rita Reviewer", clerk_id: "user_hr_reviewer")
  end
  let!(:outsider) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Otto Outside", clerk_id: "user_hr_outsider")
  end
  let!(:employee) do
    TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@demo-hours.example") }
  end
  let!(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_hr_worker", email: "ana@demo-hours.example") }
  let!(:link) do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:contributor) { create(:user, role: :portal_employee, organization: organization, company: company, name: "Tess Contributor", clerk_id: "user_hr_tess", email: "tess@demo-hours.example") }

  let(:origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:range) { { from: "2026-12-01", to: "2026-12-07" } }

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |k| ENV[k] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "ana@demo-hours.example,tess@demo-hours.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 1, 7, 0))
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
    CompanyAssignment.create!(user: outsider, company: company, granted_by: org_admin)
    refresh_practice_choices!(company)
    setup_review_group!
  end

  def staff_headers(user, target = company)
    { "X-Company-Id" => target.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id))
  end

  def worker_headers
    bearer(worker.clerk_id, azp: origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Employee-Link-Id" => link.id.to_s, "Origin" => origin, "CONTENT_TYPE" => "application/json")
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
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
      params: { review_group_id: @group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    [ reviewer, owner ].each do |user|
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{@group_id}/reviewers", params: { user_id: user.id }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
    end
  end

  def clock_session!(key, in_at, out_at, practice_choice: nil)
    shift_id = nil
    travel_to(in_at) do
      body = { action_key: "#{key}-in", site_id: @site_id, work_category_id: @category_id }
      body[:practice_choice] = practice_choice if practice_choice
      post "/api/v1/employee/clock/in", params: body.to_json, headers: worker_headers
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")
    end
    if out_at
      travel_to(out_at) do
        post "/api/v1/employee/clock/out", params: { action_key: "#{key}-out" }.to_json, headers: worker_headers
        expect(response).to have_http_status(:ok), response.body
      end
    end
    shift_id
  end

  def submit_day_log(key, work_date, lines)
    post "/api/v1/employee/work_lines/day_logs", params: { action_key: key, work_date: work_date, lines: lines }.to_json, headers: worker_headers
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("work_log", "id")
  end

  def alpha_bookkeeping(minutes, **extra)
    { minutes: minutes, client_id: choice_id("client", 2), category_id: choice_id("category", 10) }.merge(extra)
  end

  def internal_meeting(minutes, **extra)
    { minutes: minutes, client_id: choice_id("client", 1), category_id: choice_id("category", 11) }.merge(extra)
  end

  def time_only_entry!(work_date, minutes, description)
    in_company do
      grant = TimekeepingTimeOnlyGrant.find_or_create_by!(company: company, user: contributor, status: "active") do |row|
        row.grant_reason = "Owner costing"
        row.granted_by_user = org_admin
        row.granted_at = Time.current
      end
      TimekeepingTimeOnlyEntry.create!(company: company, grant: grant, user: contributor, work_date: Date.iso8601(work_date), minutes: minutes,
        description: description, action_key: "to-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(32), submitted_at: Time.current)
    end
  end

  # Clock session split across a client, an unsplit session with no
  # category, a Log my day line without a client on the same day, and an
  # open session.
  def seed_period!
    @split_shift = clock_session!("split", guam.local(2026, 12, 2, 8, 0), guam.local(2026, 12, 2, 10, 0))
    travel_to(guam.local(2026, 12, 2, 10, 5)) do
      post "/api/v1/employee/work_lines/splits", params: { shift_id: @split_shift, action_key: "split-1",
                                                          lines: [ alpha_bookkeeping(90), internal_meeting(30) ] }.to_json, headers: worker_headers
      expect(response).to have_http_status(:created), response.body
    end
    @bare_shift = clock_session!("bare", guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 11, 0))
    travel_to(guam.local(2026, 12, 3, 17, 0)) { @day_log = submit_day_log("day-1", "2026-12-03", [ { minutes: 45, description: "Filing" } ]) }
    @open_shift = clock_session!("open", guam.local(2026, 12, 4, 8, 0), nil)
    time_only_entry!("2026-12-03", 60, "Owner review")
  end

  def review_source(shift_id)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(reviewer)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("shift", "source_revision")
  end

  def correct_clock!(shift_id, in_at, out_at, status: :created, **extra)
    travel_to(guam.local(2026, 12, 5, 9, 10)) do
      source = review_source(shift_id)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections", headers: staff_headers(reviewer), params: {
        action_key: "correct-#{shift_id}", corrected_clocked_in_at: in_at.iso8601, corrected_clocked_out_at: out_at.iso8601,
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, reason: "Left an hour early",
        expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
        expected_revision_token: source["revision_token"]
      }.merge(extra).to_json
      expect(response).to have_http_status(status), response.body
    end
  end

  def decide!(shift_id, review_status)
    travel_to(guam.local(2026, 12, 5, 9, 15)) do
      source = review_source(shift_id)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions", headers: staff_headers(reviewer), params: {
        review_status: review_status, reason: "Checked", expected_correction_revision: source["correction_revision"],
        expected_decision_number: source["decision_number"], expected_revision_token: source["revision_token"], action_key: "decide-#{shift_id}"
      }.to_json
      expect(response).to have_http_status(:created), response.body
    end
  end

  # A second review group (Ops Team) with Ben in it, a manager who reviews only that group, and the owner reviewing both groups.
  def setup_ops_group!
    @ben = in_company { create(:employee, company: company, first_name: "Ben", last_name: "Okada", email: "ben@demo-hours.example") }
    @ops_reviewer = create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Gina Ops", clerk_id: "user_hr_ops")
    CompanyAssignment.create!(user: @ops_reviewer, company: company, granted_by: org_admin)
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Ops Team", code: "OPS" }.to_json, headers: staff_headers(org_admin)
    @ops_group_id = response.parsed_body.dig("review_group", "id")
    put "/api/v1/admin/timekeeping_assignments/workers/#{@ben.id}",
      params: { review_group_id: @ops_group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    [ @ops_reviewer, owner ].each do |user|
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{@ops_group_id}/reviewers", params: { user_id: user.id }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
    end
  end

  # A completed session for someone without a phone login, recorded directly.
  def recorded_session!(employee, in_at, out_at, entry_source: "phone", created_at: nil)
    in_company do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      date = in_at.in_time_zone(guam).to_date
      attrs = {
        company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: entry_source,
        clocked_in_at: in_at.utc, clocked_out_at: out_at.utc, clock_in_work_date: date, clock_out_work_date: out_at.in_time_zone(guam).to_date,
        workweek_started_on: date - date.wday, timezone: "Pacific/Guam", worked_seconds: (out_at - in_at).to_i
      }
      attrs[:created_at] = created_at if created_at
      TimekeepingShift.create!(**attrs).id.to_s
    end
  end

  def post_correction(target_kind, target_id, user: reviewer, key: "hr-key-#{SecureRandom.hex(3)}", acknowledged: nil, lines: nil, expected_version: 0)
    body = { target_kind: target_kind, target_id: target_id, action_key: key, expected_version: expected_version, reason: "Client confirmed",
             lines: lines || [ alpha_bookkeeping(target_kind == "day_log" ? 45 : 180) ] }
    body[:export_acknowledged] = acknowledged unless acknowledged.nil?
    post "/api/v1/admin/timekeeping_hours_report/corrections", params: body.to_json, headers: staff_headers(user)
  end

  def post_work_details(path, user: reviewer, key: "wd-key-#{SecureRandom.hex(3)}", acknowledged: nil, lines:, expected_version: 0)
    body = { action_key: key, expected_version: expected_version, reason: "Client confirmed", lines: lines }
    body[:export_acknowledged] = acknowledged unless acknowledged.nil?
    post "/api/v1/admin/timekeeping_work_details/#{path}", params: body.to_json, headers: staff_headers(user)
  end

  def report(user = reviewer, params = range)
    get "/api/v1/admin/timekeeping_hours_report", params: params, headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def export!(kind, user: reviewer, **extra)
    post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: kind).merge(extra).to_json, headers: staff_headers(user)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("export")
  end

  def download(export, user: reviewer)
    get "/api/v1/admin/timekeeping_hours_report/exports/#{export['id']}/download", headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.body
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
  end

  describe "the report" do
    it "covers clock, Log my day and (for owners) time for costing, and flags uncategorized, client-less, overlapping and unresolved time" do
      seed_period!
      body = travel_to(guam.local(2026, 12, 5, 9, 0)) { report }

      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(body).to include("enabled" => true, "reviewer_scope" => true, "time_only_included" => false)
      expect(body["period"]).to include("source" => "custom", "start_date" => "2026-12-01", "end_date" => "2026-12-07")
      data = body.fetch("report")
      rows = data.fetch("rows")
      expect(rows.map { |row| [ row["source"], row["minutes"], row["status"] ] }).to eq([
        [ "clock", 90, "pending" ], [ "clock", 30, "pending" ], [ "clock", 180, "pending" ], [ "day_log", 45, "pending" ]
      ])
      bare = rows.find { |row| row["shift_id"] == @bare_shift }
      expect(bare["flags"]).to eq(%w[uncategorized client_less overlapping unresolved])
      expect(bare["overlap_reasons"]).to eq([ "day_log_and_clock" ])
      day = rows.find { |row| row["source"] == "day_log" }
      expect(day["flags"]).to include("uncategorized", "client_less", "overlapping", "unresolved")
      expect(day["reasons"]).to eq([ "day_log_pending" ])
      split = rows.select { |row| row["shift_id"] == @split_shift }
      expect(split.map { |row| row["flags"] }).to all(eq([ "unresolved" ]))

      totals = data.fetch("totals")
      expect(totals).to include("minutes" => 345, "hours" => "5.75", "open_session_count" => 1, "people_count" => 1)
      expect(totals.dig("by_status", "pending", "minutes")).to eq(345)
      expect(totals["by_flag"].transform_values { |value| value["count"] }).to eq(
        "uncategorized" => 2, "client_less" => 2, "overlapping" => 2, "unresolved" => 5
      )
      expect(data["readiness"]).to eq("draft")
      expect(data.fetch("open_sessions").sole).to include("shift_id" => @open_shift, "reasons" => [ "open_session" ])
      expect(data.fetch("people").sole).to include("key" => "employee:#{employee.id}", "name" => "Ana Cruz", "minutes" => 345, "days" => 2)
      expect(data.fetch("daily").map { |day_row| [ day_row["date"], day_row["minutes"] ] }).to eq([ [ "2026-12-02", 120 ], [ "2026-12-03", 225 ] ])
      expect(data.dig("targets", "shift:#{@bare_shift}")).to include("kind" => "shift", "total_minutes" => 180, "version" => 0,
        "self_review_blocked" => false, "covered_by_export" => false)

      owner_view = travel_to(guam.local(2026, 12, 5, 9, 0)) { report(owner) }
      expect(owner_view["time_only_included"]).to be(true)
      contributor_row = owner_view.dig("report", "rows").find { |row| row["source"] == "time_only" }
      expect(contributor_row).to include("status" => "submitted", "minutes" => 60, "flags" => [])
      expect(owner_view.dig("report", "totals", "minutes")).to eq(405)
    end

    it "lists regular pay periods once (void-and-redo counted once) and refuses an unlisted period or a long range" do
      in_company do
        voided = create(:pay_period, :voided, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29),
          pay_date: Date.new(2026, 12, 4))
        create(:pay_period, company: company, start_date: voided.start_date, end_date: voided.end_date, pay_date: Date.new(2026, 12, 4),
          status: "committed", committed_at: Time.current)
        create(:pay_period, company: company, start_date: Date.new(2026, 11, 30), end_date: Date.new(2026, 12, 13), pay_date: Date.new(2026, 12, 18))
      end

      body = report(reviewer, {})
      expect(body["periods"].map { |row| [ row["key"], row["source"] ] }).to eq([
        [ "2026-11-30..2026-12-13", "pay_run" ], [ "2026-11-16..2026-11-29", "pay_run" ]
      ])
      expect(body.dig("period", "key")).to eq("2026-11-30..2026-12-13")

      get "/api/v1/admin/timekeeping_hours_report", params: { period: "2026-12-01..2026-12-02" }, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_pay_period")
      get "/api/v1/admin/timekeeping_hours_report", params: { from: "2026-09-01", to: "2026-12-07" }, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_range")
    end
  end

  describe "exports" do
    it "saves all four exports from the same report, with checksums of the exact bytes, and the totals agree" do
      seed_period!
      exports = travel_to(guam.local(2026, 12, 5, 9, 0)) do
        %w[payroll_hours_pdf detail_csv summary_csv].map { |kind| export!(kind) } +
          [ export!("timesheet_pdf", person_key: "employee:#{employee.id}") ]
      end
      totals = report.dig("report", "totals")

      exports.each do |export|
        bytes = download(export)
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.headers["X-Content-SHA256"]).to eq(export["content_sha256"])
        expect(Digest::SHA256.hexdigest(bytes)).to eq(export["content_sha256"])
        expect(export.dig("totals", "minutes")).to eq(totals["minutes"])
        expect(export.dig("status", "stale")).to be(false)
        expect(export["reference"]).to match(/\AHR-20261205-[0-9A-F]{10}\z/)
      end

      payroll_pdf, detail, summary, timesheet = exports.map { |export| download(export) }
      expect(pdf_text(payroll_pdf)).to include("Payroll hours", "Ana Cruz 2 5.75 0.00 5.75 0.00 0.00 0.00", exports[0]["reference"])
      expect(pdf_text(payroll_pdf)).to match(/Total 5\.75 0\.00 5\.75 0\.00 0\.00 0\.00 Hours by client/)
      detail_rows = CSV.parse(detail)
      expect(detail_rows.find { |row| row.first == "Total" }[9..10]).to eq([ "345", "5.75" ])
      expect(detail_rows.find { |row| row.first == "Export reference" }[1]).to eq(exports[1]["reference"])
      summary_rows = CSV.parse(summary)
      expect(summary_rows.find { |row| row.first == "Ana Cruz" }[3..4]).to eq([ "345", "5.75" ])
      expect(summary_rows.find { |row| row.first == "Total" }[3..4]).to eq([ "345", "5.75" ])
      expect(pdf_text(timesheet)).to include("Timesheet", "Ana Cruz", "Employee signature", exports[3]["reference"])
      expect(pdf_text(timesheet)).to include("Total hours 5.75", "5.75 0.00 5.75 0.00 0.00 0.00 Day by day", "Total 5.75 Employee signature")
      expect(exports[3]).to include("person_key" => "employee:#{employee.id}", "person_name" => "Ana Cruz")

      in_company do
        expect(TimekeepingHoursReportExport.count).to eq(4)
        expect(AuditLog.where(action: "timekeeping_hours_report_exported").count).to eq(4)
      end
    end

    it "keeps the original export after an authorized correction, marks it stale and explains the new totals" do
      seed_period!
      saved = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv") }
      original = download(saved)

      body = travel_to(guam.local(2026, 12, 5, 9, 30)) { report }
      expect(body.dig("report", "targets", "shift:#{@bare_shift}", "covered_by_export")).to be(true)
      correction = {
        target_kind: "shift", target_id: @bare_shift, action_key: "hr-fix-1", expected_version: 0,
        lines: [ alpha_bookkeeping(120), internal_meeting(60) ]
      }

      travel_to(guam.local(2026, 12, 5, 9, 31)) do
        post "/api/v1/admin/timekeeping_hours_report/corrections", params: correction.merge(reason: "  ").to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_reason")
        expect(response.headers["Cache-Control"]).to include("no-store")

        post "/api/v1/admin/timekeeping_hours_report/corrections", params: correction.merge(reason: "Client confirmed").to_json,
          headers: staff_headers(reviewer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "export_acknowledgement_required", "covered_export_count" => 1)
        expect(response.parsed_body["covered_exports"].sole).to include("reference" => saved["reference"])

        post "/api/v1/admin/timekeeping_hours_report/corrections",
          params: correction.merge(reason: "Client confirmed", export_acknowledged: true).to_json, headers: staff_headers(outsider)
        expect(response).to have_http_status(:forbidden)

        post "/api/v1/admin/timekeeping_hours_report/corrections",
          params: correction.merge(reason: "Client confirmed", export_acknowledged: true).to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body).to include("covered_exports" => [ saved["reference"] ], "export_acknowledged" => true)

        post "/api/v1/admin/timekeeping_hours_report/corrections",
          params: correction.merge(reason: "Client confirmed", export_acknowledged: true).to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      end

      expect(download(saved)).to eq(original)
      body = travel_to(guam.local(2026, 12, 5, 10, 0)) { report }
      bare = body.dig("report", "rows").select { |row| row["shift_id"] == @bare_shift }
      expect(bare.map { |row| [ row["minutes"], row.dig("client", "name") ] }).to eq([ [ 120, "Alpha Co" ], [ 60, "Internal – Cornerstone" ] ])
      status = body.fetch("exports").sole.fetch("status")
      expect(status).to include("stale" => true, "changes_truncated" => false)
      expect(status.dig("saved_totals", "minutes")).to eq(345)
      expect(status.dig("current_totals", "minutes")).to eq(345)
      expect(status.fetch("changes").sole).to include(
        "kind" => "work_details_corrected", "actor" => "Rita Reviewer", "reason" => "Client confirmed", "person" => "Ana Cruz", "work_date" => "2026-12-03"
      )
      expect(body.fetch("exports").sole["content_sha256"]).to eq(saved["content_sha256"])

      in_company do
        audit = AuditLog.where(action: "timekeeping_hours_report_correction").sole
        expect(audit.user_id).to eq(reviewer.id)
        expect(audit.metadata).to include("reason" => "Client confirmed", "export_acknowledged" => true, "covered_export_references" => [ saved["reference"] ],
          "work_date" => "2026-12-03")
        revision = TimekeepingWorkLog.find_by!(shift_id: @bare_shift).revisions.sole
        expect(revision).to have_attributes(author_kind: "reviewer", author_user_id: reviewer.id, reason: "Client confirmed")
        expect(TimekeepingHoursReportExport.find(saved["id"]).content_sha256).to eq(saved["content_sha256"])
      end
    end

    it "explains changed totals with the clock-time correction, review decision and time recorded after the export" do
      seed_period!
      saved = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("summary_csv") }
      correct_clock!(@bare_shift, guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 10, 0), export_acknowledged: true)
      decide!(@split_shift, "approved")
      travel_to(guam.local(2026, 12, 5, 9, 20)) { submit_day_log("day-late", "2026-12-04", [ alpha_bookkeeping(30) ]) }

      status = travel_to(guam.local(2026, 12, 5, 12, 0)) { report }.fetch("exports").sole.fetch("status")
      expect(status).to include("stale" => true)
      expect(status.dig("saved_totals", "minutes")).to eq(345)
      expect(status.dig("current_totals", "minutes")).to eq(315)
      expect(status.dig("delta", "minutes")).to eq(-30)
      expect(status.dig("delta", "by_status", "approved", "minutes")).to eq(120)
      expect(status["changes"].map { |row| row.slice("kind", "actor", "reason", "person", "work_date") }).to eq([
        { "kind" => "clock_time_corrected", "actor" => "Rita Reviewer", "reason" => "Left an hour early", "person" => "Ana Cruz", "work_date" => "2026-12-03" },
        { "kind" => "review_decision", "actor" => "Rita Reviewer", "reason" => "Checked", "person" => "Ana Cruz", "work_date" => "2026-12-02" }
      ])
      expect(status["new_time"]).to eq(
        "clock_sessions" => 0, "recovered_sessions" => 0, "open_sessions" => 0, "worker_splits" => 0, "day_logs" => 1, "time_only_entries" => 0
      )
      expect(status["other_changes_detected"]).to be(false)
      expect(Digest::SHA256.hexdigest(download(saved))).to eq(saved["content_sha256"])
    end
  end

  describe "access" do
    it "fails closed when Phone clock is off, for every endpoint, without caching" do
      in_company do
        latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
      end

      [
        [ :get, "/api/v1/admin/timekeeping_hours_report" ],
        [ :get, "/api/v1/admin/timekeeping_hours_report/exports" ],
        [ :post, "/api/v1/admin/timekeeping_hours_report/exports" ],
        [ :get, "/api/v1/admin/timekeeping_hours_report/exports/1/download" ],
        [ :post, "/api/v1/admin/timekeeping_hours_report/corrections" ]
      ].each do |verb, path|
        public_send(verb, path, params: verb == :post ? { kind: "detail_csv" }.to_json : nil, headers: staff_headers(reviewer))
        expect(response).to have_http_status(:not_found), "#{verb} #{path}"
        expect(response.parsed_body["code"]).to eq("module_switched_off")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end

    it "refuses workers and staff without access, keeps outsiders out of other groups' time, and never caches a refusal" do
      seed_period!
      get "/api/v1/admin/timekeeping_hours_report", params: range, headers: worker_headers.merge("X-Company-Id" => company.id.to_s)
      expect(response.status).to be_in([ 401, 403, 404 ])
      expect(response.headers["Cache-Control"]).to include("no-store")

      unassigned = create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
        clerk_id: "user_hr_unassigned")
      get "/api/v1/admin/timekeeping_hours_report", params: range, headers: staff_headers(unassigned)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to include("no-store")

      body = report(outsider)
      expect(body).to include("reviewer_scope" => false)
      expect(body.dig("report", "rows")).to eq([])
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "detail_csv").to_json, headers: staff_headers(outsider)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
    end

    it "fails closed for a support view session, reads and writes alike, without caching" do
      view_as = staff_headers(reviewer).merge(ViewAsGrant::HEADER => "not-a-live-grant")
      get "/api/v1/admin/timekeeping_hours_report", params: range, headers: view_as
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.headers["Cache-Control"]).to include("no-store")
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "detail_csv").to_json, headers: view_as
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.headers["Cache-Control"]).to include("no-store")
      in_company { expect(TimekeepingHoursReportExport.count).to eq(0) }

      Current.view_as_grant = instance_double(ViewAsGrant)
      expect(Timekeeping::ShiftReview.can_review_company?(user: reviewer, company: company)).to be(false)
    ensure
      Current.view_as_grant = nil
    end

    it "keeps saved exports to reviewers whose scope covers them, and to their own company" do
      seed_period!
      owner_export = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv", user: owner) }
      reviewer_export = travel_to(guam.local(2026, 12, 5, 9, 1)) { export!("summary_csv") }

      get "/api/v1/admin/timekeeping_hours_report/exports/#{owner_export['id']}/download", headers: staff_headers(reviewer)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/admin/timekeeping_hours_report/exports", headers: staff_headers(reviewer)
      expect(response.parsed_body["exports"].map { |row| row["reference"] }).to eq([ reviewer_export["reference"] ])
      get "/api/v1/admin/timekeeping_hours_report/exports", headers: staff_headers(owner)
      expect(response.parsed_body["exports"].map { |row| row["reference"] }).to eq([ reviewer_export["reference"], owner_export["reference"] ])

      other = demo_company_for(organization, "other-hours")
      enable_phone_clock!(other)
      CompanyAssignment.create!(user: reviewer, company: other, granted_by: org_admin)
      get "/api/v1/admin/timekeeping_hours_report/exports/#{reviewer_export['id']}/download", headers: staff_headers(reviewer, other)
      expect(response.status).to be_in([ 403, 404 ])
    end

    it "requires a known person for a timesheet and a known export kind" do
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "everything").to_json, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_export_kind")
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "timesheet_pdf", person_key: "everyone").to_json,
        headers: staff_headers(reviewer)
      expect(response.parsed_body["code"]).to eq("person_required")
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "timesheet_pdf", person_key: "employee:999999").to_json,
        headers: staff_headers(reviewer)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("person_not_found")
    end
  end
  describe "protecting exported time on every route that can change it" do
    before { seed_period! }

    def save_export!(user: reviewer, kind: "detail_csv", **extra)
      travel_to(guam.local(2026, 12, 5, 9, 0)) { export!(kind, user: user, **extra) }
    end

    it "names covering group exports for client corrections without disclosing staff or time-only details" do
      ENV[DemoOutbound::ENV_KEY] += ",client@demo-hours.example"
      manager = create(:user, role: :client, client_access_level: "manager", company: company, organization: organization,
        email: "client@demo-hours.example", clerk_id: "user_hr_client")
      CompanyAssignment.create!(user: manager, company: company)
      saved = save_export!
      private_export = save_export!(user: owner, kind: "summary_csv")
      travel_to(guam.local(2026, 12, 5, 9, 10)) do
        path = "/api/v1/client/timekeeping_reviews/shifts/#{@bare_shift}"
        get path, headers: staff_headers(manager)
        source = response.parsed_body.fetch("shift").fetch("source_revision")
        body = { action_key: "client-export-fix", reason: "Left early", corrected_clocked_in_at: guam.local(2026, 12, 3, 8).iso8601,
          corrected_clocked_out_at: guam.local(2026, 12, 3, 10).iso8601, expected_correction_revision: source.fetch("correction_revision"),
          expected_decision_number: source.fetch("decision_number"), expected_revision_token: source.fetch("revision_token") }
        post "#{path}/corrections", params: body.to_json, headers: staff_headers(manager)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "export_acknowledgement_required", "covered_export_count" => 1)
        expect(response.parsed_body.fetch("covered_exports").sole).to eq(
          saved.slice("reference", "kind", "kind_label").merge("period" => saved.fetch("period").slice("start_date", "end_date"))
        )
        expect(response.body).not_to include(private_export.fetch("reference"))

        post "#{path}/corrections", params: body.merge(export_acknowledged: true).to_json, headers: staff_headers(manager)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.fetch("correction")).to include("review_group_id" => @group_id)
        expect(response.body).not_to include(private_export.fetch("reference"))
        in_company do
          audit = AuditLog.find_by!(company: company, user: manager, action: "timekeeping_shift_review#correct")
          expect(audit.metadata.fetch("covered_export_references")).to contain_exactly(saved["reference"], private_export["reference"])
        end
      end
    end

    it "requires acknowledgement on the work details routes too, for a session and for a Log my day" do
      saved = save_export!
      travel_to(guam.local(2026, 12, 5, 9, 30)) do
        path = "shifts/#{@bare_shift}/lines"
        lines = [ alpha_bookkeeping(120), internal_meeting(60) ]
        post_work_details(path, lines: lines)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "export_acknowledgement_required", "covered_export_count" => 1)
        expect(response.parsed_body["covered_exports"].sole).to include("reference" => saved["reference"])
        post_work_details(path, lines: lines, acknowledged: false)
        expect(response).to have_http_status(:unprocessable_content)
        post_work_details(path, lines: lines, acknowledged: true)
        expect(response).to have_http_status(:created), response.body

        post_work_details("day_logs/#{@day_log}/lines", lines: [ alpha_bookkeeping(45) ], expected_version: 1)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("export_acknowledgement_required")
        post_work_details("day_logs/#{@day_log}/lines", lines: [ alpha_bookkeeping(45) ], acknowledged: true, expected_version: 1)
        expect(response).to have_http_status(:created), response.body
      end

      in_company do
        audits = AuditLog.where(action: "timekeeping_work_lines_corrected")
        expect(audits.count).to eq(2)
        expect(audits.map { |row| row.metadata.values_at("export_acknowledged", "covered_export_references") }.uniq).to eq([ [ true, [ saved["reference"] ] ] ])
        expect(TimekeepingHoursReportExport.find(saved["id"]).content_sha256).to eq(saved["content_sha256"])
      end
    end

    it "requires acknowledgement for a clock-time correction, and records it on the correction" do
      saved = save_export!
      correct_clock!(@bare_shift, guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 10, 0), status: :unprocessable_content)
      expect(response.parsed_body).to include("code" => "export_acknowledgement_required", "covered_export_count" => 1)
      correct_clock!(@bare_shift, guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 10, 0), export_acknowledged: false, status: :unprocessable_content)
      correct_clock!(@bare_shift, guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 10, 0), export_acknowledged: true)
      in_company do
        audit = AuditLog.find_by!(action: "timekeeping_shift_review#correct", record_type: "TimekeepingShiftCorrection")
        expect(audit.metadata).to include("export_acknowledged" => true, "covered_export_references" => [ saved["reference"] ])
      end
    end

    it "corrects an unexported period without acknowledgement" do
      correct_clock!(@bare_shift, guam.local(2026, 12, 3, 8, 0), guam.local(2026, 12, 3, 10, 0))
      post_work_details("day_logs/#{@day_log}/lines", lines: [ alpha_bookkeeping(45) ], expected_version: 1)
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses a worker's own split of an exported session, and still replays a split made earlier" do
      saved = save_export!
      travel_to(guam.local(2026, 12, 5, 10, 0)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: @bare_shift, action_key: "split-bare", lines: [ alpha_bookkeeping(120), internal_meeting(60) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("shift_in_saved_export")
        expect(response.parsed_body["error"]).to include("reviewer")
        expect(response.body).not_to include(saved["reference"])

        post "/api/v1/employee/work_lines/splits", params: { shift_id: @split_shift, action_key: "split-1", lines: [ alpha_bookkeeping(90), internal_meeting(30) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      end
      in_company { expect(TimekeepingWorkLog.where(shift_id: @bare_shift)).to be_empty }
    end

    it "replays a completed correction even after an export was saved, and answers self-review with 403 before asking for acknowledgement" do
      key = "hr-replay-1"
      lines = [ alpha_bookkeeping(120), internal_meeting(60) ]
      travel_to(guam.local(2026, 12, 5, 8, 0)) do
        post_correction("shift", @bare_shift, key: key, lines: lines)
        expect(response).to have_http_status(:created), response.body
        post_work_details("day_logs/#{@day_log}/lines", key: "wd-replay-1", lines: [ alpha_bookkeeping(45) ], expected_version: 1)
        expect(response).to have_http_status(:created), response.body
      end
      save_export!
      travel_to(guam.local(2026, 12, 5, 9, 30)) do
        post_correction("shift", @bare_shift, key: key, lines: lines)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        post_work_details("day_logs/#{@day_log}/lines", key: "wd-replay-1", lines: [ alpha_bookkeeping(45) ], expected_version: 1)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        post_correction("shift", @bare_shift, key: "hr-replay-2", lines: [ internal_meeting(180) ], expected_version: 1)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("export_acknowledgement_required")

        sam = in_company { create(:employee, company: company, first_name: "Sam", last_name: "Self", email: "sam@demo-hours.example") }
        put "/api/v1/admin/timekeeping_assignments/workers/#{sam.id}",
          params: { review_group_id: @group_id, site_ids: [ @site_id ], primary_site_id: @site_id, work_category_ids: [ @category_id ] }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:ok), response.body
        in_company { EmployeeAccountLink.create!(company: company, employee: sam, user: reviewer, status: "active", activated_at: 2.days.ago) }
        own = recorded_session!(sam, guam.local(2026, 12, 2, 8), guam.local(2026, 12, 2, 12))
        post_correction("shift", own, lines: [ alpha_bookkeeping(240) ])
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")
        post_work_details("shifts/#{own}/lines", lines: [ alpha_bookkeeping(240) ])
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")
      end
    end

    it "keeps another group's or another person's export from flagging, blocking or being named to a reviewer who cannot see it" do
      setup_ops_group!
      recorded_session!(@ben, guam.local(2026, 12, 2, 8), guam.local(2026, 12, 2, 12))
      ops_export = save_export!(user: @ops_reviewer, kind: "payroll_hours_pdf")
      ben_timesheet = save_export!(user: owner, kind: "timesheet_pdf", person_key: "employee:#{@ben.id}")
      expect(ops_export).to include("kind" => "payroll_hours_pdf")
      expect(ben_timesheet).to include("person_key" => "employee:#{@ben.id}")

      body = travel_to(guam.local(2026, 12, 5, 9, 30)) { report }
      expect(body.dig("report", "targets").values.map { |target| target["covered_by_export"] }).to all(be(false))
      expect(body.dig("report", "targets").values.map { |target| target.key?("review_group_id") }).to all(be(false))
      travel_to(guam.local(2026, 12, 5, 9, 31)) do
        post "/api/v1/employee/work_lines/splits", params: { shift_id: @bare_shift, action_key: "split-bare", lines: [ alpha_bookkeeping(120), internal_meeting(60) ] }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body
        post_correction("shift", @bare_shift, lines: [ alpha_bookkeeping(60), internal_meeting(120) ], expected_version: 1)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body).to include("covered_exports" => [], "export_acknowledged" => false)
      end
      in_company { expect(AuditLog.where(action: "timekeeping_hours_report_correction").sole.metadata).to include("covered_export_ids" => [], "export_acknowledged" => false) }
    end

    it "names only the exports a reviewer can see when a wider export covers their time, and keeps the full list in the audit log" do
      setup_ops_group!
      wide = save_export!(user: owner, kind: "summary_csv")
      narrow = travel_to(guam.local(2026, 12, 5, 9, 1)) { export!("detail_csv") }

      travel_to(guam.local(2026, 12, 5, 9, 30)) do
        post_correction("shift", @bare_shift, lines: [ alpha_bookkeeping(120), internal_meeting(60) ])
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "export_acknowledgement_required", "covered_export_count" => 1)
        expect(response.parsed_body["covered_exports"].map { |row| row["reference"] }).to eq([ narrow["reference"] ])
        expect(response.body).not_to include(wide["reference"])

        post_correction("shift", @bare_shift, key: "hr-wide", acknowledged: true, lines: [ alpha_bookkeeping(120), internal_meeting(60) ])
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["covered_exports"]).to eq([ narrow["reference"] ])
        expect(response.body).not_to include(wide["reference"])
      end
      in_company do
        metadata = AuditLog.where(action: "timekeeping_hours_report_correction").sole.metadata
        expect(metadata["covered_export_references"]).to contain_exactly(wide["reference"], narrow["reference"])
      end
    end

    it "does not let a manager export a timesheet for someone outside their groups or for a time-only contributor" do
      setup_ops_group!
      time_only_entry!("2026-12-03", 30, "Costing")
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "timesheet_pdf", person_key: "employee:#{@ben.id}").to_json,
        headers: staff_headers(reviewer)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("person_not_found")
      post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "timesheet_pdf", person_key: "contributor:#{contributor.id}").to_json,
        headers: staff_headers(reviewer)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("person_not_found")
      in_company { expect(TimekeepingHoursReportExport.count).to eq(0) }
    end
  end

  describe "saving the same export again" do
    before { seed_period! }

    it "returns the export already saved for unchanged time, and saves a new one once the time changes" do
      first = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv") }
      travel_to(guam.local(2026, 12, 5, 9, 5)) do
        post "/api/v1/admin/timekeeping_hours_report/exports", params: range.merge(kind: "detail_csv").to_json, headers: staff_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        again = response.parsed_body
        expect(again).to include("reused" => true)
        expect(again["export"]).to include("id" => first["id"], "reference" => first["reference"], "content_sha256" => first["content_sha256"])
        expect(again.dig("export", "status", "stale")).to be(false)
      end
      other_kind = travel_to(guam.local(2026, 12, 5, 9, 6)) { export!("summary_csv") }
      expect(other_kind["id"]).not_to eq(first["id"])
      in_company do
        expect(TimekeepingHoursReportExport.count).to eq(2)
        expect(AuditLog.where(action: "timekeeping_hours_report_exported").count).to eq(2)
      end

      travel_to(guam.local(2026, 12, 5, 9, 10)) { submit_day_log("day-more", "2026-12-04", [ alpha_bookkeeping(30) ]) }
      changed = travel_to(guam.local(2026, 12, 5, 9, 11)) { export!("detail_csv") }
      expect(changed["id"]).not_to eq(first["id"])
      expect(response.parsed_body["reused"]).to be(false)
      in_company { expect(TimekeepingHoursReportExport.count).to eq(3) }
    end

    it "keeps a person's timesheet and a different scope apart" do
      first = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("timesheet_pdf", person_key: "employee:#{employee.id}") }
      owner_copy = travel_to(guam.local(2026, 12, 5, 9, 1)) { export!("timesheet_pdf", person_key: "employee:#{employee.id}", user: owner) }
      expect(owner_copy["id"]).not_to eq(first["id"])
    end
  end

  describe "what changed after an export" do
    before { seed_period! }

    it "counts a session recovered after the export, however far back it says it was worked" do
      saved = travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv") }
      travel_to(guam.local(2026, 12, 5, 10, 0)) do
        recorded_session!(employee, guam.local(2026, 12, 1, 8), guam.local(2026, 12, 1, 9), entry_source: "manual_recovery", created_at: Time.current)
      end
      status = travel_to(guam.local(2026, 12, 5, 12, 0)) { report }.fetch("exports").sole.fetch("status")
      expect(status).to include("stale" => true, "other_changes_detected" => false)
      expect(status["new_time"]).to include("recovered_sessions" => 1, "clock_sessions" => 0)
      expect(saved["id"]).to eq(response.parsed_body["exports"].sole["id"])
    end

    it "counts a session opened after the export" do
      setup_ops_group!
      travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv", user: owner) }
      in_company do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: @ben.id)
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation, status: "working", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 5, 11, 0).utc, clock_in_work_date: Date.new(2026, 12, 5), workweek_started_on: Date.new(2026, 11, 29),
          timezone: "Pacific/Guam", created_at: guam.local(2026, 12, 5, 11, 0)
        )
      end
      status = travel_to(guam.local(2026, 12, 5, 12, 0)) { report(owner) }.fetch("exports").sole.fetch("status")
      expect(status["new_time"]).to include("open_sessions" => 1)
      expect(status["other_changes_detected"]).to be(false)
    end

    it "says so when time differs but nothing listed explains it" do
      travel_to(guam.local(2026, 12, 5, 9, 0)) { export!("detail_csv") }
      # A correction recorded (by its own timestamp) before the export, written after it.
      in_company do
        shift = TimekeepingShift.find(@bare_shift)
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: employee.id, shift: shift, module_switch: activation,
          review_group_id: @group_id, actor_user: reviewer, revision_number: 1, corrected_clocked_in_at: guam.local(2026, 12, 3, 8).utc,
          corrected_clocked_out_at: guam.local(2026, 12, 3, 9).utc, corrected_clock_in_work_date: Date.new(2026, 12, 3),
          corrected_clock_out_work_date: Date.new(2026, 12, 3), corrected_workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 3600, reason: "Backdated",
          action_key: "backdated-1", request_fingerprint: "e" * 64, recorded_at: guam.local(2026, 12, 4, 9)
        )
      end
      status = travel_to(guam.local(2026, 12, 5, 12, 0)) { report }.fetch("exports").sole.fetch("status")
      expect(status).to include("stale" => true, "changes" => [], "other_changes_detected" => true)
    end
  end
end
