# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee credentials and health certificates", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Cafe LLC") }
  let(:other_company) { create(:company, name: "Other Cafe LLC") }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_cred_staff") }
  let(:accountant) do
    user = create(:user, company: company, role: "accountant", clerk_id: "user_cred_acct")
    create(:company_assignment, company: company, user: user, granted_by: staff)
    user
  end
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_cred_mgr") }
  let(:viewer) do
    create(:user, :with_client_assignment, company: company, role: "client",
      client_access_level: "viewer", clerk_id: "user_cred_viewer")
  end
  let(:portal_employee) { create(:user, company: company, role: "portal_employee", clerk_id: "user_cred_emp") }
  let!(:worker) { create(:employee, company: company, first_name: "Casey", last_name: "Flores") }

  def headers(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def enable_credentials!(target_company = company, client_view: false)
    ModuleSwitch.turn_on!(target_company, "hr.checklists", actor: staff, expected_id: nil) unless ModuleSwitch.on?(target_company, "hr.checklists")
    unless ModuleSwitch.on?(target_company, "hr.credentials")
      ModuleSwitch.turn_on!(target_company, "hr.credentials", actor: staff, expected_id: nil,
        checks: { "credential_type" => "DPHSS Health Certificate defined" })
    end
    if client_view && !ModuleSwitch.on?(target_company, "hr.checklists.client_view")
      ModuleSwitch.turn_on!(target_company, "hr.checklists.client_view", actor: staff, expected_id: nil,
        checks: { "staff_script" => "Passed" })
    end
  end

  it "returns no_content/not_found when hr.credentials is off and retains read-only staff history after turn-off" do
    get "/api/v1/admin/credential_types", headers: headers(staff)
    expect(response).to have_http_status(:no_content)
    get "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff)
    expect(response).to have_http_status(:no_content)
    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: { name: "DPHSS Health Certificate" }
    expect(response).to have_http_status(:not_found)

    enable_credentials!(company, client_view: true)
    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: {
      name: "DPHSS Ordinary Health Certificate",
      category: "health_certificate",
      reminder_days: [ 30, 7, 0 ],
      renewal_note: "Ordinary DPHSS certificates run one year from application."
    }
    expect(response).to have_http_status(:created)
    type_id = response.parsed_body.fetch("id")

    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type_id,
      issued_on: "2026-06-01",
      expires_on: "2027-06-01",
      identifier_last4: "4821",
      paper_location: "Health cert binder, slot 3",
      verify: true
    }
    expect(response).to have_http_status(:created)

    cred_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
    ModuleSwitch.turn_off!(company, "hr.credentials", actor: staff, expected_id: cred_switch.id, reason: "Pause")

    get "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "turned_off_at" => be_present)
    expect(response.parsed_body.fetch("credentials").sole).to include("writable" => false)

    get "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager)
    expect(response).to have_http_status(:no_content)

    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type_id, issued_on: "2026-11-01", expires_on: "2027-11-01"
    }
    expect(response).to have_http_status(:not_found)
  end

  it "tracks renewal history, derived expiry, clean document links, waiver/inactive states, and termination/rehire rules" do
    enable_credentials!(company, client_view: true)

    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: {
      name: "DPHSS Health Certificate", category: "health_certificate", owner_party: "client", reminder_days: [ 30, 7, 0 ]
    }
    type_id = response.parsed_body.fetch("id")

    clean_doc = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: manager, title: "Health Cert Copy",
      category: "misc", file_name: "cert.pdf", file_key: "uploads/test/cert-clean.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    infected_doc = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: manager, title: "Blocked File",
      category: "misc", file_name: "bad.pdf", file_key: "uploads/test/cert-bad.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "infected", visible_to_client: true
    )

    # Rejects linking an infected document.
    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: type_id, issued_on: "2026-01-01", expires_on: "2026-12-10",
      client_document_id: infected_doc.id
    }
    expect(response).to have_http_status(:unprocessable_entity)

    # Client manager records initial credential linked to existing clean document.
    today = PayrollBusinessClock.today
    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: type_id,
      issued_on: (today - 350).iso8601,
      expires_on: (today + 15).iso8601,
      identifier_last4: "9012",
      paper_location: "Office safe",
      client_document_id: clean_doc.id,
      verify: true
    }
    expect(response).to have_http_status(:created)
    first_id = response.parsed_body.fetch("id")
    expect(response.parsed_body).to include(
      "state" => "active",
      "derived_status" => "expiring_soon",
      "days_until_expiry" => 15,
      "identifier_last4" => "9012",
      "verified_by_name" => manager.name
    )
    expect(response.parsed_body.dig("client_document", "id")).to eq(clean_doc.id)
    expect(clean_doc.reload.retained_evidence?).to be(true)

    # Rejects editing printed dates on an existing row.
    patch "/api/v1/client/employees/#{worker.id}/credentials/#{first_id}", headers: headers(manager), as: :json, params: {
      expires_on: (today + 365).iso8601
    }
    expect(response).to have_http_status(:unprocessable_entity)

    # Rejects creating a second active row without replacing the first.
    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: type_id, issued_on: today.iso8601, expires_on: (today + 365).iso8601
    }
    expect(response).to have_http_status(:conflict)

    # Seed renewal task, then renew before expiry -> creates new row, marks old replaced, completes renewal task.
    EmployeeCredentials::ReminderRunner.run_for_company!(company.id, today: today)
    renewal_task = EmployeeHrTask.find_by!(company: company, employee: worker, task_key: "credential_renewal", source_id: first_id)
    expect(renewal_task.status).to eq("open")

    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: type_id,
      issued_on: today.iso8601,
      expires_on: (today + 365).iso8601,
      identifier_last4: "9988",
      paper_location: "Office safe",
      replaces_credential_id: first_id
    }
    expect(response).to have_http_status(:created)
    second_id = response.parsed_body.fetch("id")
    expect(response.parsed_body).to include("derived_status" => "current", "replaces_credential_id" => first_id)
    expect(EmployeeCredential.find(first_id).state).to eq("replaced")
    expect(renewal_task.reload.status).to eq("done")

    # Termination marks active credentials inactive; rehire leaves prior inactive in history and allows a fresh active row.
    EmployeeStatusTransitionService.terminate!(
      employee: worker, actor: staff,
      attributes: { effective_date: today - 1, reason_category: "voluntary" }
    )
    expect(EmployeeCredential.find(second_id).state).to eq("inactive")
    expect(EmployeeCredential.find(second_id).state_reason).to eq("Employee terminated")

    EmployeeStatusTransitionService.reactivate!(
      employee: worker.reload, actor: staff,
      attributes: { effective_date: today }
    )
    expect(EmployeeCredential.find(second_id).state).to eq("inactive")

    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type_id,
      issued_on: today.iso8601,
      expires_on: (today + 365).iso8601,
      paper_location: "Rehire binder"
    }
    expect(response).to have_http_status(:created)
    third_id = response.parsed_body.fetch("id")

    # Explicit waiver requires a reason; staff can waive, client cannot.
    patch "/api/v1/client/employees/#{worker.id}/credentials/#{third_id}", headers: headers(manager), as: :json, params: {
      state: "waived", state_reason: "Client attempted waiver"
    }
    expect(response).to have_http_status(:forbidden)

    patch "/api/v1/admin/employees/#{worker.id}/credentials/#{third_id}", headers: headers(staff), as: :json, params: {
      state: "waived", state_reason: ""
    }
    expect(response).to have_http_status(:unprocessable_entity)

    patch "/api/v1/admin/employees/#{worker.id}/credentials/#{third_id}", headers: headers(staff), as: :json, params: {
      state: "waived", state_reason: "Non-food-handling role assignment"
    }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("state" => "waived", "derived_status" => "waived")
  end

  it "enforces role authorization across accountant, client manager, client viewer, portal employee, view-as, and wrong company" do
    enable_credentials!(company, client_view: true)

    # Accountant cannot create credential types (:manage_client_configuration), but can record employee credentials.
    post "/api/v1/admin/credential_types", headers: headers(accountant), as: :json, params: { name: "Blocked Type" }
    expect(response).to have_http_status(:forbidden)

    # Staff creates a Cornerstone-owned type and a client-owned type.
    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: {
      name: "Cornerstone Compliance Cert", owner_party: "cornerstone"
    }
    cs_type_id = response.parsed_body.fetch("id")

    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: {
      name: "Food Safety Card", owner_party: "client"
    }
    client_type_id = response.parsed_body.fetch("id")

    # Accountant records Cornerstone-owned credential with private staff note.
    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(accountant), as: :json, params: {
      company_credential_type_id: cs_type_id, issued_on: "2026-01-01", expires_on: "2027-01-01",
      paper_location: "Cornerstone vault", note: "Internal note"
    }
    expect(response).to have_http_status(:created)

    # Client manager sees Cornerstone-owned credential as status-only and cannot write to it.
    get "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager)
    expect(response).to have_http_status(:ok)
    cs_row = response.parsed_body.fetch("credentials").sole
    expect(cs_row).to include("status_only" => true, "writable" => false)
    expect(cs_row).not_to have_key("note")
    expect(cs_row).not_to have_key("paper_location")

    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: cs_type_id, issued_on: "2026-01-01", expires_on: "2027-01-01"
    }
    expect(response).to have_http_status(:forbidden)

    # Client viewer can read, cannot create.
    get "/api/v1/client/credential_types", headers: headers(viewer)
    expect(response).to have_http_status(:ok)
    post "/api/v1/client/employees/#{worker.id}/credentials", headers: headers(viewer), as: :json, params: {
      company_credential_type_id: client_type_id, issued_on: "2026-01-01", expires_on: "2027-01-01"
    }
    expect(response).to have_http_status(:forbidden)

    # Portal employee denied on both admin & client routes.
    %w[admin client].each do |ns|
      get "/api/v1/#{ns}/credential_types", headers: headers(portal_employee)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/#{ns}/employees/#{worker.id}/credentials", headers: headers(portal_employee)
      expect(response).to have_http_status(:forbidden)
    end

    # View-as grant is strictly read-only.
    post "/api/v1/auth/view_as", headers: headers(staff), as: :json, params: {
      target_type: "client", target_id: manager.id, reason: "Inspect employee credentials"
    }
    view_headers = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    get "/api/v1/client/employees/#{worker.id}/credentials", headers: view_headers
    expect(response).to have_http_status(:ok)
    post "/api/v1/client/employees/#{worker.id}/credentials", headers: view_headers, as: :json, params: {
      company_credential_type_id: client_type_id, issued_on: "2026-01-01", expires_on: "2027-01-01"
    }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_read_only")

    # Wrong company isolation.
    other_emp = create(:employee, company: other_company)
    get "/api/v1/client/employees/#{other_emp.id}/credentials", headers: headers(manager)
    expect(response).to have_http_status(:not_found)
  end
end
