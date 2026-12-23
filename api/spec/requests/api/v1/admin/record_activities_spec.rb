# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::RecordActivities", type: :request do
  let!(:organization) { create(:organization, name: "Activity Firm") }
  let!(:company) { create(:company, organization: organization, name: "Activity Client") }
  let!(:other_company) { create(:company, organization: organization, name: "Other Client") }
  let!(:actor) { create(:user, organization: organization, company: company, role: :manager, name: "Morgan Manager") }
  let!(:employee) { create(:employee, company: company, first_name: "Ada", last_name: "Payroll") }
  let!(:pay_period) { create(:pay_period, company: company) }

  before do
    with_audit_log_owner_escape_hatch { AuditLog.where(record_type: %w[employees pay_periods], action: %w[employees#create pay_periods#create]).delete_all }
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user_id).and_return(actor.id)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_company_id).and_return(company.id)
  end

  it "returns every supported employee alias in stable newest-first order" do
    occurred_at = Time.zone.parse("2026-09-23 09:30:00")
    first = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "employees#update",
      record_type: "Employee",
      record_id: employee.id,
      subject_name: employee.display_name,
      metadata: {
        changed_fields: [ "pay_rate" ],
        before_values: { pay_rate: "18.00" },
        after_values: { pay_rate: "20.00" },
        http_method: "PATCH",
        path: "/api/v1/admin/employees/#{employee.id}",
        response_status: 200
      },
      ip_address: "192.0.2.10",
      user_agent: "Example Browser",
      request_id: "request-activity-1",
      created_at: occurred_at
    )
    second = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "client_employees#update",
      record_type: "client_employees",
      record_id: employee.id,
      subject_name: employee.display_name,
      metadata: {
        http_method: "PATCH",
        path: "/api/v1/client/employees/#{employee.id}",
        response_status: 200
      },
      ip_address: "192.0.2.11",
      user_agent: "Example Client Browser",
      request_id: "request-activity-2",
      created_at: occurred_at
    )
    third = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "employees#update",
      record_type: "employees",
      record_id: employee.id,
      subject_name: employee.display_name,
      created_at: occurred_at + 1.minute
    )
    create(:audit_log, company: company, record_type: "departments", record_id: employee.id)
    create(:audit_log, company: other_company, record_type: "employees", record_id: employee.id)

    get "/api/v1/admin/record_activities/employees/#{employee.id}", params: { page: 1, per_page: 2 }

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("data").pluck("id")).to eq([ third.id, second.id ])
    expect(body.fetch("meta")).to include(
      "current_page" => 1,
      "per_page" => 2,
      "total_count" => 3,
      "total_pages" => 2
    )
    expect(body.dig("data", 1, "id")).to be > first.id
    expect(body.dig("data", 0, "display_action")).to eq("Morgan Manager updated Ada Payroll")
    expect(body.dig("data", 1)).not_to include("actor_email", "ip_address", "request_id", "user_agent")
    expect(body.dig("data", 1, "metadata")).to include("response_status" => 200)
    expect(body.dig("data", 1, "metadata")).not_to include("http_method", "path")
  end

  it "lists the worker's own W-4 and W-9 signed and applied events in their feed" do
    signed = create(:audit_log, company: company, organization: organization, action: "employee_w4#signed",
      record_type: "EmployeeW4Signature", record_id: 9_001, actor_name: employee.full_name,
      metadata: { employee_id: employee.id }, created_at: 2.minutes.ago)
    applied = create(:audit_log, user: actor, company: company, organization: organization, action: "employee_w4#applied",
      record_type: "EmployeeW4Election", record_id: 9_002, subject_name: employee.full_name,
      metadata: { employee_id: employee.id, pay_date: "2027-01-05" }, created_at: 1.minute.ago)
    w9_applied = create(:audit_log, user: actor, company: company, organization: organization, action: "employee_w9#applied",
      record_type: "EmployeeW9ReviewRequest", record_id: 9_003, metadata: { employee_id: employee.id })
    # Another worker's form, and an unrelated event that names this employee in metadata, stay out.
    other = create(:employee, company: company, first_name: "Bo", last_name: "Other")
    create(:audit_log, company: company, action: "employee_w4#signed", record_type: "EmployeeW4Signature", record_id: 9_004,
      metadata: { employee_id: other.id })
    create(:audit_log, company: company, action: "reports#download", record_type: "reports", record_id: 1,
      metadata: { employee_id: employee.id })

    get "/api/v1/admin/record_activities/employees/#{employee.id}"

    expect(response).to have_http_status(:ok)
    rows = response.parsed_body.fetch("data")
    expect(rows.pluck("id")).to eq([ w9_applied.id, applied.id, signed.id ])
    expect(rows.pluck("display_action")).to eq([
      "Morgan Manager applied a Form W-9 for Ada Payroll",
      "Morgan Manager applied a Form W-4 for Ada Payroll",
      "Ada Payroll signed a Form W-4"
    ])
  end

  it "names an in-person W-4 signing for the worker, and a W-9 applied while the TIN is applied for" do
    assisted = create(:audit_log, user: actor, company: company, organization: organization, action: "employee_w4#signed",
      record_type: "EmployeeW4Signature", record_id: 9_011, subject_name: employee.full_name,
      metadata: { employee_id: employee.id, signing_mode: "assisted_in_person", assisted_by_user_id: actor.id },
      created_at: 1.minute.ago)
    exception = create(:audit_log, user: actor, company: company, organization: organization,
      action: "employee_w9#applied_for_exception", record_type: "EmployeeW9ReviewRequest", record_id: 9_012,
      metadata: { employee_id: employee.id, submission_id: 9_013 })

    get "/api/v1/admin/record_activities/employees/#{employee.id}"

    rows = response.parsed_body.fetch("data")
    expect(rows.pluck("id")).to eq([ exception.id, assisted.id ])
    expect(rows.pluck("display_action")).to eq([
      "Morgan Manager applied a Form W-9 (TIN applied for) for Ada Payroll",
      "Ada Payroll signed a Form W-4 in person (assisted by Morgan Manager)"
    ])
  end

  it "returns pay-period activity for accountants" do
    accountant = create(:user, organization: organization, company: company, role: :accountant)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user).and_return(accountant)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user_id).and_return(accountant.id)
    log = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "pay_periods#approve",
      record_type: "PayPeriod",
      record_id: pay_period.id,
      ip_address: "192.0.2.20",
      user_agent: "Accountant Browser",
      request_id: "request-accountant-1",
      metadata: { http_method: "POST", path: "/api/v1/admin/pay_periods/#{pay_period.id}/approve" }
    )

    get "/api/v1/admin/record_activities/pay_periods/#{pay_period.id}"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to eq([ log.id ])
    expect(response.parsed_body.dig("data", 0)).to include(
      "actor_email" => actor.email,
      "ip_address" => "192.0.2.20",
      "user_agent" => "Accountant Browser",
      "request_id" => "request-accountant-1"
    )
    expect(response.parsed_body.dig("data", 0, "metadata")).to include("http_method" => "POST")
  end

  it "includes only reports explicitly linked to the pay period" do
    linked = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "reports#payroll_register_pdf",
      event_category: "export",
      record_type: "reports",
      record_id: pay_period.id,
      metadata: { pay_period_id: pay_period.id }
    )
    collision = create(
      :audit_log,
      user: actor,
      organization: organization,
      company: company,
      action: "reports#update_quarterly_compliance_packet_task",
      event_category: "activity",
      record_type: "reports",
      record_id: pay_period.id,
      metadata: {}
    )

    get "/api/v1/admin/record_activities/pay_periods/#{pay_period.id}"

    ids = response.parsed_body.fetch("data").pluck("id")
    expect(ids).to include(linked.id)
    expect(ids).not_to include(collision.id)
  end

  it "does not reveal records from another company" do
    foreign_employee = create(:employee, company: other_company)

    get "/api/v1/admin/record_activities/employees/#{foreign_employee.id}"

    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body.fetch("error")).to eq("Record not found")
  end

  it "rejects unsupported record types without querying arbitrary models" do
    get "/api/v1/admin/record_activities/users/#{actor.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "keeps record activity unavailable to client portal users" do
    client_user = create(:user, organization: organization, company: company, role: :client)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user).and_return(client_user)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user_id).and_return(client_user.id)

    get "/api/v1/admin/record_activities/employees/#{employee.id}"

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("error")).to eq("Staff access required")
  end
  it "returns the company creator and exact company history" do
    Current.user = actor
    tracked = create(:company, organization: organization)
    create(:company_assignment, user: actor, company: tracked)
    Current.reset
    # The creating request's audit row (Auditable) is what history shows.
    AuditLog.record!(user: actor, company_id: tracked.id, organization_id: organization.id, action: "companies#create",
      record_type: "companies", record_id: tracked.id, subject_name: tracked.name)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_company_id).and_return(tracked.id)
    get "/api/v1/admin/record_activities/companies/#{tracked.id}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("creator", "name")).to eq(actor.name)
    expect(response.parsed_body.dig("data", 0, "action")).to eq("companies#create")
  end

  it "does not infer a creator for pre-tracking records" do
    get "/api/v1/admin/record_activities/employees/#{employee.id}"
    expect(response.parsed_body["creator"]).to be_nil
  end

  it "denies unauthenticated requests" do
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user).and_return(nil)
    allow_any_instance_of(Api::V1::Admin::RecordActivitiesController).to receive(:current_user_id).and_return(nil)
    get "/api/v1/admin/record_activities/employees/#{employee.id}"
    expect(response).to have_http_status(:unauthorized)
  end
  it "keeps company history readable while a workspace copy is preparing" do
    company.update!(migration_source_company: other_company, payroll_environment: "migration_rehearsal", migration_rehearsal_status: "pending", test_workspace_purpose: "sandbox")
    create(:company_assignment, user: actor, company: company, workspace_access_level: "reviewer")
    get "/api/v1/admin/record_activities/companies/#{company.id}"
    expect(response).to have_http_status(:ok)
  end
end
