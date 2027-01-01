# frozen_string_literal: true

require "rails_helper"
require "pdf-reader"

# docs/certified-payroll/BUILD_PLAN.md CP-1.6: downloading a weekly report on
# Form WH-347. Same access as viewing the report, dark behind the module
# switch, audit-logged without worker data. Synthetic data only.
RSpec.describe "Certified payroll report WH-347 download", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_wh347_admin")
  end
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:base) { "/api/v1/admin/certified_payroll/reports" }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  def headers(user = admin)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def build_j2_report!
    run = weekly_run!(company)
    certified_entries!(run, worker, admin, [
      [ "2026-06-08", "8", project, j2.fetch(:laborer) ], [ "2026-06-09", "8", project, j2.fetch(:laborer) ],
      [ "2026-06-10", "4", project, j2.fetch(:carpenter) ], [ "2026-06-11", "8", project, j2.fetch(:carpenter) ]
    ])
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: "2026-06-07", final_report: false, actor: admin)
  end

  it "answers 403 module_off while the switch is off" do
    open_certified_switch!(company, admin)
    report = build_j2_report!
    close_certified_switch!(company, admin)

    get "#{base}/#{report.id}/pdf", headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    expect(AuditLog.where(action: "certified_payroll_report#download_pdf").count).to eq(0)
  end

  describe "with the switch on" do
    before { open_certified_switch!(company, admin) }

    it "sends the DRAFT WH-347 and audit-logs the download with digests only" do
      report = build_j2_report!
      worker.update_columns(address_line1: "77 Quiet Lagoon Rd", phone: "671-555-0142", email: "worker.sample@example.test")

      get "#{base}/#{report.id}/pdf", headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Content-Disposition"]).to include("attachment", "WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_DRAFT.pdf")
      reader = PDF::Reader.new(StringIO.new(response.body))
      expect(reader.page_count).to eq(2)
      text = reader.pages.map { |page| page.runs(merge: true).map(&:text).join("\n") }.join("\n")
      expect(text).to include("DRAFT", "XXX-XX-#{worker.ssn_last_four}")
      expect(text).not_to include("Quiet Lagoon", "555-0142", "worker.sample")

      log = AuditLog.where(action: "certified_payroll_report#download_pdf").sole
      expect(log.record_id).to eq(report.id)
      expect(log.metadata).to include("format" => "wh347_2025_01", "watermark" => "DRAFT", "pages" => 2,
        "snapshot_sha256" => report.snapshot_sha256, "pdf_sha256" => Digest::SHA256.hexdigest(response.body))
      # Record IDs, times and the two digests can hold any four digits by chance, so they're left out.
      logged = log.attributes.reject { |name, _| name == "id" || name.end_with?("_id", "_at") }.to_json.gsub(/\b\h{64}\b/, "digest")
      expect(logged).to include("wh347_2025_01", "digest")
      [ worker.first_name, worker.last_name, worker.ssn_last_four, "Quiet Lagoon", "555-0142", "worker.sample" ].each do |value|
        expect(logged).not_to include(value)
      end

      get "#{base}/#{report.id}", headers: headers
      expect(response.parsed_body.dig("report", "pdf_format")).to eq("wh347_2025_01")
    end

    it "answers 403 to staff without payroll operations and to client users, like viewing the report" do
      report = build_j2_report!
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      DemoEmailApproval.create!(company: company, email: "sam.supervisor@demo-clock.example", source: "admin_added", created_by: admin)
      supervisor = create(:user, company: company, organization: setup.fetch(:organization), role: "time_supervisor",
        email: "sam.supervisor@demo-clock.example", clerk_id: "user_wh347_supervisor")
      DemoEmailApproval.create!(company: company, email: "carla.client@demo-clock.example", source: "admin_added", created_by: admin)
      client = create(:user, role: :client, client_access_level: "manager", organization: setup.fetch(:organization), company: company,
        email: "carla.client@demo-clock.example", clerk_id: "user_wh347_client")

      [ supervisor, client ].each do |user|
        get "#{base}/#{report.id}", headers: headers(user)
        viewing = response.status
        get "#{base}/#{report.id}/pdf", headers: headers(user)
        expect(response.status).to be_in([ 401, 403 ]), -> { "#{user.role}: #{response.status}" }
        expect(response.status).to eq(viewing)
        expect(response.media_type).not_to eq("application/pdf")
      end
      expect(AuditLog.where(action: "certified_payroll_report#download_pdf").count).to eq(0)
    end

    it "refuses a report built before the WH-347's fields were frozen, asking for a rebuild, and says so in the report JSON" do
      old_snapshot = { "schema_version" => 1, "no_work_performed" => false, "company_name" => company.name,
                       "project" => { "code" => project.code, "name" => project.name }, "week_starting_on" => "2026-06-07",
                       "week_ending_on" => "2026-06-13", "rows" => [],
                       "workers" => [ { "employee_id" => worker.id, "worker_name" => "Sample", "worker_identifier" => "Employee #{worker.id}" } ] }
      report = raw_certified_report!(company: company, project: project, actor: admin, week: Date.new(2026, 5, 31), number: 9,
        calculation_snapshot: old_snapshot)

      get "#{base}/#{report.id}/pdf", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.media_type).to eq("application/json")
      expect(response.parsed_body).to include("code" => "snapshot_outdated")
      expect(response.parsed_body["error"]).to include("Rebuild this report to download the WH-347")
      expect(response.body).not_to include("Employee #{worker.id}")
      expect(AuditLog.where(action: "certified_payroll_report#download_pdf").count).to eq(0)
      expect(report.reload.calculation_snapshot).to eq(old_snapshot) # nothing was recalculated

      get "#{base}/#{report.id}", headers: headers
      expect(response.parsed_body.dig("report", "pdf_unavailable_reason")).to include("Rebuild this report to download the WH-347")

      current = build_j2_report!
      get "#{base}/#{current.id}", headers: headers
      expect(response.parsed_body.dig("report", "pdf_unavailable_reason")).to be_nil
    end

    it "answers 404 for another company's report" do
      other = create(:company, organization: setup.fetch(:organization), demo: true)
      other_project = CertifiedPayrollProject.create!(company: other, code: "PROJ-X", name: "Other", contractor_role: "prime", created_by: admin)
      other_report = raw_certified_report!(company: other, project: other_project, actor: admin)

      get "#{base}/#{other_report.id}/pdf", headers: headers
      expect(response).to have_http_status(:not_found)
    end
  end
end
