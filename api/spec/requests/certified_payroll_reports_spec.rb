# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5: the weekly reports screen's API.
# Dark: 403 module_off until the demo-only switch is open. With it open, the
# J2 week is committed, listed as ready, built as report #1 and shown with its
# snapshot. Synthetic data only.
RSpec.describe "Certified payroll weekly reports", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_reports_admin")
  end
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:base) { "/api/v1/admin/certified_payroll/reports" }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  def headers(user = admin)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def commit_j2_week!
    run = weekly_run!(company)
    certified_entries!(run, worker, admin, [
      [ "2026-06-08", "8", project, j2.fetch(:laborer) ], [ "2026-06-09", "8", project, j2.fetch(:laborer) ],
      [ "2026-06-10", "4", project, j2.fetch(:laborer), { sequence_in_day: 1, start_time: "07:00" } ],
      [ "2026-06-10", "4", project, j2.fetch(:carpenter), { sequence_in_day: 2, start_time: "11:00" } ],
      [ "2026-06-11", "8", project, j2.fetch(:carpenter) ], [ "2026-06-12", "4", project, j2.fetch(:carpenter), { sequence_in_day: 1 } ],
      [ "2026-06-12", "6", nil, nil, { sequence_in_day: 2 } ], [ "2026-06-13", "4", nil, nil ]
    ])
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
  end

  it "answers 403 module_off on every endpoint while the switch is off and writes nothing" do
    project
    [ [ :get, base, {} ], [ :post, base, { project_id: project.id, week_starting_on: "2026-06-07" } ] ].each do |verb, path, body|
      send(verb, path, params: body, headers: headers, as: :json)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    end
    expect(CertifiedPayrollReport.count).to eq(0)
  end

  describe "a far-future week with certified work" do
    before { open_certified_switch!(company, admin) }

    it "lists the weeks at once" do
      project.update!(requires_no_work_reports: true, starts_on: nil)
      far = Date.new(9999, 6, 1) - Date.new(9999, 6, 1).wday
      run = weekly_run!(company, far.iso8601, (far + 6).iso8601, (far + 11).iso8601)
      certified_entries!(run, worker, admin, [ [ (far + 1).iso8601, 8, project, j2.fetch(:carpenter) ] ])

      expect(week_scans { get base, params: { project_id: project.id }, headers: headers }).to be < week_scan_budget
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["weeks"].map { |week| [ week["week_starting_on"], week["state"] ] }).to eq([ [ far.iso8601, "waiting" ] ])
    end

    # A 9999 run can't be committed (no verified IRS tables for that pay year), so the far week's builder is stubbed
    # as committed work: GET /reports then reaches the earlier-unended wait and its bounded scan.
    it "lists a committed week in 9999 at once, waiting on the unended start week" do
      project.update!(requires_no_work_reports: true, starts_on: Date.new(2027, 1, 3))
      far = Date.new(9999, 6, 1) - Date.new(9999, 6, 1).wday
      allow(CertifiedPayroll::ReportBuilder).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options).tap do |builder|
          next unless options[:week_starting_on].to_s == far.iso8601

          allow(builder).to receive_messages(pending_runs: [], work?: true, correction_problem: nil)
        end
      end
      run = weekly_run!(company, far.iso8601, (far + 6).iso8601, (far + 11).iso8601)
      certified_entries!(run, worker, admin, [ [ (far + 1).iso8601, 8, project, j2.fetch(:carpenter) ] ])

      expect(week_scans { get base, params: { project_id: project.id }, headers: headers }).to be < week_scan_budget
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["weeks"].find { |week| week["week_starting_on"] == far.iso8601 }).to include(
        "state" => "waiting_on_earlier", "message" => a_string_including("January 3, 2027"))
    end
  end

  describe "a late report and the Final box" do
    before { open_certified_switch!(company, admin) }

    it "refuses Final on a late report, and names the report that blocks the Final box by week, not by number" do
      later_run = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(later_run, worker, admin, [ [ "2026-06-15", "8", project, j2.fetch(:carpenter) ] ])
      certified_calculate!(later_run, worker)
      certified_commit!(later_run, admin)
      post base, params: { project_id: project.id, week_starting_on: "2026-06-14" }, headers: headers, as: :json
      first = response.parsed_body.fetch("report")

      commit_j2_week!
      post base, params: { project_id: project.id, week_starting_on: "2026-06-07", final_report: true }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["error"] ])
        .to eq([ 409, "Report #1 covers a later week, so this one can't be the Final report." ])
      post base, params: { project_id: project.id, week_starting_on: "2026-06-07" }, headers: headers, as: :json
      late = response.parsed_body.fetch("report")
      expect(late).to include("label" => "#2", "late_after_report_id" => first["id"],
        "late_note" => "Late report for the week of June 7, 2026, submitted after report #1.")

      get "#{base}/#{first['id']}", headers: headers
      expect(response.parsed_body.fetch("report")).to include("later_report_label" => nil)
      get "#{base}/#{late['id']}", headers: headers
      expect(response.parsed_body.fetch("report")).to include("later_report_label" => "#1")
    end
  end

  describe "with the switch open on a demo company" do
    before do
      open_certified_switch!(company, admin)
      commit_j2_week!
    end

    it "lists the week as ready, builds report #1 with two rows for the split worker, and shows its snapshot" do
      get base, params: { project_id: project.id }, headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["weeks"]).to eq([
        { "week_starting_on" => "2026-06-07", "week_ending_on" => "2026-06-13", "first_day" => "2026-06-07", "last_day" => "2026-06-13",
          "partial" => false, "held_ranges" => [ { "start" => "2026-06-07", "end" => "2026-06-13" } ], "state" => "ready", "message" => nil,
          "report_id" => nil, "report_label" => nil }
      ])
      expect(response.parsed_body["project"]).to include("code" => "PROJ-A", "next_payroll_sequence_number" => 1)

      post base, params: { project_id: project.id, week_starting_on: "2026-06-07" }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      report = response.parsed_body.fetch("report")
      expect(report).to include("label" => "#1", "status" => "draft", "no_work_performed" => false, "stale" => false)
      expect(report.dig("snapshot", "rows").map { |row| [ row["classification_code"], row["st_hours"], row["project_gross"] ] })
        .to eq([ [ "LAB", "20.0000", "300.00" ], [ "CARP", "16.0000", "299.68" ] ])
      expect(report.dig("snapshot", "workers", 0, "all_work", "gross")).to eq("797.27")

      post "#{base}/#{report['id']}/ready", headers: headers, as: :json
      expect([ response.status, response.parsed_body["error"] ]).to eq([ 422, "Reload the report and try again." ])
      post "#{base}/#{report['id']}/ready", params: { version: report["version"] }, headers: headers, as: :json
      ready = response.parsed_body.fetch("report")
      expect(ready["status"]).to eq("ready_for_signature")
      patch "#{base}/#{report['id']}", params: { final_report: true, version: ready["version"] }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["error"] ]).to eq([ 409, "Only a draft report can change its Final box." ])
      post "#{base}/#{report['id']}/reopen", params: { version: ready["version"] }, headers: headers, as: :json
      reopened = response.parsed_body.fetch("report")
      patch "#{base}/#{report['id']}", params: { final_report: true, version: reopened["version"] }, headers: headers, as: :json
      expect(response.parsed_body.dig("report", "final_report")).to be(true)

      get "#{base}/#{report['id']}", headers: headers
      expect(response.parsed_body.dig("report", "snapshot_sha256")).to eq(report["snapshot_sha256"])
    end

    it "revises a signed report by kind (CP-1.8b): labels with amounts unchanged, and refuses anything that isn't a label" do
      post base, params: { project_id: project.id, week_starting_on: "2026-06-07" }, headers: headers, as: :json
      report = CertifiedPayrollReport.find(response.parsed_body.dig("report", "id"))
      report = ready_report!(report, admin)
      sign_report_directly!(report, admin)
      labels = { classifications: [ { classification_id: j2.fetch(:laborer).id, code: "LAB-1", name: "Laborer (Group 1)" } ] }

      post "#{base}/#{report.id}/revise", params: { reason: "Pay", version: report.reload.version }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["error"] ]).to eq([ 409, CertifiedPayroll::Reports::AMOUNTS_UNCHANGED ])
      post "#{base}/#{report.id}/revise", params: { reason: "Labels", kind: "non_money", version: report.version,
        labels: { classifications: [ { classification_id: j2.fetch(:laborer).id, project_gross: "1.00" } ] } }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["error"] ]).to eq([ 422, "Only labels change in this revision: project_gross isn't a label." ])
      expect(report.reload.status).to eq("signed")

      post "#{base}/#{report.id}/revise", params: { reason: "Wrong classification label", kind: "non_money", version: report.version,
        labels: labels }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      revision = response.parsed_body.fetch("report")
      expect(revision).to include("label" => "#1 (Revision 1)", "status" => "draft", "revision_kind" => "non_money", "correction_notice" => nil,
        "revision_note" => "Revised report: revision 1 of payroll #1 replaces revision 0. Labels or the statement were corrected; amounts are unchanged.",
        "stale" => false)
      expect(revision.dig("snapshot", "rows").map { |row| [ row["classification_code"], row["project_gross"] ] })
        .to eq([ [ "LAB-1", "300.00" ], [ "CARP", "299.68" ] ])
      expect(revision.dig("snapshot", "workers", 0, "all_work", "gross")).to eq("797.27")

      get "#{base}/#{revision['id']}/pdf", headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      get base, params: { project_id: project.id }, headers: headers
      expect(response.parsed_body["reports"].map { |row| [ row["label"], row["status"], row["revision_kind"] ] })
        .to eq([ [ "#1 (Revision 1)", "draft", "non_money" ], [ "#1", "superseded", nil ] ])
    end

    it "answers 403 to staff without payroll operations and to client users, and writes nothing" do
      # A time supervisor is staff without payroll operations; the role needs the phone clock on.
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      DemoEmailApproval.create!(company: company, email: "sam.supervisor@demo-clock.example", source: "admin_added", created_by: admin)
      supervisor = create(:user, company: company, organization: setup.fetch(:organization), role: "time_supervisor",
        email: "sam.supervisor@demo-clock.example", clerk_id: "user_reports_supervisor")
      DemoEmailApproval.create!(company: company, email: "carla.client@demo-clock.example", source: "admin_added", created_by: admin)
      client = create(:user, role: :client, client_access_level: "manager", organization: setup.fetch(:organization), company: company,
        email: "carla.client@demo-clock.example", clerk_id: "user_reports_client")

      [ supervisor, client ].each do |user|
        get base, params: { project_id: project.id }, headers: headers(user)
        expect(response.status).to be_in([ 401, 403 ]), -> { "#{user.role}: #{response.status}" }
        expect(response.parsed_body).not_to have_key("weeks")
        post base, params: { project_id: project.id, week_starting_on: "2026-06-07" }, headers: headers(user), as: :json
        expect(response.status).to be_in([ 401, 403 ]), -> { "#{user.role}: #{response.status}" }
      end
      expect(CertifiedPayrollReport.count).to eq(0)
    end

    it "answers 404 for another company's project or report" do
      other = create(:company, organization: setup.fetch(:organization), demo: true)
      other_project = CertifiedPayrollProject.create!(company: other, code: "PROJ-X", name: "Other", contractor_role: "prime", created_by: admin)
      other_report = raw_certified_report!(company: other, project: other_project, actor: admin)

      get base, params: { project_id: other_project.id }, headers: headers
      expect(response).to have_http_status(:not_found)
      post base, params: { project_id: other_project.id, week_starting_on: "2026-06-07" }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      get "#{base}/#{other_report.id}", headers: headers
      expect(response).to have_http_status(:not_found)
      post "#{base}/#{other_report.id}/rebuild", headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(CertifiedPayrollReport.where(company_id: company.id).count).to eq(0)
      expect(other_report.reload.snapshot_sha256).to eq("a" * 64)
    end

    it "refuses an action on a report that changed since the operator opened it" do
      post base, params: { project_id: project.id, week_starting_on: "2026-06-07" }, headers: headers, as: :json
      seen = response.parsed_body.fetch("report")
      # Someone else marks it Final in between.
      CertifiedPayroll::Reports.set_final!(report: CertifiedPayrollReport.find(seen["id"]), final_report: true, actor: admin)

      [ [ :post, "#{base}/#{seen['id']}/ready", {} ], [ :patch, "#{base}/#{seen['id']}", { final_report: false } ] ].each do |verb, path, body|
        send(verb, path, params: body.merge(version: seen["version"]), headers: headers, as: :json)
        expect([ response.status, response.parsed_body["error"] ]).to eq([ 409, "This report changed since you opened it. Review it again." ])
      end
      expect(CertifiedPayrollReport.find(seen["id"])).to have_attributes(status: "draft", final_report: true)
    end

    it "explains a refusal in plain words" do
      post base, params: { project_id: project.id, week_starting_on: "2026-06-14" }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("Report the week of June 7, 2026 first, so report numbers stay in week order.")
    end
  end
end
