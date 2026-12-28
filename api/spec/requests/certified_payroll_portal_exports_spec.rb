# frozen_string_literal: true

require "rails_helper"
require "csv"

# docs/certified-payroll/BUILD_PLAN.md CP-2.2: portal export settings and the
# report export. Dark behind payroll.certified_payroll.portal_exports, same
# access as viewing a report, personal details only with an opt-in, audit
# entries with digests only, and no reach into another company. Synthetic
# data only.
RSpec.describe "Certified payroll portal exports", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_cp22_admin")
  end
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:worker) do
    create(:employee, company: company, first_name: "Rosa", last_name: "Sample", ssn_encrypted: "100-70-9123",
      address_line1: "77 Quiet Lagoon Rd", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:reports_base) { "/api/v1/admin/certified_payroll/reports" }
  let(:mappings_base) { "/api/v1/admin/certified_payroll/projects/#{project.id}/portal_mappings" }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  def headers(user = admin)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def open_exports_switch!(target = company)
    CompanyModuleSwitch.create!(company: target, key: ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  # A schema-v2 report with one row for the worker, written straight to the table.
  def report!(target_company: company, target_project: project, classification: j2.fetch(:laborer), employee: worker)
    snapshot = {
      "schema_version" => 2, "no_work_performed" => false, "company_name" => target_company.name, "company_address" => "1 Sample Way",
      "project" => { "code" => target_project.code, "name" => target_project.name }, "week_starting_on" => "2026-06-07",
      "week_ending_on" => "2026-06-13",
      "rows" => [ { "entry_number" => 1, "employee_id" => employee.id, "classification_id" => classification.id,
                    "classification_code" => classification.code, "classification_name" => classification.name, "apprentice" => false,
                    "daily" => [], "st_hours" => "8.0000", "ot_hours" => "0.0000", "basic_rate" => "11.4500", "ot_rate" => nil,
                    "fringe_credit_total" => "0.00", "cash_in_lieu_total" => "0.00", "project_gross" => "91.60" } ],
      "workers" => [ { "employee_id" => employee.id, "last_name" => employee.last_name, "first_name" => employee.first_name,
                       "middle_initial" => "", "worker_identifier" => "XXX-XX-#{employee.ssn_last_four}",
                       "all_work" => { "gross" => "91.60", "net" => "84.59", "deductions" => {
                         "withholding_tax" => "0.00", "social_security_tax" => "5.68", "medicare_tax" => "1.33", "other" => [], "total" => "7.01" } } } ]
    }
    raw_certified_report!(company: target_company, project: target_project, actor: admin, calculation_snapshot: snapshot)
  end

  def classification_map
    { j2.fetch(:laborer).id.to_s => { portal_craft: "LAB", portal_classification: "Laborer" } }
  end

  it "keeps everything dark while the child switch is off: no export action, and 403 portal_exports_off" do
    open_certified_switch!(company, admin)
    report = report!

    get reports_base, params: { project_id: project.id }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["portal_exports"]).to eq("on" => false, "mappings" => [])
    get "/api/v1/admin/certified_payroll/projects/#{project.id}", headers: headers
    expect(response.parsed_body["portal_exports_on"]).to be(false)

    get "#{reports_base}/#{report.id}/export", headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "portal_exports_off" ])
    get mappings_base, headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "portal_exports_off" ])
    post mappings_base, params: { portal_type: "custom_csv" }, headers: headers, as: :json
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "portal_exports_off" ])
    expect(CertifiedPayrollPortalMapping.count).to eq(0)
    expect(AuditLog.where(action: "certified_payroll_report#export_portal").count).to eq(0)
  end

  it "answers 403 module_off on every export endpoint while certified payroll itself is off" do
    open_certified_switch!(company, admin)
    open_exports_switch!
    report = report!
    close_certified_switch!(company, admin)
    expect(CompanyModuleSwitch.open.where(company: company).count).to eq(0) # the child closed with its parent

    get "#{reports_base}/#{report.id}/export", headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    get mappings_base, headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
  end

  it "refuses to turn the child switch on before its parent, and for a real company" do
    expect { ModuleSwitch.turn_on_for_demo!(company, ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY, actor: admin, expected_id: nil) }
      .to raise_error(ModuleSwitch::Invalid, /Turn on Certified payroll first/)
    real = create(:company, organization: setup.fetch(:organization))
    expect(ModuleSwitch.key_allowed_for_company?(real, ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY)).to be(false)
  end

  describe "with both switches on" do
    before do
      open_certified_switch!(company, admin)
      open_exports_switch!
    end

    it "saves export settings, exports the CSV with no-store headers, and audit-logs digests only" do
      report = report!
      get reports_base, params: { project_id: project.id }, headers: headers
      expect(response.parsed_body["portal_exports"]).to eq("on" => true, "mappings" => [])
      expect(response.parsed_body["reports"].first["export_unavailable_reason"]).to be_nil

      get "#{reports_base}/#{report.id}/export", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Set up the Custom CSV export on the project first.")

      get mappings_base, headers: headers
      expect(response).to have_http_status(:ok)
      options = response.parsed_body["options"]
      expect(options["portals"].map { |portal| [ portal["portal_type"], portal["available"] ] })
        .to eq([ [ "custom_csv", true ], [ "lcptracker", false ], [ "emars", false ] ])
      expect(options["default_max_rows_per_file"]).to eq(200)

      post mappings_base, params: { portal_type: "lcptracker" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("LCPtracker export isn't available yet")

      post mappings_base, params: { portal_type: "custom_csv", portal_project_code: " PRJ-100 ", max_rows_per_file: 150,
                                    classification_mappings: classification_map }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      mapping = response.parsed_body["mapping"]
      expect(mapping).to include("portal_project_code" => "PRJ-100", "max_rows_per_file" => 150, "include_pii" => false,
        "format_key" => "custom_csv_v1")
      log = AuditLog.where(action: "certified_payroll_portal_mapping#create").sole
      expect(log.metadata).to include("classification_mappings_count" => 1, "include_pii" => false)
      expect(log.metadata["classification_mappings_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(log.metadata.to_json).not_to include("Laborer\"")

      get "#{reports_base}/#{report.id}/export", headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.media_type).to eq("text/csv")
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Content-Disposition"]).to include("attachment",
        "Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.csv")
      table = CSV.parse(response.body.dup.force_encoding("UTF-8"), headers: true)
      expect(table.headers).to eq(CertifiedPayroll::PortalFormats::CUSTOM_CSV_V1_HEADERS)
      expect(table.first.to_h).to include("Portal Project Code" => "PRJ-100", "Portal Craft" => "LAB", "Worker ID" => "XXX-XX-9123")
      expect(response.body).not_to include("100-70-9123", "Quiet Lagoon")

      export_log = AuditLog.where(action: "certified_payroll_report#export_portal").sole
      expect(export_log.record_id).to eq(report.id)
      expect(export_log.metadata).to include("format" => "custom_csv_v1", "rows" => 1, "files" => 1, "pii_included" => false,
        "snapshot_sha256" => report.snapshot_sha256, "download_sha256" => Digest::SHA256.hexdigest(response.body))
      [ worker.first_name, worker.last_name, "9123", "Quiet Lagoon" ].each do |value|
        # Digests are random hex, which can hold "9123" by chance.
        expect(export_log.attributes.to_json.gsub(/\b\h{64}\b/, "")).not_to include(value)
      end
      first_body = response.body

      get "#{reports_base}/#{report.id}/export", headers: headers
      expect(response.body).to eq(first_body)
    end

    it "includes personal details only after an admin's opt-in with the privacy notice" do
      report = report!
      post mappings_base, params: { portal_type: "custom_csv", classification_mappings: classification_map }, headers: headers, as: :json
      mapping = response.parsed_body["mapping"]

      patch "#{mappings_base}/#{mapping['id']}", params: { include_pii: true, lock_version: mapping["lock_version"] }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Confirm the privacy notice")

      patch "#{mappings_base}/#{mapping['id']}", params: { include_pii: true, pii_acknowledged: true, lock_version: mapping["lock_version"] },
        headers: headers, as: :json
      expect(response).to have_http_status(:ok), -> { response.body }
      updated = response.parsed_body["mapping"]
      expect(updated).to include("include_pii" => true, "pii_opted_in_by_name" => admin.name)
      log = AuditLog.where(action: "certified_payroll_portal_mapping#update").sole
      expect(log.metadata).to include("pii_change" => "opted_in", "include_pii" => true)
      expect(log.event_category).to eq("compliance")

      # A stale version is refused.
      patch "#{mappings_base}/#{mapping['id']}", params: { max_rows_per_file: 10, lock_version: mapping["lock_version"] }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict)

      get "#{reports_base}/#{report.id}/export", headers: headers
      table = CSV.parse(response.body.dup.force_encoding("UTF-8"), headers: true)
      expect(table.first.to_h).to include("SSN" => "100-70-9123", "Address Line 1" => "77 Quiet Lagoon Rd", "Worker ID" => "XXX-XX-9123")
      export_log = AuditLog.where(action: "certified_payroll_report#export_portal").sole
      expect(export_log.metadata).to include("pii_included" => true)
      expect(export_log.attributes.to_json).not_to include("100-70-9123", "Quiet Lagoon", "9123\"")

      patch "#{mappings_base}/#{updated['id']}", params: { include_pii: false, lock_version: updated["lock_version"] }, headers: headers, as: :json
      expect(response.parsed_body["mapping"]).to include("include_pii" => false, "pii_opted_in_at" => nil)
    end

    it "lets a manager and a delegated accountant edit a mapping but not turn on personal details; an admin can" do
      organization = setup.fetch(:organization)
      manager = create(:user, company: company, organization: organization, role: "manager", clerk_id: "user_cp22_manager")
      accountant = create(:user, company: company, organization: organization, role: "accountant", clerk_id: "user_cp22_accountant")
      CompanyAssignment.create!(user: manager, company: company, granted_by: admin)
      CompanyAssignment.create!(user: accountant, company: company, granted_by: admin, client_management: true)
      company_admin = create(:user, company: company, organization: organization, role: "admin", clerk_id: "user_cp22_company_admin")
      CompanyAssignment.create!(user: company_admin, company: company, granted_by: admin)

      post mappings_base, params: { portal_type: "custom_csv", classification_mappings: classification_map, include_pii: true, pii_acknowledged: true },
        headers: headers(manager), as: :json
      expect([ response.status, response.parsed_body["error"] ]).to eq([ 403, CertifiedPayroll::PortalMappings::PII_FORBIDDEN_MESSAGE ])
      expect(CertifiedPayrollPortalMapping.where(company: company).count).to eq(0)

      post mappings_base, params: { portal_type: "custom_csv", classification_mappings: classification_map }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      mapping = response.parsed_body["mapping"]
      get mappings_base, headers: headers(manager)
      expect(response.parsed_body).to include("can_manage" => true, "can_include_pii" => false)

      [ manager, accountant ].each do |user|
        lock_version = CertifiedPayrollPortalMapping.find(mapping["id"]).lock_version
        patch "#{mappings_base}/#{mapping['id']}", params: { portal_project_code: "P-#{user.role}", lock_version: lock_version },
          headers: headers(user), as: :json
        expect(response).to have_http_status(:ok), -> { "#{user.role}: #{response.body}" }

        patch "#{mappings_base}/#{mapping['id']}", params: { include_pii: true, pii_acknowledged: true, lock_version: lock_version + 1 },
          headers: headers(user), as: :json
        expect([ response.status, response.parsed_body["error"] ]).to eq([ 403, CertifiedPayroll::PortalMappings::PII_FORBIDDEN_MESSAGE ])
      end
      expect(CertifiedPayrollPortalMapping.find(mapping["id"]).include_pii).to be(false)
      expect(AuditLog.where(action: "certified_payroll_portal_mapping#update").map { |log| log.metadata["pii_change"] }.compact).to be_empty

      lock_version = CertifiedPayrollPortalMapping.find(mapping["id"]).lock_version
      patch "#{mappings_base}/#{mapping['id']}", params: { include_pii: true, pii_acknowledged: true, lock_version: lock_version },
        headers: headers(company_admin), as: :json
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["mapping"]).to include("include_pii" => true, "pii_opted_in_by_name" => company_admin.name)
    end

    it "answers 403 portal_exports_off before looking up the project while the child switch is off" do
      activation = CompanyModuleSwitch.open.find_by!(company: company, key: ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY)
      ModuleSwitch.turn_off!(company, ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY, actor: admin, expected_id: activation.id,
        reason: "Synthetic switch-off")
      missing = "/api/v1/admin/certified_payroll/projects/#{project.id + 10_000}/portal_mappings"
      post missing, params: { portal_type: "custom_csv" }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "portal_exports_off" ])
      patch "#{missing}/1", params: { portal_project_code: "X", lock_version: 0 }, headers: headers, as: :json
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "portal_exports_off" ])
    end

    it "reads a leading-zero classification id and refuses an id outside the database range with 422" do
      laborer = j2.fetch(:laborer)
      post mappings_base, params: { portal_type: "custom_csv",
                                    classification_mappings: { "0#{laborer.id}" => { portal_craft: "LAB" } } }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      expect(response.parsed_body["mapping"]["classification_mappings"].keys).to eq([ laborer.id.to_s ])
      mapping = response.parsed_body["mapping"]

      [ "9" * 25, (2**63).to_s, "0" ].each do |id|
        patch "#{mappings_base}/#{mapping['id']}", params: { classification_mappings: { id => { portal_craft: "LAB" } },
                                                             lock_version: mapping["lock_version"] }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content), -> { "#{id}: #{response.status} #{response.body}" }
        expect(response.parsed_body["error"]).to include("isn't set up for this company")
      end
    end

    it "lists the distinct Other deduction labels from the project's live reports" do
      report = report!
      snapshot = report.calculation_snapshot
      snapshot["workers"][0]["all_work"]["deductions"]["other"] = [
        { "label" => "Union dues", "amount" => "2.00" }, { "label" => "Tool rental ", "amount" => "1.00" },
        { "label" => "Union dues", "amount" => "3.00" }, { "amount" => "4.00" }, "not an item", { "label" => 7, "amount" => "1.00" }
      ]
      snapshot["workers"] << "not a worker"
      report.update_columns(calculation_snapshot: snapshot)

      labels = CertifiedPayroll::PortalMappings.snapshot_deduction_labels(project)
      expect(labels).to contain_exactly("Union dues", "Tool rental ")
      get mappings_base, headers: headers
      expect(response.parsed_body["options"]["deduction_labels"]).to include("Union dues", "Tool rental")
      expect(response.parsed_body["options"]["deduction_labels"]).not_to include("Tool rental ")
    end

    it "names every unmapped code and refuses a superseded revision in plain words" do
      report = report!
      post mappings_base, params: { portal_type: "custom_csv" }, headers: headers, as: :json
      get "#{reports_base}/#{report.id}/export", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("unmapped")
      expect(response.parsed_body["unmapped"].map { |item| item["kind"] }).to eq([ "classification" ])

      # Ready, then signed by the certifying official (CP-1.7), then replaced: the only path the report guard allows.
      report.update_columns(status: "ready_for_signature", ready_at: Time.current, ready_by_user_id: admin.id)
      sign_report_directly!(report, admin)
      report.update_columns(status: "superseded")
      get "#{reports_base}/#{report.id}/export", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(CertifiedPayroll::PortalExport::SUPERSEDED_MESSAGE)
    end

    it "answers 403 to staff without payroll operations and to client users, like viewing the report" do
      report = report!
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      DemoEmailApproval.create!(company: company, email: "sam.supervisor@demo-clock.example", source: "admin_added", created_by: admin)
      supervisor = create(:user, company: company, organization: setup.fetch(:organization), role: "time_supervisor",
        email: "sam.supervisor@demo-clock.example", clerk_id: "user_cp22_supervisor")
      [ supervisor ].each do |user|
        get "#{reports_base}/#{report.id}/export", headers: headers(user)
        expect(response.status).to be_in([ 401, 403 ])
        get mappings_base, headers: headers(user)
        expect(response.status).to be_in([ 401, 403 ])
      end
      expect(AuditLog.where(action: "certified_payroll_report#export_portal").count).to eq(0)
    end

    it "never reaches another company's mappings, projects or reports" do
      other = create(:company, organization: setup.fetch(:organization), demo: true)
      other_project = CertifiedPayrollProject.create!(company: other, code: "PROJ-X", name: "Other", contractor_role: "prime", created_by: admin)
      other_mapping = CertifiedPayrollPortalMapping.create!(company: other, project: other_project, portal_type: "custom_csv",
        created_by: admin, updated_by: admin)
      other_report = raw_certified_report!(company: other, project: other_project, actor: admin)

      get "/api/v1/admin/certified_payroll/projects/#{other_project.id}/portal_mappings", headers: headers
      expect(response).to have_http_status(:not_found)
      patch "/api/v1/admin/certified_payroll/projects/#{other_project.id}/portal_mappings/#{other_mapping.id}",
        params: { portal_project_code: "X", lock_version: 0 }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      patch "#{mappings_base}/#{other_mapping.id}", params: { portal_project_code: "X", lock_version: 0 }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      get "#{reports_base}/#{other_report.id}/export", headers: headers
      expect(response).to have_http_status(:not_found)

      # A classification id from another company can't be mapped.
      other_classification = certified_classification!(other, admin, "OTH", "Other trade")
      post mappings_base, params: { portal_type: "custom_csv",
                                    classification_mappings: { other_classification.id.to_s => { portal_craft: "X" } } }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("isn't set up for this company")
      expect(other_mapping.reload.portal_project_code).to be_nil
    end
  end
end
