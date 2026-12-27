# frozen_string_literal: true

require "rails_helper"

# Lane 3 (payroll usability): a former employee's page shows when employment
# ended and, when it differs, the last day worked. Only the date, never the
# reason or internal notes.
RSpec.describe "Former employee last day", type: :request do
  let!(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let!(:other_company) { create(:company, organization: organization, name: "Harbor Finch Market") }
  let!(:client_manager) { create(:user, company: company, organization: organization, role: "client", email: "manager.lastday@example.test") }
  let!(:client_viewer) do
    create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer",
      email: "viewer.lastday@example.test")
  end
  let!(:employee_user) { create(:user, company: company, organization: organization, role: "employee", email: "worker.lastday@example.test") }
  let!(:staff_admin) { create(:user, company: company, organization: organization, role: "admin", email: "admin.lastday@example.test") }
  let(:today) { PayrollBusinessClock.today }
  let!(:former) { create(:employee, :hourly, company: company, first_name: "Noel", last_name: "Tamar") }
  let!(:outsider) { create(:employee, :hourly, company: other_company) }

  before do
    @acting_user = client_manager
    [ client_manager, client_viewer, employee_user, staff_admin ].each { |user| CompanyAssignment.create!(user: user, company: company) }
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user) { @acting_user }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user_id) { @acting_user.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company).and_return(company)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(staff_admin)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user_id).and_return(staff_admin.id)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company).and_return(company)

    EmployeeStatusTransitionService.terminate!(employee: former, actor: staff_admin, attributes: {
      effective_date: today - 2, last_worked_on: today - 5, reason_category: "involuntary", internal_notes: "Private staff note"
    })
  end

  it "gives managers and viewers of the same company the dates, without the reason or notes" do
    event = former.employee_status_events.sole
    expect(event).to have_attributes(internal_notes: "Private staff note", reason_category: "involuntary")
    [ client_manager, client_viewer ].each do |user|
      @acting_user = user
      get "/api/v1/client/employees/#{former.id}"

      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body.fetch("data")
      expect(data).to include("status" => "terminated", "termination_date" => (today - 2).iso8601, "last_worked_on" => (today - 5).iso8601)
      expect(response.body).not_to include("Private staff note")
      expect(response.body).not_to include("involuntary")
      expect(data.keys).not_to include("internal_notes", "reason_category", "status_history")
    end
  end

  it "gives an active employee no last day" do
    get "/api/v1/client/employees/#{create(:employee, :hourly, company: company).id}"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "last_worked_on")).to be_nil
  end

  it "refuses another company's employee and an employee login" do
    get "/api/v1/client/employees/#{outsider.id}"
    expect(response).to have_http_status(:not_found)

    @acting_user = employee_user
    get "/api/v1/client/employees/#{former.id}"
    expect(response).to have_http_status(:forbidden)
  end

  it "gives staff the same last day on their page" do
    get "/api/v1/admin/employees/#{former.id}"

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "last_worked_on")).to eq((today - 5).iso8601)
  end

  it "returns the last day with the person after a termination, but not on lists" do
    leaver = create(:employee, :hourly, company: company, first_name: "Kit", last_name: "Sample")

    post "/api/v1/admin/employees/#{leaver.id}/terminate",
      params: { termination: { effective_date: (today - 1).iso8601, last_worked_on: (today - 3).iso8601, reason_category: "voluntary" } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "last_worked_on")).to eq((today - 3).iso8601)

    get "/api/v1/client/employees", params: { status: "terminated" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").map { |row| row.key?("last_worked_on") }.uniq).to eq([ false ])
    get "/api/v1/admin/employees", params: { status: "terminated" }
    expect(response.parsed_body.fetch("data").map { |row| row.key?("last_worked_on") }.uniq).to eq([ false ])
  end

  it "never shows an earlier separation's last day" do
    EmployeeStatusTransitionService.reactivate!(employee: former.reload, actor: staff_admin, attributes: { effective_date: (today - 1).iso8601 })
    # A W-2/1099 reclassification ends the old record without a status event.
    former.reload.update!(status: "terminated", termination_date: today)

    expect(former.separation_last_worked_on).to be_nil
    get "/api/v1/client/employees/#{former.id}"
    expect(response.parsed_body.dig("data", "last_worked_on")).to be_nil
  end
end
