# frozen_string_literal: true

require "rails_helper"

# Every action config/support_session_access.yml refuses, called for real
# under Clerk's "Sign in as" (an `act` claim) by someone who may otherwise
# use it: each answers 403 "impersonated" with its sentence, writes no audit
# row and sends no email. The table has to name every refused entry, so a new
# one can't skip this check. Fictional people only.
RSpec.describe "Each action refused during Sign in as", type: :request do
  include EmployeeLinkHelpers
  include DemoCompanyHelpers
  include W9SpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Example Bookkeeping") }
  let!(:company) do
    create(:company, organization: organization, name: "Example Refusal Demo Co", payroll_environment: "live", demo: true,
      subdomain_slug: "refusal-demo", test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "refusal-demo" })
  end
  let!(:root) do
    create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_ref_root", name: "Rae Root")
  end
  let!(:accountant) do
    create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_ref_accountant",
      name: "Robin Ledger", email: "robin.ledger@example.test")
  end
  let!(:manager_client) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      clerk_id: "user_ref_client", name: "Mina Manager", email: "mina.manager@example.test")
  end
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", email: "ana.cruz@example.test") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.cruz@example.test", clerk_id: "user_ref_worker")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Casey", last_name: "Example", email: "casey@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let!(:source_company) { create(:company, organization: organization, name: "Example Live Client") }
  let!(:live_manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: source_company,
      clerk_id: "user_ref_live_client", name: "Lee Manager", email: "lee.manager@example.test")
  end
  let(:act) { { "sub" => "user_ref_support" } }

  # The demo company takes only listed addresses; these are the fictional ones.
  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[robin.ledger mina.manager ana.cruz casey].map { |name| "#{name}@example.test" }.join(",")
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    company.client_operating_profiles.update_all(
      options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "profile_requests" => true } } }
    )
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    stub_w9_fingerprint_key!
    create_approved_w9_ceremony!

    auth = ->(_locked) { root }
    TenantScope.with_company(company.id) do
      CompanyAssignment.create!(user: accountant, company: company, granted_by: root)
      CompanyAssignment.create!(user: manager_client, company: company, granted_by: root)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: root, expected_id: nil)
      enable_w9_digital!(company, root)
      # Certified payroll and accounting entries turn on for demo companies only until release.
      CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::CERTIFIED_PAYROLL_KEY, turned_on_at: Time.current, turned_on_by: root)
      CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::ACCOUNTING_ENTRIES_KEY, turned_on_at: Time.current, turned_on_by: root)
      enable_signed_form_uploads!(company, root)
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Harbor Yard", code: "HY" }, authorize: auth)[:id]
      @group = assignments.create_review_group!(company: company, params: { name: "North", code: "N" }, authorize: auth)[:id]
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ @site ], primary_site_id: @site, review_group_id: @group }, authorize: auth)
    end
    # Firm-wide settings, keys, time sources and team
    # access are off on a demo company, so those run on a live client.
    TenantScope.with_company(source_company.id) do
      CompanyAssignment.create!(user: accountant, company: source_company, granted_by: root)
      CompanyAssignment.create!(user: live_manager, company: source_company, granted_by: root)
      ModuleSwitch.turn_on!(source_company, ModuleSwitch::FIRM_OPS_KEY, actor: root, expected_id: nil, checks: {})
      @source = create(:time_tracking_source, company: source_company, source_type: "aire_services")
      @client_period = create(:pay_period, :committed, company: source_company)
      thread = create(:client_portal_thread, company: source_company, created_by: root)
      @file_request = PortalFileRequest.create!(company: source_company, client_portal_thread: thread, requested_by: root,
        requested_by_name_snapshot: root.name, title: "Signed timesheet", category: "payroll_source", status: "responded",
        request_fingerprint: "f" * 64)
    end
  end

  def staff(sign_in_as: true, user: root)
    claims = sign_in_as ? { act: act } : {}
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
      .merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def source_staff(sign_in_as: true)
    staff(sign_in_as: sign_in_as).merge("X-Company-Id" => source_company.id.to_s)
  end

  def client(sign_in_as: true)
    staff(sign_in_as: sign_in_as, user: manager_client)
  end

  def source_client(sign_in_as: true)
    staff(sign_in_as: sign_in_as, user: live_manager).merge("X-Company-Id" => source_company.id.to_s)
  end

  def employee_app(sign_in_as: true)
    claims = sign_in_as ? { act: act } : {}
    bearer(worker.clerk_id, fva: [ 0, 0 ], **claims).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  # "controller#action" => [verb, path, headers kind, body]
  def cases
    users = "/api/v1/admin/users"
    kiosks = "/api/v1/admin/timekeeping_kiosks"
    sources = "/api/v1/admin/time_tracking_sources/#{@source.id}"
    w9 = ->(audience) { "/api/v1/#{audience}/employees/#{contractor.id}/w9" }
    {
      "api/v1/admin/users#create" => [ :post, users, :staff, { user: { email: "new.person@example.test", name: "New Person", role: "accountant" } } ],
      "api/v1/admin/users#create_client_invite" => [ :post, "/api/v1/admin/client_invites", :staff,
        { company_id: company.id, invite: { name: "Mia Example", email: "mia@example.test", access: "manager" } } ],
      "api/v1/admin/users#update" => [ :patch, "#{users}/#{accountant.id}", :staff, { user: { name: "Robin Renamed" } } ],
      "api/v1/admin/users#destroy" => [ :delete, "#{users}/#{accountant.id}", :staff ],
      "api/v1/admin/users#activate" => [ :post, "#{users}/#{accountant.id}/activate", :staff ],
      "api/v1/admin/users#deactivate" => [ :post, "#{users}/#{accountant.id}/deactivate", :staff ],
      "api/v1/admin/users#resend_invitation" => [ :post, "#{users}/#{accountant.id}/resend_invitation", :staff ],
      "api/v1/admin/users#lookup_clerk_id" => [ :post, "#{users}/#{accountant.id}/lookup_clerk_id", :staff ],
      "api/v1/admin/users#bind_clerk_id" => [ :post, "#{users}/#{accountant.id}/bind_clerk_id", :staff, { clerk_id: "user_ref_other" } ],
      "api/v1/admin/users#move_practice_copy" => [ :post, "#{users}/#{accountant.id}/move_practice_copy", :staff ],
      "api/v1/admin/company_assignments#create" => [ :post, "/api/v1/admin/company_assignments", :staff,
        { user_id: accountant.id, company_id: company.id } ],
      "api/v1/admin/company_assignments#update" => [ :patch, "/api/v1/admin/company_assignments/#{assignment.id}", :staff,
        { client_management: true } ],
      "api/v1/admin/company_assignments#destroy" => [ :delete, "/api/v1/admin/company_assignments/#{assignment.id}", :staff ],
      "api/v1/admin/company_assignments#bulk_update" => [ :put, "/api/v1/admin/company_assignments/bulk_update", :staff,
        { user_id: accountant.id, company_ids: [ company.id ] } ],
      "api/v1/admin/organizations#create" => [ :post, "/api/v1/admin/organizations", :source_staff,
        { organization: { name: "New Example Firm", admin_email: "owner@new-firm.example.test", admin_name: "Owen Owner" } } ],
      "api/v1/admin/organizations#transfer_company" => [ :post, "/api/v1/admin/organizations/transfer_company", :source_staff,
        { transfer: { company_id: company.id, name: "Moved Example", slug: "moved-example" } } ],
      "api/v1/admin/companies#create_test_workspace" => [ :post, "/api/v1/admin/companies/#{company.id}/test_workspace", :staff ],
      "api/v1/admin/companies#retry_test_workspace" => [ :post, "/api/v1/admin/companies/#{company.id}/retry_test_workspace", :staff ],
      "api/v1/admin/companies#archive_test_workspace" => [ :post, "/api/v1/admin/companies/#{company.id}/archive_test_workspace", :staff ],
      "api/v1/admin/companies#restore_test_workspace" => [ :post, "/api/v1/admin/companies/#{company.id}/restore_test_workspace", :staff ],
      "api/v1/admin/companies#create_training_replay" => [ :post, "/api/v1/admin/companies/#{company.id}/training_replay", :staff ],
      "api/v1/admin/companies#retry_training_replay" => [ :post, "/api/v1/admin/companies/#{company.id}/retry_training_replay", :staff ],
      "api/v1/admin/demo_access#update" => [ :patch, "/api/v1/admin/demo_access/#{company.id}", :staff, { only_listed_addresses: true } ],
      "api/v1/admin/demo_access#create_email" => [ :post, "/api/v1/admin/demo_access/#{company.id}/emails", :staff, { email: "tester@example.test" } ],
      "api/v1/admin/demo_access#destroy_email" => [ :delete, "/api/v1/admin/demo_access/#{company.id}/emails/1", :staff ],
      "api/v1/admin/tax_staff_access_grants#create" => [ :post, "/api/v1/admin/tax_staff_access_grants", :staff,
        { organization_id: organization.id, tax_staff_access_grant: { user_id: accountant.id, tax_role: "employee" } } ],
      "api/v1/admin/tax_staff_access_grants#invite" => [ :post, "/api/v1/admin/tax_staff_access_grants/invite", :staff,
        { organization_id: organization.id, email: "tax.person@example.test", name: "Tess Tax" } ],
      "api/v1/admin/tax_staff_access_grants#update" => [ :patch, "/api/v1/admin/tax_staff_access_grants/1", :staff,
        { organization_id: organization.id, tax_staff_access_grant: { tax_role: "admin" } } ],
      "api/v1/admin/tax_staff_access_grants#revoke" => [ :post, "/api/v1/admin/tax_staff_access_grants/1/revoke", :staff,
        { organization_id: organization.id, revocation_reason: "Left" } ],
      "api/v1/admin/tax_staff_access_grants#update_settings" => [ :patch, "/api/v1/admin/tax_staff_access_grants/settings", :source_staff,
        { organization_id: organization.id } ],
      "api/v1/admin/timekeeping_assignments#assign_reviewer" => [ :post, "/api/v1/admin/timekeeping_assignments/review_groups/#{@group}/reviewers", :staff,
        { user_id: accountant.id } ],
      "api/v1/admin/timekeeping_assignments#revoke_reviewer" => [ :post,
        "/api/v1/admin/timekeeping_assignments/review_groups/#{@group}/reviewers/#{accountant.id}/revoke", :staff ],
      "api/v1/admin/timekeeping_time_only_grants#create" => [ :post, "/api/v1/admin/timekeeping_time_only_grants", :staff,
        { user_id: accountant.id } ],
      "api/v1/admin/timekeeping_time_only_grants#revoke" => [ :post, "/api/v1/admin/timekeeping_time_only_grants/1/revoke", :staff ],
      "api/v1/admin/books/entries#sign" => [ :post, "/api/v1/admin/books/entries/1/sign", :staff, { kind: "payday", source_id: 1, fingerprint: "0" * 64 } ],
      "api/v1/admin/books/exports#create" => [ :post, "/api/v1/admin/books/exports", :staff,
        { edition: "quickbooks_online", entries: [ { signed_entry_id: 1, seen_token: "0" * 24 } ] } ],
      "api/v1/admin/books/exports#update_import_status" => [ :post, "/api/v1/admin/books/exports/1/import_status", :staff,
        { entries: [ { signed_entry_id: 1, status: "imported" } ] } ],
      "api/v1/admin/books/signed_entries#withdraw" => [ :post, "/api/v1/admin/books/signed_entries/1/withdraw", :staff, { reason: "Wrong account" } ],
      "api/v1/admin/certified_payroll/certifying_officials#create" => [ :post, "/api/v1/admin/certified_payroll/certifying_officials", :staff,
        { user_id: accountant.id, title: "Payroll Manager", phone: "(555) 555-0100", email: "official@example.test" } ],
      "api/v1/admin/certified_payroll/certifying_officials#destroy" => [ :delete, "/api/v1/admin/certified_payroll/certifying_officials/1", :staff ],
      "api/v1/admin/time_tracking_sources#create" => [ :post, "/api/v1/admin/time_tracking_sources", :source_staff,
        { time_tracking_source: { name: "Another Source", source_type: "custom", base_url: "https://other.example.test", shared_secret: "synthetic" } } ],
      "api/v1/admin/time_tracking_sources#update" => [ :patch, sources, :source_staff, { time_tracking_source: { shared_secret: "synthetic" } } ],
      "api/v1/admin/time_tracking_sources#save_delegation" => [ :put, "#{sources}/delegation", :source_staff, { user_id: accountant.id } ],
      "api/v1/admin/time_tracking_sources#destroy_delegation" => [ :delete, "#{sources}/delegation", :source_staff ],
      "api/v1/admin/time_tracking_sources#create_aire_account_link" => [ :post, "#{sources}/account_link", :source_staff ],
      "api/v1/admin/time_tracking_sources#destroy_aire_account_link" => [ :delete, "#{sources}/account_link", :source_staff ],
      "api/v1/admin/finance_api_tokens#create" => [ :post, "/api/v1/admin/finance_api_tokens", :source_staff, { name: "Example agent key" } ],
      "api/v1/admin/finance_api_tokens#destroy" => [ :delete, "/api/v1/admin/finance_api_tokens/1", :source_staff ],
      "api/v1/admin/timekeeping_kiosk_pins#unlock" => [ :post, "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee.id}/unlock", :staff ],
      "api/v1/admin/timekeeping_kiosk_pins#reset" => [ :post, "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee.id}/reset", :staff,
        { mode: "custom", pin: "246810" } ],
      "api/v1/admin/timekeeping_kiosks#assign_worker_pin" => [ :post, "#{kiosks}/workers/#{employee.id}/pin", :staff, { mode: "custom", pin: "246810" } ],
      "api/v1/admin/timekeeping_kiosks#assign_all_worker_pins" => [ :post, "#{kiosks}/workers/pins/assign_all", :staff ],
      "api/v1/admin/timekeeping_kiosks#check_worker_pin" => [ :post, "#{kiosks}/workers/#{employee.id}/pin/check", :staff, { pin: "246810" } ],
      "api/v1/admin/timekeeping_kiosks#configure_worker_credential" => [ :put, "#{kiosks}/workers/#{employee.id}/credential", :staff,
        { worker_code: "1101", pin: "2468" } ],
      "api/v1/admin/timekeeping_kiosks#disable_worker_credential" => [ :post, "#{kiosks}/workers/#{employee.id}/credential/disable", :staff ],
      "api/v1/admin/timekeeping_kiosks#unlock_worker_credential" => [ :post, "#{kiosks}/workers/#{employee.id}/credential/unlock", :staff ],
      "api/v1/admin/timekeeping_kiosks#expire_legacy_pins" => [ :post, "#{kiosks}/legacy_pins/expire", :staff ],
      "api/v1/admin/timekeeping_kiosks#create" => [ :post, kiosks, :staff, { site_id: @site, name: "Counter Tablet" } ],
      "api/v1/admin/timekeeping_kiosks#renew" => [ :post, "#{kiosks}/1/renew", :staff ],
      "api/v1/admin/employee_w9#create_invite" => [ :post, "#{w9.call('admin')}/invites", :staff,
        { recipient_email: contractor.email, email_binding_confirmed: true } ],
      "api/v1/admin/employee_w9#paper_upload" => [ :post, "#{w9.call('admin')}/paper_upload", :staff, { received_on: Date.current.iso8601 } ],
      "api/v1/client/team_access#create_change_request" => [ :post, "/api/v1/client/team_access/change_requests", :source_client,
        { request_type: "add_user", name: "Nia New", email: "nia.new@example.test", access_level: "viewer" } ],
      "api/v1/employee_portal/account#claim" => [ :post, "/api/v1/employee/links/claim", :employee_app ],
      "api/v1/employee_portal/reactivations#create" => [ :post, "/api/v1/employee/links/reactivate", :employee_app ],
      "api/v1/employee_portal/profile#start_email" => [ :post, "/api/v1/employee/profile/email", :employee_app, { email: "ana.new@example.test" } ],
      "api/v1/employee_portal/profile#confirm_email" => [ :post, "/api/v1/employee/profile/email/confirm", :employee_app, { code: "123456" } ],
      "api/v1/employee_portal/profile#update_phone" => [ :patch, "/api/v1/employee/profile/phone", :employee_app, { phone: "671-555-0123" } ],
      # Review 3: a firm or client turned on or off, firm and client switches,
      # kiosk devices and their settings, and go-live sign-offs.
      "api/v1/admin/organizations#update" => [ :patch, "/api/v1/admin/organizations/#{organization.id}", :source_staff,
        { organization: { status: "inactive" } } ],
      "api/v1/admin/organizations/module_switches#update" => [ :patch,
        "/api/v1/admin/organizations/#{organization.id}/module_switches/org.tax_staff_shared_login", :source_staff,
        { on: false, expected_id: 1 } ],
      "api/v1/admin/company_module_switches#update" => [ :patch, "/api/v1/admin/companies/#{source_company.id}/module_switches",
        :source_staff, { key: ModuleSwitch::FIRM_OPS_KEY, on: false, expected_id: 1 } ],
      "api/v1/admin/client_operating_profiles#update" => [ :patch, "/api/v1/admin/companies/#{source_company.id}/operating_profile",
        :source_staff, { client_portal_enabled: false } ],
      "api/v1/admin/client_operating_profiles#activate_lifecycle_mode" => [ :post,
        "/api/v1/admin/companies/#{source_company.id}/operating_profile/activate_lifecycle_mode", :source_staff ],
      "api/v1/admin/time_tracking_sources#destroy" => [ :delete, sources, :source_staff ],
      "api/v1/admin/timekeeping_kiosks#revoke" => [ :post, "#{kiosks}/1/revoke", :staff ],
      "api/v1/admin/timekeeping_kiosks#change_site" => [ :patch, "#{kiosks}/devices/1/site", :staff, { site_id: @site } ],
      "api/v1/admin/timekeeping_kiosks#update_settings" => [ :put, "#{kiosks}/settings", :staff, { pin_length: 6 } ],
      "api/v1/admin/timekeeping_kiosks#unlock" => [ :post, "#{kiosks}/1/unlock", :staff ],
      "api/v1/admin/timekeeping_kiosks#unlock_all" => [ :post, "#{kiosks}/unlock_all", :staff ],
      "api/v1/admin/timekeeping_kiosks#lock_all" => [ :post, "#{kiosks}/lock_all", :staff ],
      "api/v1/admin/payroll_go_live#sign_technical" => [ :post, "/api/v1/admin/payroll_go_live/sign_technical", :staff,
        { acknowledgement: true } ],
      "api/v1/admin/payroll_go_live#sign_operations" => [ :post, "/api/v1/admin/payroll_go_live/sign_operations", :staff,
        { acknowledgement: true } ],
      # Review 4: a client's own approval, and firm-wide access defaults.
      "api/v1/client/pay_periods#approve_review" => [ :post, "/api/v1/client/pay_periods/#{@client_period.id}/approve_review", :source_client,
        { revision_id: 1, acknowledgement: "I approve." } ],
      "api/v1/client/pay_periods#request_changes" => [ :post, "/api/v1/client/pay_periods/#{@client_period.id}/request_changes", :source_client,
        { revision_id: 1, note: "Add two hours" } ],
      "api/v1/client/pay_periods#take_back_change_request" => [ :post,
        "/api/v1/client/pay_periods/#{@client_period.id}/take_back_change_request", :source_client, { revision_id: 1 } ],
      "api/v1/client/portal_file_requests#mark_wrong_file" => [ :post,
        "/api/v1/client/portal_file_requests/#{@file_request.id}/mark_wrong_file", :source_client, { response_message_id: 1 } ],
      "api/v1/admin/organizations/config_defaults#update" => [ :patch, "/api/v1/admin/organizations/#{organization.id}/config_defaults",
        :source_staff, { effective_on: Date.current.iso8601, reason: "Example", options: { "client_portal.sensitive_documents_visible" => true } } ],
      "api/v1/admin/organizations/portal_host#update" => [ :patch, "/api/v1/admin/organizations/#{organization.id}/portal_host",
        :source_staff, { portal_host_label: "example-label" } ]
    }
  end

  # A client's details stay editable under Sign in as; turning the client on
  # or off doesn't, and the unchanged value a form sends back is never written.
  it "edits a client's details under Sign in as but never turns the client on or off" do
    path = "/api/v1/admin/companies/#{source_company.id}"
    patch path, headers: source_staff, params: { company: { active: false } }.to_json
    expect(response.parsed_body).to eq("error" => SupportSessionRefusal::ACCESS_MESSAGE, "code" => "impersonated")
    expect(response).to have_http_status(:forbidden)

    patch path, headers: source_staff, params: { company: { phone: "671-555-0199", active: true } }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(source_company.reload).to have_attributes(phone: "671-555-0199", active: true)

    patch path, headers: source_staff(sign_in_as: false), params: { company: { active: false } }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(source_company.reload.active).to be(false)
  end

  let(:assignment) { TenantScope.with_company(company.id) { CompanyAssignment.find_by!(user: accountant, company: company) } }

  def refused_entries
    SupportSessionRefusal.refused.flat_map { |controller, actions| actions.keys.map { |action| "#{controller}##{action}" } }
  end

  it "has a request for every refused entry" do
    expect(cases.keys).to match_array(refused_entries)
  end

  it "answers each one 403 impersonated, with its sentence, and writes or sends nothing" do
    deliveries = ActionMailer::Base.deliveries.size
    audits = AuditLog.where.not(action: "authentication#signed_in").count
    failures = cases.filter_map do |entry, (verb, path, kind, body)|
      controller, action = entry.split("#")
      send(verb, path, headers: send(kind), params: (body || {}).to_json)
      expected = { "error" => SupportSessionRefusal.refusal_message(controller, action), "code" => "impersonated" }
      next if response.status == 403 && response.parsed_body == expected

      "#{entry}: #{response.status} #{response.body.to_s.first(300)}"
    end

    expect(failures).to be_empty, failures.join("\n")
    expect(AuditLog.where.not(action: "authentication#signed_in").count).to eq(audits)
    expect(ActionMailer::Base.deliveries.size).to eq(deliveries)
  end
end
