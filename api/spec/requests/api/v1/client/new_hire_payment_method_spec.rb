# frozen_string_literal: true

require "rails_helper"

# Lane 3 (payroll usability): an approval-first client chooses a new hire's
# payment method, and it travels with the approval request. Existing staff
# still can't change it from the client portal.
RSpec.describe "Client new hire payment method", type: :request do
  let!(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let!(:other_company) { create(:company, organization: organization, name: "Harbor Finch Market") }
  let!(:client_manager) { create(:user, company: company, organization: organization, role: "client", email: "manager.lane3@example.test") }
  let!(:client_viewer) do
    create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer",
      email: "viewer.lane3@example.test")
  end
  let!(:employee_user) { create(:user, company: company, organization: organization, role: "employee", email: "worker.lane3@example.test") }
  let!(:staff_admin) { create(:user, company: company, organization: organization, role: "admin", email: "admin.lane3@example.test") }

  let(:hire) do
    {
      first_name: "Wren", last_name: "Okabe", ssn: "123-45-6789", ssn_confirmation: "123-45-6789",
      employment_type: "hourly", salary_type: "annual", pay_rate: 9.25, pay_frequency: "biweekly",
      filing_status: "single", hire_date: "2026-12-20", w4_effective_on: "2026-12-20",
      address_line1: "12 Sample Way", city: "Hagatna", state: "GU", zip: "96910"
    }
  end

  before do
    @acting_user = client_manager
    [ client_manager, client_viewer, employee_user, staff_admin ].each { |user| CompanyAssignment.create!(user: user, company: company) }
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user) { @acting_user }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user_id) { @acting_user.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company).and_return(company)
  end

  def create_hire(attrs = {})
    post "/api/v1/client/employees", params: { employee: hire.merge(attrs) }, as: :json
  end

  it "sends the chosen payment method with the new hire and applies it on approval" do
    expect { create_hire(payment_delivery_method: "direct_deposit") }
      .to change(Employee, :count).by(1).and change(EmployeeChangeRequest, :count).by(1)

    expect(response).to have_http_status(:created), response.body
    created = Employee.order(:id).last
    expect(created.company_id).to eq(company.id)
    expect(created.payment_delivery_method).to be_nil
    request = EmployeeChangeRequest.order(:id).last
    expect(request.request_kind).to eq("create")
    expect(request.proposed_changes).to include("payment_delivery_method" => "direct_deposit")
    expect(response.parsed_body["message"]).to eq(
      "Wren Okabe is saved and waiting for approval. Tasa Bookkeeping has it now and will approve it. There's nothing else you need to do."
    )

    request.apply!(actor: staff_admin)
    expect(created.reload.payment_delivery_method).to eq("direct_deposit")
    expect(created.status).to eq("active")
    expect(AuditLog.where(action: "employee#payment_delivery_default_changed", record_id: created.id)).to exist
  end

  it "leaves salary type out for an hourly hire and keeps it for a salaried one" do
    create_hire(payment_delivery_method: "paper_check")
    expect(response).to have_http_status(:created), response.body
    expect(EmployeeChangeRequest.order(:id).last.proposed_changes.keys).not_to include("salary_type")

    create_hire(first_name: "Mara", ssn: "123-45-6780", ssn_confirmation: "123-45-6780",
      employment_type: "salary", salary_type: "per_period", pay_rate: 1500)
    expect(response).to have_http_status(:created), response.body
    expect(EmployeeChangeRequest.order(:id).last.proposed_changes).to include("salary_type" => "per_period")
  end

  it "sends no payment method when none was chosen, and refuses an unknown one" do
    create_hire
    expect(response).to have_http_status(:created), response.body
    expect(EmployeeChangeRequest.order(:id).last.proposed_changes.keys).not_to include("payment_delivery_method")

    expect { create_hire(first_name: "Ione", ssn: "123-45-6781", ssn_confirmation: "123-45-6781", payment_delivery_method: "cash") }
      .not_to change(Employee, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig("details", "payment_delivery_method")).to be_present
  end

  it "still leaves the payment method out of a change to existing staff" do
    worker = create(:employee, :hourly, company: company, payment_delivery_method: "paper_check")

    patch "/api/v1/client/employees/#{worker.id}", params: { employee: { payment_delivery_method: "direct_deposit", pay_rate: 13.5 } }, as: :json

    expect(response).to have_http_status(:ok), response.body
    proposed = EmployeeChangeRequest.where(employee: worker).order(:id).last&.proposed_changes || {}
    expect(proposed.keys).not_to include("payment_delivery_method")
    expect(worker.reload.payment_delivery_method).to eq("paper_check")
  end

  it "refuses a view-only client and an employee" do
    @acting_user = client_viewer
    expect { create_hire(payment_delivery_method: "direct_deposit") }.not_to change(Employee, :count)
    expect(response).to have_http_status(:forbidden)

    @acting_user = employee_user
    expect { create_hire(payment_delivery_method: "direct_deposit") }.not_to change(Employee, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it "keeps the hire in the signed-in client's company and never reaches another company's staff" do
    outsider = create(:employee, :hourly, company: other_company, payment_delivery_method: "paper_check")

    patch "/api/v1/client/employees/#{outsider.id}", params: { employee: { payment_delivery_method: "direct_deposit" } }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(outsider.reload.payment_delivery_method).to eq("paper_check")

    create_hire(payment_delivery_method: "paper_check", company_id: other_company.id)
    expect(response).to have_http_status(:created), response.body
    expect(Employee.order(:id).last.company_id).to eq(company.id)
    expect(other_company.employees.count).to eq(1)
  end
end
