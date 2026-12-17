# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee W-4 summary API", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Example Co") }
  let(:other_company) { create(:company, organization: organization, name: "Coral Example Co") }
  let(:foreign_company) { create(:company, name: "External Example Co") }

  let(:org_admin) do
    create(:user, organization: organization, company: company, role: "org_admin",
      clerk_id: "clerk_w4_org_admin", name: "Dana Admin")
  end
  let(:super_admin) do
    create(:user, organization: organization, company: company, role: "super_admin",
      clerk_id: "clerk_w4_super_admin", view_as_allowed: true, name: "Sam Support")
  end
  let(:accountant) do
    create(:user, organization: organization, company: company, role: "accountant",
      clerk_id: "clerk_w4_accountant", name: "Alex Staff").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: org_admin)
    end
  end
  let(:client_manager) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "manager", clerk_id: "clerk_w4_client_mgr", name: "Pat Manager")
  end
  let(:client_viewer) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "viewer", clerk_id: "clerk_w4_client_viewer", name: "Casey Viewer")
  end
  let(:portal_employee_user) do
    create(:user, organization: organization, company: company, role: "portal_employee",
      clerk_id: "clerk_w4_portal_emp", name: "Jordan Worker")
  end
  let(:employee) do
    create(
      :employee,
      company: company,
      first_name: "Taylor",
      last_name: "Sample",
      ssn_encrypted: "900-12-3456",
      hire_date: Date.new(2026, 1, 5)
    )
  end
  let(:other_company_employee) { create(:employee, company: other_company) }
  let(:foreign_employee) { create(:employee, company: foreign_company) }

  let(:admin_path) { "/api/v1/admin/employees/#{employee.id}/w4_summary" }
  let(:client_path) { "/api/v1/client/employees/#{employee.id}/w4_summary" }

  def headers_for(user, company_id: company.id, extra: {})
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company_id.to_s)
      .merge(extra)
  end

  def turn_on_w4_summary!(target_company = company)
    ModuleSwitch.turn_on!(target_company, "hr.w4_summary", actor: org_admin, expected_id: nil)
  end

  def turn_on_client_view!(target_company = company)
    ModuleSwitch.turn_on!(target_company, "hr.checklists", actor: org_admin, expected_id: nil)
    ModuleSwitch.turn_on!(
      target_company,
      "hr.checklists.client_view",
      actor: org_admin,
      expected_id: nil,
      checks: { "staff_script" => "Synthetic rehearsal passed" }
    )
  end

  before do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 5),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 5),
      w4_source_reference: "Paper W-4 2026 EXEMPT (900-12-3456)",
      source: "staff",
      reason: "2026 exempt election on paper",
      created_by: org_admin
    )
  end

  describe "when hr.w4_summary is off" do
    it "returns 404 on admin and client endpoints and leaves companies#index unchanged" do
      get admin_path, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get client_path, headers: headers_for(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/companies", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
      entry = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(entry).not_to have_key("w4_summary_enabled")

      get "/api/v1/companies", headers: headers_for(client_manager)
      expect(response).to have_http_status(:ok)
      client_entry = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(client_entry).not_to have_key("w4_summary_enabled")
    end
  end

  describe "when hr.w4_summary is on for staff only" do
    before { turn_on_w4_summary! }

    it "allows authorized staff (org_admin and assigned accountant) and rejects invalid pay_date" do
      [ org_admin, accountant ].each do |staff|
        get admin_path, params: { pay_date: "2026-06-01" }, headers: headers_for(staff)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["Cache-Control"]).to include("no-store")
        data = response.parsed_body.fetch("data")
        expect(data["as_of_pay_date"]).to eq("2026-06-01")
        expect(data.dig("employee", "ssn_last_four")).to eq("3456")
        expect(data.dig("employee", "ssn_masked")).to eq("***-**-3456")
        expect(data.dig("exempt_renewal", "flagged")).to be(true)
        expect(data.dig("exempt_renewal", "renewal_due_on")).to eq("2027-02-16")
      end

      get admin_path, params: { pay_date: "06/01/2026" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)

      get "/api/v1/companies", headers: headers_for(org_admin)
      entry = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(entry["w4_summary_enabled"]).to be(true)
    end

    it "keeps client endpoints closed until hr.checklists.client_view is also turned on" do
      get client_path, headers: headers_for(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/companies", headers: headers_for(client_manager)
      entry = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(entry).not_to have_key("w4_summary_enabled")
    end

    it "never leaks full SSNs in response bodies or Rails logs" do
      logged = StringIO.new
      previous_logger = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(logged)

      get admin_path, headers: headers_for(org_admin)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("900-12-3456", "900123456")
      expect(logged.string).not_to include("900-12-3456", "900123456")
    ensure
      Rails.logger = previous_logger
    end

    it "keeps practice copies closed even when the source company switch is on" do
      practice = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_source_company: company,
        migration_rehearsal_status: "ready"
      )
      practice_employee = create(:employee, company: practice)

      get "/api/v1/admin/employees/#{practice_employee.id}/w4_summary",
        headers: headers_for(org_admin, company_id: practice.id)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "when both hr.w4_summary and hr.checklists.client_view are on" do
    before do
      turn_on_w4_summary!
      turn_on_client_view!
    end

    it "allows client manager and read-only client viewer on the client endpoint, strips internal evidence, hides archived docs, and denies admin endpoint" do
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 3, 1),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 2, 25),
        w4_source_reference: "Internal client-entered binder note",
        source: "client_direct",
        reason: "Internal reason text never shown to clients",
        created_by: client_manager
      )
      archived_doc = ClientDocument.create!(
        company: company,
        employee: employee,
        uploaded_by: client_manager,
        title: "Archived 2026 W-4",
        category: "employee_onboarding",
        file_name: "archived-w4.pdf",
        file_key: "synthetic/archived-w4.pdf",
        content_type: "application/pdf",
        file_size: 1024,
        visible_to_client: true,
        archived_at: Time.current,
        archived_by: org_admin
      )
      visible_doc = ClientDocument.create!(
        company: company,
        employee: employee,
        uploaded_by: org_admin,
        title: "Signed 2026 W-4",
        category: "employee_onboarding",
        file_name: "w4-2026.pdf",
        file_key: "synthetic/w4-2026-visible.pdf",
        content_type: "application/pdf",
        file_size: 1024,
        visible_to_client: true
      )

      # Onboarding files reach client users only while this setting is on.
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today - 1, version: 1, offering: "payroll_portals", hours_source: "manual",
        client_portal_enabled: true, options: { client_portal: { sensitive_documents_visible: true } }
      )

      [ client_manager, client_viewer ].each do |client_user|
        get client_path, params: { pay_date: "2026-06-01" }, headers: headers_for(client_user)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["Cache-Control"]).to include("no-store")
        data = response.parsed_body.fetch("data")
        expect(data["audience"]).to eq("client")
        expect(response.body).not_to include(
          "900-12-3456",
          "900123456",
          "Internal client-entered binder note",
          "Internal reason text never shown to clients",
          org_admin.name
        )

        # Mirror existing client/employees_controller W-4 contract: no internal evidence fields
        expect(data.fetch("effective_election").keys).not_to include("reason", "w4_source_reference", "created_by_id")
        data.fetch("elections").each do |election|
          expect(election.keys).not_to include("reason", "w4_source_reference", "created_by_id")
          expect(election["signed_by_label"]).to eq("Employee (on paper)")
          expect([ "You", "Cornerstone", "Employee (on paper)", nil ]).to include(election["entered_by_name"])
          expect([ "You", "Cornerstone", "Employee (on paper)", nil ]).to include(election["approved_by_name"])
        end

        expect(data.fetch("linked_documents").pluck("id")).to eq([ visible_doc.id ])
        expect(data.fetch("linked_documents").pluck("id")).not_to include(archived_doc.id)
        expect(data.fetch("linked_documents").first["uploaded_by_name"]).to eq("Cornerstone")

        get admin_path, headers: headers_for(client_user)
        expect(response).to have_http_status(:forbidden)
      end

      get "/api/v1/companies", headers: headers_for(client_manager)
      entry = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(entry["w4_summary_enabled"]).to be(true)
    end

    it "forbids portal employees from both admin and client endpoints and forbids staff from calling client directly" do
      get admin_path, headers: headers_for(portal_employee_user)
      expect(response).to have_http_status(:forbidden)

      get client_path, headers: headers_for(portal_employee_user)
      expect(response).to have_http_status(:forbidden)

      get client_path, headers: headers_for(org_admin)
      expect(response).to have_http_status(:forbidden)
    end

    it "supports read-only staff view-as client sessions while blocking admin and cross-company access" do
      staff_headers = headers_for(super_admin)
      post "/api/v1/auth/view_as", headers: staff_headers, params: {
        target_type: "client",
        target_id: client_manager.id,
        reason: "Verify read-only W-4 summary view"
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      support_headers = staff_headers.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

      get client_path, headers: support_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "audience")).to eq("client")

      get admin_path, headers: support_headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/client/employees/#{other_company_employee.id}/w4_summary", headers: support_headers
      expect(response).to have_http_status(:not_found)
    end

    it "enforces tenant isolation for wrong company headers and foreign employee IDs" do
      get "/api/v1/admin/employees/#{foreign_employee.id}/w4_summary",
        headers: headers_for(org_admin, company_id: company.id)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/employees/#{foreign_employee.id}/w4_summary",
        headers: headers_for(org_admin, company_id: foreign_company.id)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/employees/#{other_company_employee.id}/w4_summary",
        headers: headers_for(accountant, company_id: other_company.id)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/client/employees/#{other_company_employee.id}/w4_summary",
        headers: headers_for(client_manager, company_id: company.id)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/client/employees/#{other_company_employee.id}/w4_summary",
        headers: headers_for(client_manager, company_id: other_company.id)
      expect(response).to have_http_status(:forbidden)
    end
  end
end
