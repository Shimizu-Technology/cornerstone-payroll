# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Audit attribution for Clerk Sign in as", type: :request, employee_terms_fixture: false do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :org_admin, clerk_id: "user_audit_staff", name: "Fixture Staff") }
  let(:client) { create(:user, :with_client_assignment, company: company, role: :client, clerk_id: "user_audit_client", name: "Fixture Client") }
  let(:thread) { create(:client_portal_thread, company: company, created_by: client, subject: "Example payroll notes") }
  let(:portal_path) { "/api/v1/client/portal_threads/#{thread.id}" }
  let(:company_header) { { "X-Company-Id" => company.id.to_s } }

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
    expect(staff_activity.fetch("headline")).to eq("Sent by Fixture Staff signed in as Fixture Client")
  end

  it "retains the verified Clerk ID when there is no matching staff account" do
    send_message(headers: headers_for(client, act: { sub: "user_unknown_audit_staff" }))

    expect(response).to have_http_status(:created)
    expect(message_audit).to have_attributes(user_id: client.id, real_user_id: nil, view_as_grant_id: nil)
    expect(message_audit.metadata["clerk_sign_in_as"]).to eq("clerk_id" => "user_unknown_audit_staff")
  end

  it "attributes a file request answer to the same staff user" do
    request = PortalFileRequest.create!(company: company, client_portal_thread: thread, requested_by: staff,
      title: "Example time sheet", category: "payroll_source")
    document = create(:client_document, company: company, uploaded_by: client, category: "payroll_source")

    post "/api/v1/client/portal_file_requests/#{request.id}/respond", as: :json,
      params: { document_ids: [ document.id ], body: "Example time sheet attached.", idempotency_key: "fixture-answer" },
      headers: headers_for(client, act: { sub: staff.clerk_id })

    expect(response).to have_http_status(:created)
    expect(request.reload.responded_by_id).to eq(client.id)
    expect(AuditLog.find_by!(action: "portal_file_requests#respond")).to have_attributes(
      user_id: client.id, real_user_id: staff.id, view_as_grant_id: nil
    )
  end

  it "keeps another firm's staff identity out of this firm's activity" do
    other_staff = create(:user, clerk_id: "user_other_firm_staff")
    send_message(headers: headers_for(client, act: { sub: other_staff.clerk_id }))

    expect(response).to have_http_status(:created)
    log = message_audit
    expect(log).to have_attributes(user_id: client.id, real_user_id: nil)
    expect(log.metadata["clerk_sign_in_as"]).to eq("clerk_id" => other_staff.clerk_id)

    get "/api/v1/admin/audit_logs", headers: headers_for(staff)
    expect(response).to have_http_status(:ok)
    activity = response.parsed_body.fetch("data").find { |row| row["id"] == log.id }
    expect(activity.fetch("display_action")).to eq("Sent by an unidentified user signed in as Fixture Client")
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

  [ "user_audit_staff", { sid: "sess_without_actor" }, { sub: 42 } ].each do |malformed|
    it "records that Sign in as was used with a malformed act claim (#{malformed.inspect})" do
      send_message(headers: headers_for(client, act: malformed))

      expect(response).to have_http_status(:created)
      expect(message_audit).to have_attributes(user_id: client.id, real_user_id: nil)
      expect(message_audit.metadata["clerk_sign_in_as"]).to eq({})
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

    get "/api/v1/employee/statements", headers: headers_for(login, act: { sub: staff.clerk_id }).merge("X-Employee-Link-Id" => link.id.to_s)

    expect(response).to have_http_status(:ok)
    expect(AuditLog.find_by!(action: "employee_statement#listed")).to have_attributes(
      user_id: login.id, real_user_id: staff.id, view_as_grant_id: nil
    )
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
