# frozen_string_literal: true

require "rails_helper"

# p2.01 (#829): one login moves between the employee app and the staff
# console as authorized, and a time-only contributor submits time for costing
# without an employee pay record, stubs or Payroll staff access.
RSpec.describe "Staff and time-only entry paths", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  STAFF_URL = "https://payroll.example.test"

  # Real demo subdomains: no origin or demo-request check is stubbed.
  let(:demo_origin) { TenantSubdomainRegistry.tenant_origin("harbor-entry-demo") }
  let(:other_origin) { TenantSubdomainRegistry.tenant_origin("other-entry-demo") }

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Practice Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-entry-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-entry-demo" })
  end
  let(:other_company) do
    create(:company,
      organization: organization,
      name: "Other Practice Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-entry-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-entry-demo" })
  end

  let(:staff_only) { create(:user, role: :org_admin, organization: organization, company: company, email: "staff.only@entry-demo.example", clerk_id: "user_entry_staff") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, email: "manager@entry-demo.example", clerk_id: "user_entry_manager") }
  let(:dual) { create(:user, role: :admin, organization: organization, company: company, email: "dual.role@entry-demo.example", clerk_id: "user_entry_dual") }
  let(:employee_only) { create(:user, role: :portal_employee, organization: organization, company: company, email: "employee.only@entry-demo.example", clerk_id: "user_entry_employee") }
  let(:contributor) { create(:user, role: :portal_employee, organization: organization, company: company, email: "time.only@entry-demo.example", clerk_id: "user_entry_contributor") }
  let(:outsider) { create(:user, role: :portal_employee, organization: organization, company: company, email: "outsider@entry-demo.example", clerk_id: "user_entry_outsider") }

  let(:dual_employee) { create(:employee, company: company, department: nil, first_name: "Dee", last_name: "Duo", email: "dee.payroll@entry-demo.example") }
  let(:only_employee) { create(:employee, company: company, department: nil, first_name: "Emi", last_name: "Only") }

  let!(:dual_link) { EmployeeAccountLink.create!(user: dual, company: company, employee: dual_employee, status: "active") }
  let!(:employee_link) { EmployeeAccountLink.create!(user: employee_only, company: company, employee: only_employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    saved_frontend = ENV["FRONTEND_URL"]
    ENV[DemoOutbound::ENV_KEY] = %w[staff.only manager dual.role employee.only time.only outsider dee.payroll claimer former.worker pending.login]
      .map { |name| "#{name}@entry-demo.example" }.join(",")
    ENV["FRONTEND_URL"] = "#{STAFF_URL}/app"
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 8, 10))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
    ENV["FRONTEND_URL"] = saved_frontend
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    enable_employee_app!(other_company, subdomain: true)
    enable_phone_clock!(company)
  end

  def enable_phone_clock!(target_company)
    TenantScope.with_company(target_company.id) do
      latest_id = CompanyModuleSwitch.where(company: target_company, key: Timekeeping::PhoneClock::SWITCH_KEY).maximum(:id)
      ModuleSwitch.turn_on_for_demo!(target_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff_only, expected_id: latest_id)
    end
  end

  def disable_phone_clock!(target_company)
    TenantScope.with_company(target_company.id) do
      latest = CompanyModuleSwitch.open.find_by!(company: target_company, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(target_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff_only, expected_id: latest.id, reason: "Pause")
    end
  end

  def staff_headers(user, target_company: company)
    bearer(user.clerk_id).merge("X-Company-Id" => target_company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  # A session from the demo's own subdomain, sent by a page on it.
  def demo_headers(user, azp: demo_origin, origin: azp, **extra)
    bearer(user.clerk_id, azp: azp).merge("Origin" => origin).merge(extra)
  end

  def grant_headers(user, grant_id, **options)
    demo_headers(user, **options).merge("X-Time-Only-Grant-Id" => grant_id.to_s)
  end

  def grant_time_only!(user = contributor, target_company: company, reason: "Owner time for client costing")
    post "/api/v1/admin/timekeeping_time_only_grants",
      params: { user_id: user.id, reason: reason }.to_json, headers: staff_headers(staff_only, target_company: target_company)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("grant", "id")
  end

  def submit_entry(user, grant_id, key: "entry-1", work_date: "2026-12-08", minutes: 90, description: "Client bookkeeping review",
                   **header_options)
    post "/api/v1/employee/time_only/entries",
      params: { action_key: key, work_date: work_date, minutes: minutes, description: description }.to_json,
      headers: grant_headers(user, grant_id, **header_options).merge("CONTENT_TYPE" => "application/json")
  end

  describe "dual-role menu switch" do
    it "offers both destinations to a dual-role login, and each destination checks its own permission" do
      # From the staff console, the demo's employee app is its own subdomain.
      get "/api/v1/auth/me", headers: bearer(dual.clerk_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("user")).to include("role" => "admin", "employee_app_url" => demo_origin)
      expect(response.parsed_body.fetch("user")).not_to have_key("time_entry_url")

      # The staff console link goes to the console, not the public home page.
      get "/api/v1/employee/workspaces", headers: demo_headers(dual)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("employee_app" => true, "staff_console_url" => "#{STAFF_URL}/app", "time_only_grants" => [])

      # The employee destination opens only the login's own link.
      get "/api/v1/employee/context", headers: demo_headers(dual, "X-Employee-Link-Id" => dual_link.id.to_s)
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/context", headers: demo_headers(dual, "X-Employee-Link-Id" => employee_link.id.to_s)
      expect(response).to have_http_status(:not_found)

      # The staff destination still applies the staff role policy.
      get "/api/v1/admin/timekeeping_kiosks", headers: staff_headers(dual)
      expect(response).to have_http_status(:ok)
    end

    it "offers no staff console to an employee-only login and refuses its staff requests" do
      get "/api/v1/employee/workspaces", headers: demo_headers(employee_only)
      expect(response.parsed_body).to eq("employee_app" => true, "staff_console_url" => nil, "time_only_grants" => [])

      get "/api/v1/admin/timekeeping_kiosks", headers: staff_headers(employee_only)
      expect(response).to have_http_status(:forbidden)
    end

    it "offers no employee app to a staff-only login, and the employee app refuses it" do
      get "/api/v1/auth/me", headers: bearer(staff_only.clerk_id)
      expect(response.parsed_body.fetch("user")).not_to have_key("employee_app_url")
      expect(response.parsed_body.fetch("user")).not_to have_key("time_entry_url")

      get "/api/v1/employee/links", headers: bearer(staff_only.clerk_id)
      expect(response.parsed_body.fetch("links")).to eq([])
      get "/api/v1/employee/context", headers: demo_headers(staff_only, "X-Employee-Link-Id" => dual_link.id.to_s)
      expect(response).to have_http_status(:not_found)
    end

    it "refuses the workspace list inside a Sign in as session" do
      get "/api/v1/employee/workspaces", headers: bearer(dual.clerk_id, azp: demo_origin, act: { sub: "user_support" })
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "time-only contributor" do
    it "submits time for costing without an employee record, pay data, stubs or staff access" do
      grant_id = grant_time_only!
      employees_before = Employee.unscoped.count
      links_before = EmployeeAccountLink.count

      get "/api/v1/employee/workspaces", headers: demo_headers(contributor)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(
        "employee_app" => false,
        "staff_console_url" => nil,
        "time_only_grants" => [ { "id" => grant_id, "company_name" => "Harbor Practice Demo", "demo" => true } ]
      )

      # Signed in anywhere else, the menu still sends the login to the demo's
      # own subdomain, where time entry checks the origin itself.
      get "/api/v1/auth/me", headers: bearer(contributor.clerk_id)
      expect(response.parsed_body.fetch("user")).to include("time_entry_url" => "#{demo_origin}/time")
      expect(response.parsed_body.fetch("user")).not_to have_key("employee_app_url")
      expect(response.parsed_body.fetch("roles")).to include("staff" => false, "employee_links_count" => 0)

      submit_entry(contributor, grant_id)
      expect(response).to have_http_status(:created)
      entry = response.parsed_body.fetch("entry")
      expect(entry).to include("work_date" => "2026-12-08", "minutes" => 90, "description" => "Client bookkeeping review")
      expect(entry.keys).to match_array(%w[id work_date minutes description submitted_at])

      get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("purpose" => "costing")
      expect(body.fetch("entries").map { |row| row.fetch("id") }).to eq([ entry.fetch("id") ])
      expect(body.to_json).not_to match(/rate|wage|amount|gross|net_pay|ssn|tax/i)

      # No employee record, link, payable time or pay projection was created.
      expect(Employee.unscoped.count).to eq(employees_before)
      expect(EmployeeAccountLink.count).to eq(links_before)
      TenantScope.with_company(company.id) do
        expect(TimekeepingClockSubject.count).to eq(0)
        expect(TimekeepingShift.count).to eq(0)
        expect(DailyTimeRecord.count).to eq(0)
        expect(TimekeepingTimeOnlyEntry.sole).to have_attributes(user_id: contributor.id, minutes: 90)
      end

      # No stubs, employee data or clock: the employee app has no link for it.
      get "/api/v1/employee/links", headers: demo_headers(contributor)
      expect(response.parsed_body.fetch("links")).to eq([])
      [ "/api/v1/employee/context", "/api/v1/employee/statements", "/api/v1/employee/clock" ].each do |path|
        get path, headers: demo_headers(contributor, "X-Employee-Link-Id" => employee_link.id.to_s)
        expect(response).to have_http_status(:not_found), path
      end

      # No Payroll staff access.
      get "/api/v1/admin/employees", headers: staff_headers(contributor)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(contributor)
      expect(response).to have_http_status(:forbidden)
    end

    it "replays a retried submission once and refuses a reused key for different work" do
      grant_id = grant_time_only!

      submit_entry(contributor, grant_id, key: "retry-1")
      expect(response).to have_http_status(:created)
      first_id = response.parsed_body.dig("entry", "id")

      submit_entry(contributor, grant_id, key: "retry-1")
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("entry", "id")).to eq(first_id)

      submit_entry(contributor, grant_id, key: "retry-1", minutes: 30)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "time_entry_key_reused")

      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(1) }
    end

    it "validates the work date, duration and description" do
      grant_id = grant_time_only!

      submit_entry(contributor, grant_id, key: "future", work_date: "2026-12-09")
      expect(response.parsed_body).to include("code" => "invalid_work_date")
      submit_entry(contributor, grant_id, key: "old", work_date: "2026-11-01")
      expect(response.parsed_body).to include("code" => "invalid_work_date")
      submit_entry(contributor, grant_id, key: "long", minutes: 1441)
      expect(response.parsed_body).to include("code" => "invalid_minutes")
      submit_entry(contributor, grant_id, key: "blank", description: "  ")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_description")
    end

    it "refuses the grant to another login, after revocation, and while the clock is switched off" do
      grant_id = grant_time_only!

      get "/api/v1/employee/time_only", headers: grant_headers(outsider, grant_id)
      expect(response).to have_http_status(:not_found)
      submit_entry(outsider, grant_id)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/time_only", headers: grant_headers(dual, grant_id)
      expect(response).to have_http_status(:not_found)

      disable_phone_clock!(company)
      submit_entry(contributor, grant_id, key: "off-1")
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/workspaces", headers: demo_headers(contributor)
      expect(response.parsed_body.fetch("time_only_grants")).to eq([])
      enable_phone_clock!(company)

      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "No longer contributing" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("grant", "status")).to eq("revoked")

      submit_entry(contributor, grant_id, key: "after-revoke")
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/workspaces", headers: demo_headers(contributor)
      expect(response.parsed_body.fetch("time_only_grants")).to eq([])
      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(0) }
    end

    it "refuses the grant route inside a Sign in as session" do
      grant_id = grant_time_only!

      get "/api/v1/employee/time_only",
        headers: bearer(contributor.clerk_id, azp: demo_origin, act: { sub: "user_support" }).merge("X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)
    end

    it "opens a demo grant only from the demo's own subdomain" do
      grant_id = grant_time_only!

      # A session from the staff console or another client's subdomain.
      [ STAFF_URL, other_origin ].each do |azp|
        get "/api/v1/employee/workspaces", headers: demo_headers(contributor, azp: azp)
        expect(response.parsed_body.fetch("time_only_grants")).to eq([]), azp
        get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id, azp: azp)
        expect(response).to have_http_status(:not_found), azp
        submit_entry(contributor, grant_id, key: "wrong-azp", azp: azp)
        expect(response).to have_http_status(:not_found), azp
      end

      # The demo's own session, sent by a page on another subdomain.
      get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id, origin: other_origin)
      expect(response).to have_http_status(:not_found)
      submit_entry(contributor, grant_id, key: "wrong-origin", origin: other_origin)
      expect(response).to have_http_status(:not_found)

      # The demo's subdomain switched off after the session started.
      TenantScope.with_company(company.id) do
        company.client_operating_profiles.sole.update!(options: { "subdomain_enabled" => false })
      end
      TenantSubdomainRegistry.invalidate!
      get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id)
      expect(response).to have_http_status(:not_found)
      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(0) }
    end

    # The company RLS scope wraps the action, so the subdomain registry (a
    # system read) must never be consulted there: on a cold cache it would
    # raise TenantScope::ConflictingContextError.
    it "checks the origin inside the company scope without the subdomain registry" do
      grant_id = grant_time_only!
      allow(Timekeeping::TimeOnly).to receive(:new).and_wrap_original do |original, **options|
        TenantSubdomainRegistry.invalidate!
        expect(TenantScope.current).to have_attributes(company_id: company.id.to_s, mode: "company")
        original.call(**options)
      end

      get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id)
      expect(response).to have_http_status(:ok), response.body
      submit_entry(contributor, grant_id, key: "cold-cache")
      expect(response).to have_http_status(:created), response.body
      get "/api/v1/employee/time_only", headers: grant_headers(contributor, grant_id, origin: other_origin)
      expect(response).to have_http_status(:not_found)
    end

    it "asks for a fresh sign-in when the session is fenced while the entry waits for its locks" do
      grant_id = grant_time_only!
      allow(Timekeeping::TimeOnly).to receive(:new).and_wrap_original do |original, **options|
        # An assisted-session redemption commits after authentication read the login.
        User.where(id: contributor.id).update_all("assisted_session_fence_generation = assisted_session_fence_generation + 1")
        original.call(**options)
      end

      submit_entry(contributor, grant_id, key: "fenced")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(0) }
    end
  end

  describe "explicit firm authorization" do
    it "lets only organization admins grant, and refuses anyone on the company's payroll" do
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: contributor.id, reason: "Costing" }.to_json, headers: staff_headers(manager)
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: employee_only.id, reason: "Costing" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "payable_worker")

      # A login whose email matches an employee on file is on payroll too.
      unlinked = create(:user, role: :portal_employee, organization: organization, company: company, email: "dee.payroll@entry-demo.example")
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: unlinked.id, reason: "Costing" }.to_json, headers: staff_headers(staff_only)
      expect(response.parsed_body).to include("code" => "payable_worker")

      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: contributor.id, reason: " " }.to_json, headers: staff_headers(staff_only)
      expect(response.parsed_body).to include("code" => "invalid_reason")

      grant_time_only!
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: contributor.id, reason: "Again" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "already_granted")

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("grants").map { |grant| grant.dig("user", "id") }).to eq([ contributor.id.to_s ])
      expect(body.fetch("candidates").map { |candidate| candidate.fetch("id") }).not_to include(contributor.id.to_s)

      TenantScope.with_company(company.id) do
        actions = AuditLog.where(record_type: "TimekeepingTimeOnlyGrant").pluck(:action)
        expect(actions).to eq([ "timekeeping_time_only_granted" ])
      end
    end

    it "refuses a login across the demo boundary, one still waiting to sign in, and anyone with a pending claim or open former link" do
      eligible = [ contributor, outsider ]
      live_home = create(:company, organization: organization, name: "Harbor Live Books")
      live_login = create(:user, role: :portal_employee, organization: organization, company: live_home,
        email: "live.home@entry-books.example", clerk_id: "user_entry_live_home")
      pending_login = create(:user, role: :portal_employee, organization: organization, company: company,
        email: "pending.login@entry-demo.example", clerk_id: "pending_entry_login", invitation_status: "pending")
      claimer = create(:user, role: :portal_employee, organization: organization, company: company,
        email: "claimer@entry-demo.example", clerk_id: "user_entry_claimer")
      former_worker = create(:user, role: :portal_employee, organization: organization, company: company,
        email: "former.worker@entry-demo.example", clerk_id: "user_entry_former")

      # Each works under a different email than the employee on file.
      claim_employee = create(:employee, company: company, department: nil, first_name: "Cal", last_name: "Claim", email: "cal.file@entry-demo.example")
      EmployeeAccountLink.create!(company: company, employee: claim_employee, status: "invited", claim_user_id: claimer.id,
        invite_expires_at: 3.days.from_now)
      former_employee = create(:employee, company: company, department: nil, first_name: "Fay", last_name: "Former", email: "fay.file@entry-demo.example")
      EmployeeAccountLink.create!(user: former_worker, company: company, employee: former_employee, status: "former",
        activated_at: 60.days.ago, former_at: 2.days.ago, former_access_until: 30.days.from_now)

      { live_login => "invalid_user", pending_login => "invalid_user", claimer => "payable_worker", former_worker => "payable_worker" }
        .each do |login, code|
          post "/api/v1/admin/timekeeping_time_only_grants",
            params: { user_id: login.id, reason: "Costing" }.to_json, headers: staff_headers(staff_only)
          expect(response).to have_http_status(:unprocessable_content), login.email
          expect(response.parsed_body).to include("code" => code), login.email
        end

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      candidate_ids = response.parsed_body.fetch("candidates").map { |candidate| candidate.fetch("id") }
      expect(candidate_ids).to include(*eligible.map { |user| user.id.to_s })
      expect(candidate_ids).not_to include(*[ live_login, pending_login, claimer, former_worker, employee_only, dual ].map { |user| user.id.to_s })
      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyGrant.count).to eq(0) }
    end

    it "keeps a grant scoped to its company" do
      enable_phone_clock!(other_company)
      grant_id = grant_time_only!(target_company: other_company)

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      expect(response.parsed_body.fetch("grants")).to eq([])
      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "Wrong company" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:not_found)
    end

    it "excludes tax_client logins from time-only grants, candidates, /auth/me entry links, and employee time-only routes" do
      tax_client = create(:user, role: :tax_client, organization: organization, company: nil,
        email: "tax.client@entry-demo.example", clerk_id: "user_entry_tax_client")

      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: tax_client.id, reason: "Costing" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_user")

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      candidate_ids = response.parsed_body.fetch("candidates").map { |candidate| candidate.fetch("id") }
      expect(candidate_ids).not_to include(tax_client.id.to_s)
      expect(WorkspaceDestinations.time_entry_url(tax_client)).to be_nil

      get "/api/v1/auth/me", headers: bearer(tax_client.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("roles")).to include("tax_client" => true, "employee_links_count" => 0, "tax_staff" => false)
      expect(body.fetch("user")).not_to have_key("employee_app_url")
      expect(body.fetch("user")).not_to have_key("time_entry_url")

      get "/api/v1/employee/workspaces", headers: demo_headers(tax_client)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_client_route_forbidden")

      get "/api/v1/employee/time_only", headers: grant_headers(tax_client, 1)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_client_route_forbidden")
    end

    it "scans ordered batches so eligible candidates are not hidden behind preceding ineligible users" do
      stub_const("Api::V1::Admin::TimekeepingTimeOnlyGrantsController::CANDIDATE_BATCH_SIZE", 2)
      live_home = create(:company, organization: organization, name: "Harbor Live Batch")
      3.times do |i|
        create(:user, role: :portal_employee, organization: organization, company: live_home,
          name: "AAA Ineligible #{i}", email: "ineligible#{i}@entry-live.example", clerk_id: "user_ineligible_#{i}")
      end
      TenantScope.with_company(company.id) do
        DemoEmailApproval.create!(company: company, email: "zoe.eligible@entry-demo.example", source: "admin_added", created_by: staff_only)
      end
      zoe = create(:user, role: :portal_employee, organization: organization, company: company,
        name: "ZZZ Zoe Eligible", email: "zoe.eligible@entry-demo.example", clerk_id: "user_zoe_eligible")

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      candidate_ids = response.parsed_body.fetch("candidates").map { |candidate| candidate.fetch("id") }
      expect(candidate_ids).to include(zoe.id.to_s)
    end

    it "enforces the granting demo company's approved-address list independently of the user's home demo" do
      enable_phone_clock!(other_company)
      TenantScope.with_company(company.id) do
        DemoEmailApproval.create!(company: company, email: "cross.demo@entry-demo.example", source: "admin_added", created_by: staff_only)
      end
      TenantScope.with_company(other_company.id) do
        DemoEmailApproval.create!(company: other_company, email: "cross.demo@entry-demo.example", source: "admin_added", created_by: staff_only)
      end
      cross_demo = create(:user, role: :portal_employee, organization: organization, company: company,
        name: "Cross Demo Contributor", email: "cross.demo@entry-demo.example", clerk_id: "user_cross_demo")

      grant_id = grant_time_only!(cross_demo, target_company: other_company)
      get "/api/v1/employee/workspaces", headers: demo_headers(cross_demo, azp: other_origin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("time_only_grants").map { |row| row.fetch("id") }).to eq([ grant_id ])

      get "/api/v1/employee/time_only", headers: grant_headers(cross_demo, grant_id, azp: other_origin)
      expect(response).to have_http_status(:ok)

      # Removing the address from demo B cuts off demo B time-only access even though demo A still approves it.
      TenantScope.with_company(other_company.id) do
        DemoEmailApproval.where(company: other_company, email: cross_demo.email).delete_all
      end

      expect(WorkspaceDestinations.time_entry_url(cross_demo)).to be_nil
      get "/api/v1/employee/workspaces", headers: demo_headers(cross_demo, azp: other_origin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("time_only_grants")).to eq([])

      get "/api/v1/employee/time_only", headers: grant_headers(cross_demo, grant_id, azp: other_origin)
      expect(response).to have_http_status(:not_found)

      submit_entry(cross_demo, grant_id, key: "after-demo-b-removal", azp: other_origin)
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "Cleanup" }.to_json, headers: staff_headers(staff_only, target_company: other_company)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: cross_demo.id, reason: "Re-grant" }.to_json, headers: staff_headers(staff_only, target_company: other_company)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_user")
    end

    it "returns retained entry_count and entry_minutes when revoking a grant" do
      grant_id = grant_time_only!
      submit_entry(contributor, grant_id, key: "rev-1", minutes: 90, description: "Initial close")
      expect(response).to have_http_status(:created)
      submit_entry(contributor, grant_id, key: "rev-2", minutes: 30, description: "Follow-up")
      expect(response).to have_http_status(:created)

      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "Project complete" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("grant")).to include(
        "id" => grant_id,
        "status" => "revoked",
        "revocation_reason" => "Project complete",
        "entry_count" => 2,
        "entry_minutes" => 120
      )
    end

    it "replays an already-committed entry the next day even after its work_date ages past the rolling window" do
      grant_id = grant_time_only!
      oldest_date = (Date.new(2026, 12, 8) - Timekeeping::TimeOnly::MAX_PAST_DAYS).iso8601
      submit_entry(contributor, grant_id, key: "rollover-replay-1", work_date: oldest_date, minutes: 60, description: "Boundary day work")
      expect(response).to have_http_status(:created)
      original_id = response.parsed_body.dig("entry", "id")

      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 9, 10)) do
        submit_entry(contributor, grant_id, key: "rollover-replay-1", work_date: oldest_date, minutes: 60, description: "Boundary day work")
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body.dig("entry", "id")).to eq(original_id)

        submit_entry(contributor, grant_id, key: "rollover-new-1", work_date: oldest_date, minutes: 60, description: "Boundary day work")
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "invalid_work_date")
      end
    end
  end
end
