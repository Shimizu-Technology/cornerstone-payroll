# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Audit attribution for Clerk Sign in as", type: :request, employee_terms_fixture: false do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :org_admin, clerk_id: "user_audit_staff", name: "Fixture Staff") }
  let(:client) { create(:user, :with_client_assignment, company: company, role: :client, clerk_id: "user_audit_client", name: "Fixture Client") }
  let(:thread) { create(:client_portal_thread, company: company, created_by: client, subject: "Example payroll notes") }
  let(:portal_path) { "/api/v1/client/portal_threads/#{thread.id}" }
  let(:company_header) { { "X-Company-Id" => company.id.to_s } }
  let(:dashboard_claim) { { iss: "https://dashboard.clerk.com", sub: "user_dashboard_fixture", sid: "sess_dashboard_actor" } }
  let(:dashboard_session_id) { "sess_dashboard_sign_in" }

  def dashboard_headers(user, **options)
    headers_for(user, act: dashboard_claim, sid: dashboard_session_id, **options)
  end

  def dashboard_snapshot
    dashboard_claim.stringify_keys.merge("token_sid" => dashboard_session_id, "organization_id" => company.organization_id)
  end

  def dashboard_details
    { "account_id" => dashboard_claim[:sub], "actor_session_id" => dashboard_claim[:sid], "session_id" => dashboard_session_id }
  end

  def expect_no_dashboard_ids
    expect(response.body).not_to include(*dashboard_details.values)
  end

  def clear_shared_email_under_dashboard
    email = "shared-fixture@example.test"
    employees = create_list(:employee, 2, company: company, email: email)
    EmployeePlaceholderEmail.create!(organization: company.organization, email: email, marked_by: staff)

    post "/api/v1/admin/employee_contact_hygiene/clear_shared_emails", params: { email: email }, as: :json, headers: dashboard_headers(staff)
    expect(response).to have_http_status(:ok)
    employees
  end

  def headers_for(user, **claims)
    company_header.merge(bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true, **claims))
  end

  def send_message(headers:, path: portal_path, **params)
    post "#{path}/messages", params: { body: "Example hours are ready." }.merge(params), headers: headers, as: :json
  end

  def message_audit
    AuditLog.find_by!(action: "client_portal_messages#create", record_id: response.parsed_body.dig("data", "id"))
  end

  it "records the matching staff user and shows the attribution only in staff activity" do
    allow(User).to receive(:find_by).and_call_original
    send_message(headers: headers_for(client, act: { sub: staff.clerk_id }))

    expect(response).to have_http_status(:created)
    expect(User).to have_received(:find_by).with(hash_including(clerk_id: staff.clerk_id)).once
    message_id = response.parsed_body.dig("data", "id")
    expect(ClientPortalMessage.find(message_id).author_id).to eq(client.id)
    expect(message_audit).to have_attributes(user_id: client.id, real_user_id: staff.id, view_as_grant_id: nil,
      actor_name: client.name, organization_id: company.organization_id, company_id: company.id)
    expect(response.body).not_to include(staff.name, staff.email, staff.clerk_id)

    get "#{portal_path}/activity", headers: headers_for(client)
    expect(response).to have_http_status(:ok)
    client_activity = response.parsed_body.fetch("data").find { |row| row["action"] == "client_portal_messages#create" }
    expect(client_activity.fetch("headline")).to eq("Fixture Client sent a message in Example payroll notes")
    expect(response.body).not_to include(staff.name, staff.email, staff.clerk_id)

    get portal_path.sub("/client/", "/admin/") + "/activity", headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    staff_activity = response.parsed_body.fetch("data").find { |row| row["action"] == "client_portal_messages#create" }
    expect(staff_activity.fetch("headline")).to eq(
      "Fixture Client sent a message in Example payroll notes · Fixture Staff signed in as Fixture Client"
    )
  end

  it "records the dashboard actor and shows its IDs only in same-firm audit details and CSV" do
    allow(User).to receive(:find_by).and_call_original
    send_message(headers: dashboard_headers(client))

    expect(response).to have_http_status(:created)
    expect(User).not_to have_received(:find_by).with(hash_including(clerk_id: dashboard_claim[:sub]))
    log = message_audit
    expect(log).to have_attributes(user_id: client.id, real_user_id: nil, view_as_grant_id: nil, actor_name: client.name)
    expect(log.metadata["clerk_sign_in_as"]).to eq(dashboard_snapshot)
    expect_no_dashboard_ids

    get "#{portal_path}/activity", headers: headers_for(client)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("headline")).to include("Fixture Client sent a message in Example payroll notes")
    expect_no_dashboard_ids

    headline = "Fixture Client sent a message in Example payroll notes · by someone signed in as Fixture Client from the Clerk dashboard"
    get portal_path.sub("/client/", "/admin/") + "/activity", headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("headline")).to include(headline)
    expect_no_dashboard_ids

    get "/api/v1/admin/audit_logs", params: { event_action: log.action }, headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").sole).to include("display_action" => headline,
      "metadata" => hash_including("clerk_sign_in_as" => dashboard_details))

    get "/api/v1/admin/audit_logs/export", params: { event_action: log.action }, headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    csv_row = CSV.parse(response.body, headers: true).first
    expect(csv_row["Activity"]).to eq(headline)
    expect(JSON.parse(csv_row["Advanced details"]).fetch("clerk_sign_in_as")).to eq(dashboard_details)

    other_admin = create(:user, role: :super_admin, clerk_id: "user_other_audit_admin")
    get "/api/v1/admin/audit_logs", params: { event_action: log.action }, headers: bearer(other_admin.clerk_id, fva: [ 1, 1 ])
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to include(log.id)
    expect_no_dashboard_ids
  end

  it "retains the verified Clerk ID when there is no matching staff account" do
    send_message(headers: headers_for(client, act: { sub: "user_unknown_audit_staff" }))

    expect(response).to have_http_status(:created)
    expect(message_audit).to have_attributes(user_id: client.id, real_user_id: nil, view_as_grant_id: nil)
    expect(message_audit.metadata["clerk_sign_in_as"]).to include("sub" => "user_unknown_audit_staff")
  end

  it "attributes a file request answer to the dashboard session while keeping its client responder" do
    request = PortalFileRequest.create!(company: company, client_portal_thread: thread, requested_by: staff,
      title: "Example time sheet", category: "payroll_source")
    document = create(:client_document, company: company, uploaded_by: client, category: "payroll_source")

    post "/api/v1/client/portal_file_requests/#{request.id}/respond", as: :json,
      params: { document_ids: [ document.id ], body: "Example time sheet attached.", idempotency_key: "fixture-answer" },
      headers: dashboard_headers(client)

    expect(response).to have_http_status(:created)
    expect(request.reload.responded_by_id).to eq(client.id)
    expect(AuditLog.find_by!(action: "portal_file_requests#respond")).to have_attributes(
      user_id: client.id, real_user_id: nil, view_as_grant_id: nil, metadata: hash_including("clerk_sign_in_as" => dashboard_snapshot)
    )
    expect_no_dashboard_ids
  end

  it "keeps another firm's staff identity out of this firm's activity" do
    other_staff = create(:user, clerk_id: "user_other_firm_staff")
    send_message(headers: headers_for(client, act: { sub: other_staff.clerk_id }))

    expect(response).to have_http_status(:created)
    log = message_audit
    expect(log).to have_attributes(user_id: client.id, real_user_id: nil)
    expect(log.metadata["clerk_sign_in_as"]).to include("sub" => other_staff.clerk_id)

    get "/api/v1/admin/audit_logs", headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    activity = response.parsed_body.fetch("data").find { |row| row["id"] == log.id }
    expect(activity.fetch("display_action")).to eq("Fixture Client sent a message in Example payroll notes · support sign-in as Fixture Client")
    expect(response.body).not_to include(other_staff.name, other_staff.email, other_staff.clerk_id)
  end

  it "ignores attribution from headers and parameters and clears it between requests" do
    send_message(headers: headers_for(client, act: { sub: staff.clerk_id }))
    expect(response).to have_http_status(:created)

    send_message(headers: headers_for(client).merge("X-Clerk-Actor-Id" => staff.clerk_id),
      act: { sub: staff.clerk_id }, real_user_id: staff.id)

    expect(response).to have_http_status(:created)
    expect(message_audit).to have_attributes(user_id: client.id, real_user_id: client.id)
    expect(message_audit.metadata).not_to have_key("clerk_sign_in_as")
  end

  [ nil, "user_audit_staff", { sid: "sess_without_actor" }, { sub: 42 } ].each do |malformed|
    it "records that Sign in as was used with a malformed act claim (#{malformed.inspect})" do
      send_message(headers: headers_for(client, act: malformed))

      expect(response).to have_http_status(:created)
      expect(message_audit).to have_attributes(user_id: client.id, real_user_id: nil)
      expect(message_audit.metadata["clerk_sign_in_as"]).to include("token_sid" => "sess_#{client.clerk_id}")
      expect(message_audit.metadata["clerk_sign_in_as"]).not_to have_key("sub")
    end
  end

  it "still refuses a view-only client even if the verified actor can write" do
    client.update!(client_access_level: "viewer")

    expect do
      send_message(headers: headers_for(client, act: { sub: staff.clerk_id }))
    end.not_to change(ClientPortalMessage, :count)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "client_view_only")
    expect(AuditLog.find_by!(action: "portal_access#failed")).to have_attributes(user_id: client.id, real_user_id: staff.id)
  end

  it "also attributes an employee portal read that uses its separate Clerk login" do
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { employee_portal: { features: { stubs: true } } }
    )
    activate_employee_app!(company)
    employee = create(:employee, company: company)
    login = create(:user, company: company, role: :portal_employee, clerk_id: "user_employee_portal_audit")
    link = EmployeeAccountLink.create!(employee: employee, company: company, user: login, status: "active")

    get "/api/v1/employee/statements", headers: dashboard_headers(login).merge("X-Employee-Link-Id" => link.id.to_s)

    expect(response).to have_http_status(:ok)
    expect(AuditLog.find_by!(action: "employee_statement#listed")).to have_attributes(
      user_id: login.id, real_user_id: nil, view_as_grant_id: nil, metadata: hash_including("clerk_sign_in_as" => dashboard_snapshot)
    )
    expect_no_dashboard_ids
  end

  it "shows the attribution on staff payday activity without adding IDs to either feed" do
    period = PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15),
      source: "pay_period")
    Current.set(clerk_sign_in_as: ClerkSignInAs.from_verified_token("act" => dashboard_claim.stringify_keys, "sid" => dashboard_session_id)) do
      PayrollSubmissions::Audit.record!(actor: client, period: period, action: "payroll_submissions#create")
    end

    get "/api/v1/client/payroll_submission_periods/#{period.ref}/activity", headers: headers_for(client)
    expect(response).to have_http_status(:ok)
    client_headline = response.parsed_body.fetch("data").sole.fetch("headline")
    expect(client_headline).to start_with("Fixture Client sent payroll files for ")
    expect(client_headline).not_to include("Clerk")
    expect_no_dashboard_ids

    get "/api/v1/admin/payroll_submission_periods/#{period.ref}/activity", headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").sole.fetch("headline"))
      .to eq("#{client_headline} · by someone signed in as Fixture Client from the Clerk dashboard")
    expect_no_dashboard_ids
  end

  it "stores dashboard attribution for every bulk-cleared employee and returns the IDs in Activity history" do
    employees = clear_shared_email_under_dashboard

    logs = AuditLog.where(action: "employees#clear_shared_email").to_a
    expect(logs.map(&:record_id)).to match_array(employees.map(&:id))
    expect(logs).to all(have_attributes(actor_type: "staff_user", user_id: staff.id, real_user_id: nil,
      metadata: hash_including("clerk_sign_in_as" => dashboard_snapshot, "bulk_clear" => true)))

    get "/api/v1/admin/audit_logs", params: { event_action: "employees#clear_shared_email" }, headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    activity = response.parsed_body.fetch("data")
    expect(activity.pluck("id")).to match_array(logs.map(&:id))
    expect(activity).to all(include("metadata" => hash_including("clerk_sign_in_as" => dashboard_details)))
  end

  it "limits an employee record's Clerk IDs to staff with audit history access" do
    employee = clear_shared_email_under_dashboard.first
    log = AuditLog.find_by!(action: "employees#clear_shared_email", record_id: employee.id)
    path = "/api/v1/admin/record_activities/employees/#{employee.id}"

    get path, headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    event = response.parsed_body.fetch("data").find { |row| row["id"] == log.id }
    expect(event).to include("metadata" => hash_including("clerk_sign_in_as" => dashboard_details, "bulk_clear" => true))

    manager = create(:user, company: company, role: :manager, clerk_id: "user_audit_manager")
    create(:company_assignment, user: manager, company: company)
    get path, headers: headers_for(manager)
    expect(response).to have_http_status(:ok)
    event = response.parsed_body.fetch("data").find { |row| row["id"] == log.id }
    expect(event.fetch("metadata")).to include("bulk_clear" => true)
    expect(event.fetch("metadata")).not_to have_key("clerk_sign_in_as")
    expect_no_dashboard_ids
  end

  it "keeps the firm and Clerk IDs on an entry written without its organization" do
    sign_in_as = ClerkSignInAs.from_verified_token("act" => dashboard_claim.stringify_keys, "sid" => dashboard_session_id)
    log = Current.set(clerk_sign_in_as: sign_in_as) do
      AuditLog.create!(company_id: company.id, user_id: staff.id, action: "timekeeping_assignments#create_site",
        record_type: "TimekeepingSite", record_id: 1, event_category: "activity", metadata: { name: "Fixture Site" })
    end

    expect(log.organization_id).to eq(company.organization_id)
    expect(log.staff_display_metadata(staff_organization_id: company.organization_id)).to include("clerk_sign_in_as" => dashboard_details)
  end

  it "still refuses an employee login in the client namespace" do
    employee = create(:user, company: company, role: :employee, clerk_id: "user_audit_employee")
    expect do
      send_message(headers: headers_for(employee, act: { sub: staff.clerk_id }))
    end.not_to change(ClientPortalMessage, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it "still refuses another company even if the verified actor has access" do
    other_company = create(:company, organization: company.organization)
    other_thread = create(:client_portal_thread, company: other_company)
    expect do
      send_message(headers: headers_for(client, act: { sub: staff.clerk_id }).merge("X-Company-Id" => other_company.id.to_s),
        path: "/api/v1/client/portal_threads/#{other_thread.id}")
    end.not_to change(ClientPortalMessage, :count)
    expect(response).to have_http_status(:forbidden)
  end
end
