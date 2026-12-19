# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee credentials and health certificates", type: :request do
  include UploadScanHelpers
  include ActiveJob::TestHelper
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

  def enable_credentials!(target_company = company, client_view: false, default_type_name: "Initial Health Certificate")
    ModuleSwitch.turn_on!(target_company, "hr.checklists", actor: staff, expected_id: nil) unless ModuleSwitch.on?(target_company, "hr.checklists")
    unless CompanyCredentialType.where(company_id: target_company.id, status: "active").exists?
      EmployeeCredentials::Manager.create_type!(
        company: target_company, actor: staff, attrs: { name: default_type_name }
      )
    end
    unless ModuleSwitch.on?(target_company, "hr.credentials")
      ModuleSwitch.turn_on!(target_company, "hr.credentials", actor: staff, expected_id: nil)
    end
    if client_view && !ModuleSwitch.on?(target_company, "hr.checklists.client_view")
      ModuleSwitch.turn_on!(target_company, "hr.checklists.client_view", actor: staff, expected_id: nil,
        checks: { "staff_script" => "Passed" })
    end
  end

  it "allows pre-activation credential type setup with zero tasks/reminders, blocks turn-on without an active type, and retains read-only employee history after turn-off" do
    # Before activation: admin setup screen is available (labeled not active yet), client sees 204, employee credentials stay off.
    get "/api/v1/admin/credential_types", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "turned_off_at" => nil, "never_activated" => true, "can_manage" => true)
    get "/api/v1/admin/credential_types", headers: headers(accountant)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "never_activated" => true, "can_manage" => false)
    get "/api/v1/client/credential_types", headers: headers(manager)
    expect(response).to have_http_status(:no_content)
    get "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff)
    expect(response).to have_http_status(:no_content)

    # Accountant cannot create credential types even in setup mode.
    post "/api/v1/admin/credential_types", headers: headers(accountant), as: :json, params: { name: "Blocked Type" }
    expect(response).to have_http_status(:forbidden)

    # Turning on hr.credentials before any active credential type exists is refused by the server.
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
    patch "/api/v1/admin/companies/#{company.id}/module_switches", headers: headers(staff), as: :json, params: {
      key: "hr.credentials", on: true, expected_id: nil, checks: { credential_type: "Typed bypass" }
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq(ModuleSwitch::CREDENTIALS_BLOCKER)

    # Admin configures a credential type before activation -> zero tasks, zero reminders, zero employee credentials.
    post "/api/v1/admin/credential_types", headers: headers(staff), as: :json, params: {
      name: "DPHSS Ordinary Health Certificate",
      category: "health_certificate",
      reminder_days: [ 30, 7, 0 ],
      renewal_note: "Ordinary DPHSS certificates run one year from application."
    }
    expect(response).to have_http_status(:created)
    type_id = response.parsed_body.fetch("id")
    expect(EmployeeHrTask.where(company: company)).to be_empty
    expect(PortalNotificationEvent.where(company: company)).to be_empty
    expect(EmployeeCredential.where(company: company)).to be_empty

    # Employee credential recording stays blocked until hr.credentials is turned on.
    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type_id, issued_on: "2026-06-01", expires_on: "2027-06-01"
    }
    expect(response).to have_http_status(:not_found)

    # Practice copy stays completely off for credential type setup.
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    get "/api/v1/admin/credential_types", headers: headers(staff, company_id: practice.id)
    expect(response).to have_http_status(:no_content)
    post "/api/v1/admin/credential_types", headers: headers(staff, company_id: practice.id), as: :json, params: {
      name: "Practice Type"
    }
    expect(response).to have_http_status(:not_found)

    # Now turning on hr.credentials succeeds with server-verified active type.
    enable_credentials!(company, client_view: true)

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
    get "/api/v1/client/credential_types", headers: headers(manager)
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

    # Termination enqueues deactivation after commit (never inside termination transaction);
    # rehire leaves prior inactive in history and allows a fresh active row.
    perform_enqueued_jobs(only: DeactivateEmployeeCredentialsForTerminationJob) do
      EmployeeStatusTransitionService.terminate!(
        employee: worker, actor: staff,
        attributes: { effective_date: today - 1, reason_category: "voluntary" }
      )
    end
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

  it "uses explicit status-only client serializers for Cornerstone items and respects document visibility across manager, viewer, and view-as" do
    enable_credentials!(company, client_view: true)

    cs_type = EmployeeCredentials::Manager.create_type!(
      company: company, actor: staff,
      attrs: { name: "Cornerstone Background Check", owner_party: "cornerstone", renewal_note: "Internal Cornerstone SOP" }
    )
    client_type = EmployeeCredentials::Manager.create_type!(
      company: company, actor: staff,
      attrs: { name: "DPHSS Health Certificate", owner_party: "client", renewal_note: "Renew at DPHSS" }
    )

    staff_only_doc = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: staff, title: "Internal Staff Scan",
      category: "misc", file_name: "internal-only.pdf", file_key: "uploads/test/internal-only.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: false
    )

    EmployeeCredentials::Manager.record!(
      employee: worker, actor: staff,
      attrs: {
        company_credential_type_id: cs_type.id,
        issued_on: "2026-01-01",
        expires_on: "2027-01-01",
        identifier_last4: "7788",
        paper_location: "Cornerstone locked cabinet",
        client_document_id: staff_only_doc.id,
        verify: true,
        note: "Internal staff verification note"
      }
    )

    EmployeeCredentials::Manager.record!(
      employee: worker, actor: staff,
      attrs: {
        company_credential_type_id: client_type.id,
        issued_on: "2026-01-01",
        expires_on: "2027-01-01",
        identifier_last4: "1234",
        paper_location: "Client binder",
        client_document_id: staff_only_doc.id,
        verify: true,
        note: "Client-owned with internal doc"
      }
    )

    # Client cannot probe or link a staff-only document ID.
    other_worker = create(:employee, company: company, first_name: "Devon", last_name: "Santos")
    post "/api/v1/client/employees/#{other_worker.id}/credentials", headers: headers(manager), as: :json, params: {
      company_credential_type_id: client_type.id, issued_on: "2026-01-01", client_document_id: staff_only_doc.id
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("Linked document was not found for this company")

    # Client-owned credential linked to a visible document DOES include client_document.
    other_visible_doc = ClientDocument.create!(
      company: company, employee: other_worker, uploaded_by: manager, title: "Shared Cert Scan",
      category: "misc", file_name: "shared.pdf", file_key: "uploads/test/shared.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    EmployeeCredentials::Manager.record!(
      employee: other_worker, actor: manager,
      attrs: {
        company_credential_type_id: client_type.id, issued_on: "2026-01-01", expires_on: "2027-01-01",
        client_document_id: other_visible_doc.id
      },
      client_audience: true
    )

    post "/api/v1/auth/view_as", headers: headers(staff), as: :json, params: {
      target_type: "client", target_id: manager.id, reason: "Verify client serialization"
    }
    view_as_headers = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

    [ headers(manager), headers(viewer), view_as_headers ].each do |client_headers|
      get "/api/v1/client/employees/#{worker.id}/credentials", headers: client_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body

      cs_type_json = body.fetch("credential_types").find { |t| t.fetch("id") == cs_type.id }
      expect(cs_type_json).not_to have_key("renewal_note")
      expect(body.fetch("linkable_documents").map { |d| d.fetch("id") }).not_to include(staff_only_doc.id)

      cs_row = body.fetch("credentials").find { |c| c.fetch("company_credential_type_id") == cs_type.id }
      expect(cs_row).to include("status_only" => true, "writable" => false, "derived_status" => be_present)
      %w[
        identifier_last4 verified_by_name recorded_by_name state_changed_by_name
        paper_location state_reason state_changed_at note renewal_note
        replaces_credential_id replaced_by_credential_id client_document
      ].each do |forbidden_key|
        expect(cs_row).not_to have_key(forbidden_key)
      end

      client_row = body.fetch("credentials").find { |c| c.fetch("company_credential_type_id") == client_type.id }
      expect(client_row).not_to have_key("client_document")
      expect(client_row["verified_by_name"]).to be_nil
      expect(client_row["recorded_by_name"]).to be_nil
      expect(response.body).not_to include(staff_only_doc.title, staff_only_doc.file_name, staff.name)

      get "/api/v1/client/credential_types", headers: client_headers
      expect(response).to have_http_status(:ok)
      overview_cs_type = response.parsed_body.fetch("credential_types").find { |t| t.fetch("id") == cs_type.id }
      expect(overview_cs_type).not_to have_key("renewal_note")
      expect(overview_cs_type).not_to have_key("applies_to")

      get "/api/v1/client/employees/#{other_worker.id}/credentials", headers: client_headers
      expect(response).to have_http_status(:ok)
      visible_row = response.parsed_body.fetch("credentials").sole
      expect(visible_row.fetch("client_document")).to include("id" => other_visible_doc.id, "title" => other_visible_doc.title)
    end
  end

  it "enforces immutable evidence links and keeps linked documents retained after switch-off" do
    enable_credentials!(company, client_view: true)
    type = EmployeeCredentials::Manager.create_type!(company: company, actor: staff, attrs: { name: "DPHSS Health Certificate" })
    doc1 = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: manager, title: "Original Scan",
      category: "misc", file_name: "orig.pdf", file_key: "uploads/test/orig.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    doc2 = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: manager, title: "Corrected Scan",
      category: "misc", file_name: "corr.pdf", file_key: "uploads/test/corr.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )

    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type.id, issued_on: "2026-01-01", expires_on: "2027-01-01", client_document_id: doc1.id
    }
    expect(response).to have_http_status(:created)
    cred_id = response.parsed_body.fetch("id")

    # Attempting to null or replace the linked document on the existing row is refused.
    patch "/api/v1/admin/employees/#{worker.id}/credentials/#{cred_id}", headers: headers(staff), as: :json, params: {
      client_document_id: nil
    }
    expect(response).to have_http_status(:unprocessable_entity)

    patch "/api/v1/admin/employees/#{worker.id}/credentials/#{cred_id}", headers: headers(staff), as: :json, params: {
      client_document_id: doc2.id
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(EmployeeCredential.find(cred_id).client_document_id).to eq(doc1.id)

    # Correction appends a new row while keeping original row and its original document link intact.
    post "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type.id, issued_on: "2026-01-01", expires_on: "2027-01-01",
      client_document_id: doc2.id, replaces_credential_id: cred_id
    }
    expect(response).to have_http_status(:created)
    expect(EmployeeCredential.find(cred_id)).to have_attributes(state: "replaced", client_document_id: doc1.id)

    # After turning hr.credentials OFF, both linked documents remain retained evidence (archived, never deleted).
    cred_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
    ModuleSwitch.turn_off!(company, "hr.credentials", actor: staff, expected_id: cred_switch.id, reason: "Pause")

    expect(doc1.reload.retained_evidence?).to be(true)
    expect(doc1.archive_or_destroy!(actor: manager)).to eq(:archived)
    expect(ClientDocument.exists?(doc1.id)).to be(true)
    expect(doc1.reload.archived?).to be(true)
  end

  it "decouples termination from credentials, handles archived linked docs and job retries, and reconciles off-gap terminations on rehire" do
    today = PayrollBusinessClock.today

    # 1. With hr.credentials OFF, termination touches NONE of the new policy/credential tables.
    new_tables = %w[company_policies company_policy_versions policy_acknowledgments company_credential_types employee_credentials]
    off_worker = create(:employee, company: company, first_name: "Off", last_name: "Switch")
    queries = []
    callback = lambda { |_name, _start, _finish, _id, payload| queries << payload[:sql] if payload[:sql] }
    assert_no_enqueued_jobs(only: DeactivateEmployeeCredentialsForTerminationJob) do
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        EmployeeStatusTransitionService.terminate!(
          employee: off_worker, actor: staff,
          attributes: { effective_date: today - 1, reason_category: "voluntary" }
        )
      end
    end
    expect(off_worker.reload.status).to eq("terminated")
    new_tables.each do |table|
      expect(queries.grep(/\b#{table}\b/)).to be_empty
    end

    # 2. Termination with an archived linked document succeeds and deactivates via targeted update + retries after transient failure.
    enable_credentials!(company, client_view: true)
    type = EmployeeCredentials::Manager.create_type!(company: company, actor: staff, attrs: { name: "DPHSS Health Certificate" })
    doc = ClientDocument.create!(
      company: company, employee: worker, uploaded_by: staff, title: "Cert Scan",
      category: "misc", file_name: "cert.pdf", file_key: "uploads/test/term-cert.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    cred = EmployeeCredentials::Manager.record!(
      employee: worker, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: today - 350, expires_on: today + 10, client_document_id: doc.id }
    )
    EmployeeCredentials::ReminderRunner.run_for_company!(company.id, today: today)
    renewal_task = EmployeeHrTask.find_by!(company: company, employee: worker, task_key: "credential_renewal", source_id: cred.id)
    expect(renewal_task.status).to eq("open")

    # Archive the linked document BEFORE termination.
    doc.archive_or_destroy!(actor: staff)
    expect(doc.reload.archived?).to be(true)

    cred_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
    event = nil
    assert_enqueued_jobs 1, only: DeactivateEmployeeCredentialsForTerminationJob do
      event = EmployeeStatusTransitionService.terminate!(
        employee: worker, actor: staff,
        attributes: { effective_date: today - 1, reason_category: "voluntary" }
      )
    end
    expect(worker.reload.status).to eq("terminated")
    # Credential was NOT mutated inside the termination transaction yet.
    expect(cred.reload.state).to eq("active")

    # Simulate a transient failure on the first attempt, then verify retry succeeds despite archived doc.
    attempts = 0
    allow(EmployeeCredentials::Manager).to receive(:deactivate_for_termination_event!).and_wrap_original do |method, **kwargs|
      attempts += 1
      raise StandardError, "transient failure" if attempts == 1

      method.call(**kwargs)
    end
    perform_enqueued_jobs(only: DeactivateEmployeeCredentialsForTerminationJob)
    expect(attempts).to eq(1)
    expect(enqueued_jobs.count { |j| j["job_class"] == "DeactivateEmployeeCredentialsForTerminationJob" }).to eq(1)
    perform_enqueued_jobs(only: DeactivateEmployeeCredentialsForTerminationJob, at: 1.minute.from_now)
    expect(attempts).to eq(2)
    expect(cred.reload).to have_attributes(state: "inactive", state_reason: "Employee terminated")
    expect(renewal_task.reload.status).to eq("cancelled")

    # 3. Post-termination historical entry via record! rechecks employee eligibility under lock and MUST be inactive.
    stale_worker = Employee.find(worker.id)
    stale_worker.status = "active" # Simulate stale in-memory record before lock reload.
    historical = EmployeeCredentials::Manager.record!(
      employee: stale_worker, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: today - 100, expires_on: today + 100 }
    )
    expect(historical).to have_attributes(state: "inactive", state_reason: "Employee terminated")

    # 4. Termination while hr.credentials is OFF: job no-ops when switch off, and on rehire reconciles before treating as current.
    rehire_worker = create(:employee, company: company, first_name: "Rehire", last_name: "Case")
    old_cred = EmployeeCredentials::Manager.record!(
      employee: rehire_worker, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: today - 200, expires_on: today + 20 }
    )
    ModuleSwitch.turn_off!(company, "hr.credentials", actor: staff, expected_id: cred_switch.id, reason: "Pause before termination")

    term_while_off = EmployeeStatusTransitionService.terminate!(
      employee: rehire_worker, actor: staff,
      attributes: { effective_date: today - 2, reason_category: "voluntary" }
    )
    # Job pinned to closed switch no-ops cleanly.
    expect(EmployeeCredentials::Manager.deactivate_for_termination_event!(
      company_id: company.id, module_switch_id: cred_switch.id, status_event_id: term_while_off.id
    )).to eq(0)
    expect(old_cred.reload.state).to eq("active")

    # Rehire while switch is off, then turn hr.credentials back ON.
    EmployeeStatusTransitionService.reactivate!(
      employee: rehire_worker.reload, actor: staff,
      attributes: { effective_date: today - 1 }
    )
    ModuleSwitch.turn_on!(company, "hr.credentials", actor: staff, expected_id: cred_switch.id)

    # Even before background reconciliation runs, read endpoints never treat old_cred as current!
    get "/api/v1/admin/employees/#{rehire_worker.id}/credentials", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("credentials").sole).to include("state" => "inactive", "derived_status" => "inactive")

    # Recording a fresh post-rehire credential reconciles old_cred to inactive and succeeds.
    post "/api/v1/admin/employees/#{rehire_worker.id}/credentials", headers: headers(staff), as: :json, params: {
      company_credential_type_id: type.id, issued_on: today.iso8601, expires_on: (today + 365).iso8601
    }
    expect(response).to have_http_status(:created)
    expect(old_cred.reload.state).to eq("inactive")
    expect(EmployeeCredential.find(response.parsed_body.fetch("id")).state).to eq("active")
  end

  it "offers every file not held by its safety check while scanner enforcement is off, and only clean files when it is on" do
    enable_credentials!
    docs = %w[not_scanned pending clean infected error].index_with do |status|
      create(:client_document, company: company, uploaded_by: staff, scan_status: status, title: "Certificate #{status}")
    end

    get "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("linkable_documents").map { |d| d.fetch("id") })
      .to contain_exactly(docs["not_scanned"].id, docs["clean"].id)

    enforce_upload_scans!
    get "/api/v1/admin/employees/#{worker.id}/credentials", headers: headers(staff)
    expect(response.parsed_body.fetch("linkable_documents").map { |d| d.fetch("id") }).to eq([ docs["clean"].id ])
  end
end
