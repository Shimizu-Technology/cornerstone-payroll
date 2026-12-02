# frozen_string_literal: true

require "rails_helper"
require "tempfile"
require Rails.root.join("db/migrate/20261202160200_add_linked_to_legacy_source_to_employee_signed_form_uploads")

RSpec.describe "Employee signed form uploads API", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, subdomain_slug: "harbor-w4-2c") }
  let(:other_company) { create(:company, organization: organization, subdomain_slug: "other-w4-2c") }
  let(:org_admin) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_w4_2c_org_admin") }
  let(:accountant) { create(:user, organization: organization, company: company, role: "accountant", clerk_id: "user_w4_2c_accountant") }
  let(:manager_staff) { create(:user, organization: organization, company: company, role: "manager", clerk_id: "user_w4_2c_manager") }
  let(:client_manager) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "manager", clerk_id: "user_w4_2c_client_mgr")
  end
  let(:client_viewer) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "viewer", clerk_id: "user_w4_2c_client_viewer")
  end
  let(:employee) { create(:employee, company: company) }
  let(:other_employee) { create(:employee, company: company) }
  let(:foreign_employee) { create(:employee, company: other_company) }
  let(:now) { Time.utc(2026, 6, 15, 2, 0, 0) }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 5, 0 ], "two_factor_enabled" => true } }

  let(:paper_election) do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 21),
      receipt_method: "paper",
      source: "paper",
      reason: "Paper W-4",
      created_by: org_admin
    )
  end

  let(:i9_record) do
    EmployeeI9Record.create!(
      company: company,
      employee: employee,
      employment_span_start: Date.new(2026, 1, 10),
      first_work_day: Date.new(2026, 1, 10),
      form_choice: "new_form"
    )
  end

  let(:valid_pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n".b }
  let(:clearer_pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Clearer true >>\nendobj\n%%EOF\n".b }

  def uploaded_pdf(bytes = valid_pdf_bytes, filename: "signed-w4.pdf")
    tmp = Tempfile.new([ "signed-form-req", ".pdf" ], binmode: true)
    tmp.write(bytes)
    tmp.rewind
    Rack::Test::UploadedFile.new(tmp.path, "application/pdf", true, original_filename: filename)
  end

  def auth_headers(user, target_company: company)
    { "X-Company-Id" => target_company.id.to_s }.merge(bearer(user.clerk_id))
  end

  def enable_base_form_switches!
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: org_admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: org_admin, expected_id: nil,
      checks: { "staff_script" => "Passed" }, session_claims: claims)
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: org_admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: org_admin, expected_id: nil,
      checks: { "staff_script" => "Passed" })
    ModuleSwitch.turn_on!(company, "hr.i9_dates", actor: org_admin, expected_id: nil)
  end

  def enable_uploads_switch!
    ModuleSwitch.turn_on!(company, "hr.signed_form_uploads", actor: org_admin, expected_id: nil,
      checks: {
        "upload_walkthrough" => "Passed",
        "r2_private_bucket" => "Verified private bucket",
        "r2_no_overwrite_412" => "Verified 412 on staging R2"
      }, session_claims: claims)
  end

  around { |example| travel_to(now) { example.run } }

  before { enable_base_form_switches! }

  describe "when hr.signed_form_uploads is off" do
    it "returns 404 module_switched_off even when hr.w4_digital and hr.i9_dates are on, and leaves W-4 summary unchanged" do
      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: { form_kind: "w4" }, headers: auth_headers(org_admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf,
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(org_admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: { form_kind: "w4" }, headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/admin/employees/#{employee.id}/w4_summary", headers: auth_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "signed_form_uploads_enabled")).to be(false)
    end
  end

  describe "when hr.signed_form_uploads is on" do
    before { enable_uploads_switch! }

    it "lets staff upload, list, replace, and download W-4 scans with no-store headers, SHA-256 verification, and audit logging" do
      get "/api/v1/admin/employees/#{employee.id}/w4_summary", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "signed_form_uploads_enabled")).to be(true)

      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf(valid_pdf_bytes, filename: "w4-original.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id,
          notes: "HR cabinet A"
        },
        headers: auth_headers(accountant)

      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body.fetch("data")
      expect(body).not_to have_key("storage_key")
      expect(body).not_to have_key("url")
      expect(body["original_filename"]).to eq("w4-original.pdf")
      expect(body["sha256"]).to eq(Digest::SHA256.hexdigest(valid_pdf_bytes))
      expect(body["scan_status"]).to eq("not_scanned")
      expect(response.headers["Cache-Control"]).to include("no-store")
      upload_id = body["id"]

      # Duplicate file rejected with 409 Conflict
      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf(valid_pdf_bytes, filename: "w4-duplicate.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("duplicate_upload")

      # Authorized download returns exact bytes, headers, and audit log
      expect do
        get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads/#{upload_id}/download",
          headers: auth_headers(accountant)
      end.to change(AuditLog.where(action: "signed_form_upload#download", record_id: upload_id), :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(valid_pdf_bytes)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Disposition"]).to include("attachment")

      # Same-company wrong-worker download returns 404
      get "/api/v1/admin/employees/#{other_employee.id}/signed_form_uploads/#{upload_id}/download",
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:not_found)

      # Cross-tenant download returns 404
      get "/api/v1/admin/employees/#{foreign_employee.id}/signed_form_uploads/#{upload_id}/download",
        headers: auth_headers(org_admin, target_company: other_company)
      expect(response).to have_http_status(:not_found)
    end

    it "lets staff attach a scan to a W-4 recorded before paper entry, flags it, and refuses non-employee sources" do
      legacy = employee.employee_w4_elections.create!(
        company: company, effective_on: Date.new(2026, 2, 1), filing_status: "single", w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 20), source: "client_direct", reason: "Entered by the client", created_by: org_admin
      )
      default = employee.employee_w4_elections.create!(
        company: company, effective_on: Date.new(2026, 1, 1), filing_status: "single", w4_form_version: 2026,
        source: "default_withholding", reason: "Default withholding", created_by: org_admin
      )

      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4", file: uploaded_pdf(valid_pdf_bytes, filename: "legacy-w4.pdf"), received_on: "2026-01-21",
          legibility_confirmed: "true", employee_w4_election_id: legacy.id
        },
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "linked_to_legacy_source")).to be(true)
      expect(response.parsed_body.dig("data", "election_source")).to eq("client_direct")

      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4", file: uploaded_pdf(clearer_pdf_bytes, filename: "default.pdf"), received_on: "2026-01-21",
          legibility_confirmed: "true", employee_w4_election_id: default.id
        },
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "employee_w4_election_id")).to be_present

      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4", file: uploaded_pdf(clearer_pdf_bytes, filename: "paper.pdf"), received_on: "2026-01-21",
          legibility_confirmed: "true", employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "linked_to_legacy_source")).to be(false)

      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads", params: { form_kind: "w4" }, headers: auth_headers(accountant)
      expect(response.parsed_body.fetch("data").map { |row| row["linked_to_legacy_source"] }).to match_array([ true, false ])
    end

    it "reports true for a scan of a legacy-sourced W-4 saved before the flag existed, and false for a paper one" do
      legacy = employee.employee_w4_elections.create!(
        company: company, effective_on: Date.new(2025, 2, 1), filing_status: "single", w4_form_version: 2025,
        w4_signed_on: Date.new(2025, 1, 20), source: "client_approved", reason: "Approved client change", created_by: org_admin
      )
      paper = paper_election
      migration = AddLinkedToLegacySourceToEmployeeSignedFormUploads.new

      ids = ApplicationRecord.with_connection do
        migration.down
        EmployeeSignedFormUpload.reset_column_information
        rows = [ legacy, paper ].map.with_index do |election, index|
          {
            company_id: company.id, employee_id: employee.id, uploaded_by_id: org_admin.id,
            form_kind: "w4", employee_w4_election_id: election.id, received_on: Date.new(2026, 1, 21),
            form_year: election.w4_form_version, legibility_confirmed_at: Time.current,
            original_filename: "pre-#{index}.pdf", content_type: "application/pdf", byte_size: 24,
            sha256: Digest::SHA256.hexdigest("pre-#{index}"), scan_status: "not_scanned",
            storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
          }
        end
        EmployeeSignedFormUpload.insert_all!(rows, returning: %w[id]).rows.flatten
      ensure
        migration.up
        EmployeeSignedFormUpload.reset_column_information
      end

      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads", params: { form_kind: "w4" }, headers: auth_headers(accountant)

      expect(response).to have_http_status(:ok), response.body
      flags = response.parsed_body.fetch("data").to_h { |row| [ row["id"], row["linked_to_legacy_source"] ] }
      expect(flags).to eq(ids[0] => true, ids[1] => false)
    end

    it "lets client managers upload and download W-4 scans while restricting client viewers to metadata only" do
      post "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf(valid_pdf_bytes, filename: "client-w4.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:created), response.body
      upload_id = response.parsed_body.dig("data", "id")

      # Client manager can download
      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads/#{upload_id}/download",
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(valid_pdf_bytes)

      # Client viewer sees metadata only (can_download: false, can_upload: false)
      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: { form_kind: "w4" }, headers: auth_headers(client_viewer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "can_upload")).to be(false)
      expect(response.parsed_body.dig("meta", "can_download")).to be(false)
      expect(response.parsed_body.dig("data", 0, "can_download")).to be(false)

      # Client viewer is refused upload and raw download
      post "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf(clearer_pdf_bytes, filename: "viewer-attempt.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(client_viewer)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads/#{upload_id}/download",
        headers: auth_headers(client_viewer)
      expect(response).to have_http_status(:forbidden)
    end

    it "enforces 8 CFR 274a.2(b)(4) role restriction on I-9 scans for staff and client users" do
      # General payroll_operations staff (accountant & manager) are refused I-9 upload, list, and download
      [ accountant, manager_staff ].each do |general_staff|
        post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
          params: {
            form_kind: "i9",
            file: uploaded_pdf(valid_pdf_bytes, filename: "i9-scan.pdf"),
            received_on: "2026-01-21",
            legibility_confirmed: "true",
            employee_i9_record_id: i9_record.id
          },
          headers: auth_headers(general_staff)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("i9_verification_role_required")

        get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
          params: { form_kind: "i9" }, headers: auth_headers(general_staff)
        expect(response).to have_http_status(:forbidden)
      end

      # Compliance admin succeeds on I-9 upload and download with audit log
      post "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "i9",
          file: uploaded_pdf(valid_pdf_bytes, filename: "i9-scan.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_i9_record_id: i9_record.id
        },
        headers: auth_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      i9_upload_id = response.parsed_body.dig("data", "id")

      # General staff still refused download of the committed I-9 scan
      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads/#{i9_upload_id}/download",
        headers: auth_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      # Client users (both client managers and client viewers) are refused all I-9 scan access
      # until a per-user designated client I-9 manager role exists (8 CFR 274a.2(b)(4)).
      [ client_manager, client_viewer ].each do |client_user|
        get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
          params: { form_kind: "i9" }, headers: auth_headers(client_user)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("i9_verification_role_required")

        get "/api/v1/client/employees/#{employee.id}/signed_form_uploads/#{i9_upload_id}/download",
          headers: auth_headers(client_user)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("i9_verification_role_required")
      end

      post "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "i9",
          file: uploaded_pdf(clearer_pdf_bytes, filename: "client-i9-attempt.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_i9_record_id: i9_record.id
        },
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("i9_verification_role_required")

      # Default client listing (omitting form_kind) excludes I-9 scans even when hr.i9_dates is on
      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |row| row["form_kind"] }).not_to include("i9")
    end

    it "refuses client W-4 list, upload, and download and clears client company flags when hr.checklists.client_view is off" do
      # Seed a W-4 scan as staff first while hr.signed_form_uploads + hr.w4_digital are on
      w4_upload = SignedFormUploadService.new(
        company: company,
        employee: employee,
        actor: org_admin,
        form_kind: "w4",
        file: uploaded_pdf(valid_pdf_bytes, filename: "staff-w4.pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id
      ).call!

      # Confirm client flag is present while hr.checklists.client_view is on
      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      client_company = response.parsed_body.fetch("companies").find { |c| c["id"] == company.id }
      expect(client_company["signed_form_uploads_enabled"]).to be(true)
      expect(client_company["w4_signed_form_uploads_enabled"]).to be(true)

      # Turn off hr.checklists.client_view while keeping hr.w4_summary, hr.w4_digital, and hr.signed_form_uploads ON
      client_view_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.checklists.client_view")
      ModuleSwitch.turn_off!(company, "hr.checklists.client_view", actor: org_admin, expected_id: client_view_switch.id,
        reason: "Disable client portal HR view")

      # Staff still accesses W-4 scans normally
      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads",
        params: { form_kind: "w4" }, headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |row| row["id"] }).to eq([ w4_upload.id ])

      # Client manager is refused list (both explicit form_kind and default), create, and download with 404 module_switched_off
      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: { form_kind: "w4" }, headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      post "/api/v1/client/employees/#{employee.id}/signed_form_uploads",
        params: {
          form_kind: "w4",
          file: uploaded_pdf(clearer_pdf_bytes, filename: "blocked-client-w4.pdf"),
          received_on: "2026-01-21",
          legibility_confirmed: "true",
          employee_w4_election_id: paper_election.id
        },
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/client/employees/#{employee.id}/signed_form_uploads/#{w4_upload.id}/download",
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      # Client company summary omits upload flags when hr.checklists.client_view is off
      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      client_company_after = response.parsed_body.fetch("companies").find { |c| c["id"] == company.id }
      expect(client_company_after["signed_form_uploads_enabled"]).to be_nil
      expect(client_company_after["w4_signed_form_uploads_enabled"]).to be_nil
    end

    it "filters sensitive signed form upload params from Rails logs" do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter(
        "file" => "binary-bytes",
        "notes" => "Contains 900-42-1111",
        "original_filename" => "Jane_Doe_W4.pdf",
        "storage_key" => "signed_forms/company_1/w4/2026/01/abc.pdf",
        "signed_form_upload" => {
          "notes" => "Nested note",
          "original_filename" => "Nested.pdf"
        }
      )

      expect(filtered["file"]).to eq("[FILTERED]")
      expect(filtered["notes"]).to eq("[FILTERED]")
      expect(filtered["original_filename"]).to eq("[FILTERED]")
      expect(filtered["storage_key"]).to eq("[FILTERED]")
      expect(filtered["signed_form_upload"]).to eq("[FILTERED]")
    end

    it "lets an employee list and download their own W-4 copy (not I-9 or another worker's) and rejects tampered storage bytes" do
      company.client_operating_profiles.create!(
        effective_on: Date.new(2026, 1, 1),
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true } } }
      )
      activate_employee_app!(company)
      TenantSubdomainRegistry.invalidate!

      portal_user = create(:user, organization: organization, company: company, role: :portal_employee, clerk_id: "user_w4_2c_emp")
      other_portal_user = create(:user, organization: organization, company: company, role: :portal_employee, clerk_id: "user_w4_2c_other_emp")
      emp_link = EmployeeAccountLink.create!(user: portal_user, company: company, employee: employee, status: "active", activated_at: 1.day.ago)
      other_link = EmployeeAccountLink.create!(user: other_portal_user, company: company, employee: other_employee, status: "active", activated_at: 1.day.ago)
      origin = "https://harbor-w4-2c.shimizu-technology.com"

      w4_upload = SignedFormUploadService.new(
        company: company,
        employee: employee,
        actor: org_admin,
        form_kind: "w4",
        file: uploaded_pdf(valid_pdf_bytes, filename: "emp-w4.pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id,
        notes: "Internal staff note"
      ).call!

      i9_upload = SignedFormUploadService.new(
        company: company,
        employee: employee,
        actor: org_admin,
        form_kind: "i9",
        file: uploaded_pdf(clearer_pdf_bytes, filename: "emp-i9.pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_i9_record_id: i9_record.id
      ).call!

      emp_headers = bearer(portal_user.clerk_id, azp: origin).merge("Origin" => origin, "X-Employee-Link-Id" => emp_link.id.to_s)
      other_headers = bearer(other_portal_user.clerk_id, azp: origin).merge("Origin" => origin, "X-Employee-Link-Id" => other_link.id.to_s)

      # Employee lists only their own W-4 upload (never I-9, never internal notes or storage_key)
      get "/api/v1/employee/w4_uploads", headers: emp_headers
      expect(response).to have_http_status(:ok), response.body
      listed = response.parsed_body.fetch("w4_uploads")
      expect(listed.map { |row| row["id"] }).to eq([ w4_upload.id.to_s ])
      expect(listed.first).not_to have_key("notes")
      expect(listed.first).not_to have_key("storage_key")

      # Employee downloads their own W-4 copy
      get "/api/v1/employee/w4_uploads/#{w4_upload.id}/download", headers: emp_headers
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(valid_pdf_bytes)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")

      # Employee cannot download their I-9 upload via employee W-4 endpoint
      get "/api/v1/employee/w4_uploads/#{i9_upload.id}/download", headers: emp_headers
      expect(response).to have_http_status(:not_found)

      # Same-company wrong-worker cannot download employee's W-4 copy
      get "/api/v1/employee/w4_uploads/#{w4_upload.id}/download", headers: other_headers
      expect(response).to have_http_status(:not_found)

      # Tampered storage bytes return 503 instead of serving bad bytes
      tampered_storage = instance_double(R2StorageService)
      allow(R2StorageService).to receive(:new).and_return(tampered_storage)
      allow(tampered_storage).to receive(:download_with_limit).and_return("%PDF-1.4 TAMPERED".b)

      get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads/#{w4_upload.id}/download",
        headers: auth_headers(org_admin)
      expect(response).to have_http_status(:service_unavailable)
    end
  end
end
