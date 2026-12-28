# frozen_string_literal: true

require "rails_helper"

# Lane 3 review: a client-added new hire reads "Waiting for approval" only
# while its request is pending, "Not approved" after a rejection, and shows on
# the Employees page's default list without joining pickers or counts.
RSpec.describe "Client new hire approval state", type: :request do
  let!(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let!(:client_manager) { create(:user, company: company, organization: organization, role: "client", email: "manager.state@example.test") }
  let!(:staff_admin) { create(:user, company: company, organization: organization, role: "admin", email: "admin.state@example.test") }
  let!(:working) { create(:employee, :hourly, company: company, first_name: "Noel", last_name: "Tamar") }
  let!(:plain_inactive) { create(:employee, :hourly, company: company, first_name: "Ione", last_name: "Rest", status: "inactive") }

  before do
    [ client_manager, staff_admin ].each { |user| CompanyAssignment.create!(user: user, company: company) }
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user).and_return(client_manager)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user_id).and_return(client_manager.id)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company).and_return(company)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(staff_admin)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user_id).and_return(staff_admin.id)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company).and_return(company)
  end

  def add_hire(first_name, ssn)
    post "/api/v1/client/employees", params: { employee: {
      first_name: first_name, last_name: "Okabe", ssn: ssn, ssn_confirmation: ssn,
      employment_type: "hourly", pay_rate: 9.25, pay_frequency: "biweekly", filing_status: "single",
      hire_date: "2026-12-20", w4_effective_on: "2026-12-20",
      address_line1: "12 Sample Way", city: "Hagatna", state: "GU", zip: "96910"
    } }, as: :json
    expect(response).to have_http_status(:created), response.body
    Employee.find(response.parsed_body.dig("data", "id"))
  end

  def client_state(employee)
    get "/api/v1/client/employees/#{employee.id}"
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("data", "new_hire_approval_state")
  end

  def admin_state(employee)
    get "/api/v1/admin/employees/#{employee.id}"
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("data", "new_hire_approval_state")
  end

  def list_states(params)
    get "/api/v1/client/employees", params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data").to_h { |row| [ row.fetch("first_name"), row["new_hire_approval_state"] ] }
  end

  it "is waiting while pending, not approved after a rejection, and waiting again after a corrected resubmission" do
    wren = add_hire("Wren", "123-45-6789")
    expect(client_state(wren)).to eq("waiting")
    expect(admin_state(wren)).to eq("waiting")

    EmployeeChangeRequest.where(employee: wren).sole.reject!(actor: staff_admin, review_notes: "Pay rate is below minimum wage.")
    expect(wren.reload.portal_pending_approval).to be(true)
    expect(client_state(wren)).to eq("not_approved")
    expect(admin_state(wren)).to eq("not_approved")
    expect(list_states(status: "active", include_new_hires: "true")).to include("Wren" => "not_approved")

    patch "/api/v1/client/employees/#{wren.id}", params: { employee: { pay_rate: 10.5 } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(EmployeeChangeRequest.where(employee: wren).order(:id).last).to be_pending
    expect(client_state(wren)).to eq("waiting")

    EmployeeChangeRequest.where(employee: wren).pending.sole.apply!(actor: staff_admin)
    expect(client_state(wren)).to be_nil
  end

  it "gives a plain inactive person and an active one no state" do
    expect(client_state(plain_inactive)).to be_nil
    expect(admin_state(plain_inactive)).to be_nil
    expect(client_state(working)).to be_nil
  end

  it "lists new hires on the Employees page's default list only when asked, and never other inactive people" do
    add_hire("Wren", "123-45-6789")

    expect(list_states(status: "active", include_new_hires: "true")).to eq("Noel" => nil, "Wren" => "waiting")
    # Pickers, payroll files and counts keep asking for plain "active".
    expect(list_states(status: "active").keys).to eq([ "Noel" ])
    expect(list_states(status: "inactive", include_new_hires: "true").keys).to contain_exactly("Ione", "Wren")
  end

  it "computes the state for a whole page in one query" do
    add_hire("Wren", "123-45-6789")
    count_queries = lambda do
      queries = 0
      callback = ->(*, payload) { queries += 1 if payload[:sql].include?("employee_change_requests") && payload[:name] != "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        list_states(status: "active", include_new_hires: "true")
        get "/api/v1/admin/employees", params: { status: "inactive" }
      end
      queries
    end
    with_one = count_queries.call

    add_hire("Mara", "123-45-6780")
    add_hire("Kit", "123-45-6781")
    expect(count_queries.call).to eq(with_one)
    expect(list_states(status: "active", include_new_hires: "true")).to include("Wren" => "waiting", "Mara" => "waiting", "Kit" => "waiting")
  end
end
