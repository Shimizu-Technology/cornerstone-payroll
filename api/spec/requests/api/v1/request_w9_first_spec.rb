# frozen_string_literal: true

require "rails_helper"

# Request a W-9 first (spec v5 §3.1, acceptance test 15): a manager's
# unapproved new hire becomes a pre-engagement contractor. Fictional data only.
RSpec.describe "Request a W-9 first", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers
  include OnboardingSlice2Helpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_s2f_admin") }
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s2f_manager", name: "Manager One")
  end
  let(:other_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s2f_manager_two", name: "Manager Two")
  end

  before do
    stub_w9_fingerprint_key!
    slice2_gates_on!(company, admin)
  end

  def headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def submit_new_hire!
    post "/api/v1/client/employees", headers: headers(manager), params: { employee: {
      first_name: "Avery", last_name: "Example", employment_type: "hourly", salary_type: "hourly", pay_rate: 16.25,
      filing_status: "single", hire_date: "2026-04-01", w4_effective_on: "2026-04-01",
      ssn: "999-00-0001", ssn_confirmation: "999-00-0001", address_line1: "1 Example Lane",
      city: "Example City", state: "GU", zip: "96910", email: "avery.example@example.test"
    } }
    expect(response).to have_http_status(:created), response.body
    in_company { EmployeeChangeRequest.find(response.parsed_body.dig("change_request", "id")) }
  end

  it "turns the pending hire into an inert contractor and supersedes the request" do
    change_request = submit_new_hire!
    employee = change_request.employee
    requirement_count = in_company { EmployeeDocumentRequirement.where(employee_id: employee.id).count }
    expect(requirement_count).to be_positive

    post "/api/v1/client/employees/#{employee.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok), response.body

    in_company do
      expect(change_request.reload.status).to eq("superseded")
      expect(employee.reload).to have_attributes(w9_intake_pending: true, employment_type: "contractor",
        contractor_type: "individual", pay_rate: 0, portal_pending_approval: false, intake_exception: {},
        document_readiness_required: false, readiness_gate_enforced: false)
      expect(EmployeeDocumentRequirement.where(employee_id: employee.id).where.not(status: "waived")).to be_empty
      expect(EmployeeHrTask.where(employee_id: employee.id, task_key: "onboarding_paperwork", status: "open")).to be_empty
      expect(employee.compensation_on(Date.new(2026, 4, 1))).to have_attributes(employment_type: "contractor", pay_rate: 0)
      expect(AuditLog.where(action: "w9_intake#requested_w9_first", record_id: employee.id)).to exist
    end

    post "/api/v1/client/employees/#{employee.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(manager), as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "lets only the requesting manager or staff do it" do
    employee = submit_new_hire!.employee
    post "/api/v1/client/employees/#{employee.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(other_manager), as: :json
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/admin/employees/#{employee.id}/request_w9_first", params: { contractor_type: "business", business_name: "Example Works LLC" },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload).to have_attributes(contractor_type: "business", business_name: "Example Works LLC")
  end

  it "refuses while a document is verified, and changes nothing" do
    change_request = submit_new_hire!
    employee = change_request.employee
    in_company do
      EmployeeDocumentRequirement.where(employee_id: employee.id).order(:id).first.update_columns(status: "verified")
    end

    post "/api/v1/client/employees/#{employee.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(manager), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("requirement_verified")
    expect(change_request.reload.status).to eq("pending")
    expect(employee.reload).to have_attributes(w9_intake_pending: false, employment_type: "hourly")
  end

  it "refuses with Withdraw the W-4 first while a W-4 is pending" do
    employee = submit_new_hire!.employee
    in_company do
      OnboardingFormRequest.create!(company: company, employee: employee, form_kind: "w4", channel: "paper",
        requested_by: manager, requested_at: Time.current, request_key: SecureRandom.hex(8))
    end

    post "/api/v1/client/employees/#{employee.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(manager), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to eq("Withdraw the W-4 first.")
  end

  it "refuses an employee who isn't a pending hire" do
    worker = create(:employee, company: company)
    post "/api/v1/admin/employees/#{worker.id}/request_w9_first", params: { contractor_type: "individual" },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("not_pending_hire")
  end
end
