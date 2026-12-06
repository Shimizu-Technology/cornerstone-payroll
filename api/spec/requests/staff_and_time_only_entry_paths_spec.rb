# frozen_string_literal: true

require "rails_helper"

# p2.01 (#829): one login moves between the employee app and the staff
# console as authorized, and a time-only contributor submits time for costing
# without an employee pay record, stubs or Payroll staff access.
RSpec.describe "Staff and time-only entry paths", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  STAFF_URL = "https://payroll.example.test"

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
    ENV[DemoOutbound::ENV_KEY] = %w[staff.only manager dual.role employee.only time.only outsider dee.payroll].map { |name| "#{name}@entry-demo.example" }.join(",")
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
    enable_employee_app!(company)
    enable_employee_app!(other_company)
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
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

  def json_headers(user, **extra)
    bearer(user.clerk_id).merge("CONTENT_TYPE" => "application/json").merge(extra)
  end

  def grant_time_only!(user = contributor, target_company: company, reason: "Owner time for client costing")
    post "/api/v1/admin/timekeeping_time_only_grants",
      params: { user_id: user.id, reason: reason }.to_json, headers: staff_headers(staff_only, target_company: target_company)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("grant", "id")
  end

  def submit_entry(user, grant_id, key: "entry-1", work_date: "2026-12-08", minutes: 90, description: "Client bookkeeping review")
    post "/api/v1/employee/time_only/entries",
      params: { action_key: key, work_date: work_date, minutes: minutes, description: description }.to_json,
      headers: json_headers(user, "X-Time-Only-Grant-Id" => grant_id.to_s)
  end

  describe "dual-role menu switch" do
    it "offers both destinations to a dual-role login, and each destination checks its own permission" do
      get "/api/v1/auth/me", headers: bearer(dual.clerk_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("user")).to include("role" => "admin", "employee_app_url" => EmployeeLinkHelpers::APP_URL)
      expect(response.parsed_body.fetch("roles")).to include("staff" => true, "employee_links_count" => 1)

      get "/api/v1/employee/workspaces", headers: bearer(dual.clerk_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("employee_app" => true, "staff_console_url" => STAFF_URL, "time_only_grants" => [])

      # The employee destination opens only the login's own link.
      get "/api/v1/employee/context", headers: bearer(dual.clerk_id).merge("X-Employee-Link-Id" => dual_link.id.to_s)
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/context", headers: bearer(dual.clerk_id).merge("X-Employee-Link-Id" => employee_link.id.to_s)
      expect(response).to have_http_status(:not_found)

      # The staff destination still applies the staff role policy.
      get "/api/v1/admin/timekeeping_kiosks", headers: staff_headers(dual)
      expect(response).to have_http_status(:ok)
    end

    it "offers no staff console to an employee-only login and refuses its staff requests" do
      get "/api/v1/employee/workspaces", headers: bearer(employee_only.clerk_id)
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
      get "/api/v1/employee/context", headers: bearer(staff_only.clerk_id).merge("X-Employee-Link-Id" => dual_link.id.to_s)
      expect(response).to have_http_status(:not_found)
    end

    it "refuses the workspace list inside a Sign in as session" do
      get "/api/v1/employee/workspaces", headers: bearer(dual.clerk_id, act: { sub: "user_support" })
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "time-only contributor" do
    it "submits time for costing without an employee record, pay data, stubs or staff access" do
      grant_id = grant_time_only!
      employees_before = Employee.unscoped.count
      links_before = EmployeeAccountLink.count

      get "/api/v1/employee/workspaces", headers: bearer(contributor.clerk_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(
        "employee_app" => false,
        "staff_console_url" => nil,
        "time_only_grants" => [ { "id" => grant_id, "company_name" => "Harbor Practice Demo", "demo" => true } ]
      )

      get "/api/v1/auth/me", headers: bearer(contributor.clerk_id)
      expect(response.parsed_body.fetch("user")).to include("time_entry_url" => "#{EmployeeLinkHelpers::APP_URL}/time")
      expect(response.parsed_body.fetch("user")).not_to have_key("employee_app_url")
      expect(response.parsed_body.fetch("roles")).to include("staff" => false, "employee_links_count" => 0)

      submit_entry(contributor, grant_id)
      expect(response).to have_http_status(:created)
      entry = response.parsed_body.fetch("entry")
      expect(entry).to include("work_date" => "2026-12-08", "minutes" => 90, "description" => "Client bookkeeping review")
      expect(entry.keys).to match_array(%w[id work_date minutes description submitted_at])

      get "/api/v1/employee/time_only", headers: bearer(contributor.clerk_id).merge("X-Time-Only-Grant-Id" => grant_id)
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
      get "/api/v1/employee/links", headers: bearer(contributor.clerk_id)
      expect(response.parsed_body.fetch("links")).to eq([])
      [ "/api/v1/employee/context", "/api/v1/employee/statements", "/api/v1/employee/clock" ].each do |path|
        get path, headers: bearer(contributor.clerk_id).merge("X-Employee-Link-Id" => employee_link.id.to_s)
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

      get "/api/v1/employee/time_only", headers: bearer(outsider.clerk_id).merge("X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)
      submit_entry(outsider, grant_id)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/time_only", headers: bearer(dual.clerk_id).merge("X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)

      disable_phone_clock!(company)
      submit_entry(contributor, grant_id, key: "off-1")
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/workspaces", headers: bearer(contributor.clerk_id)
      expect(response.parsed_body.fetch("time_only_grants")).to eq([])
      enable_phone_clock!(company)

      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "No longer contributing" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("grant", "status")).to eq("revoked")

      submit_entry(contributor, grant_id, key: "after-revoke")
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/workspaces", headers: bearer(contributor.clerk_id)
      expect(response.parsed_body.fetch("time_only_grants")).to eq([])
      TenantScope.with_company(company.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(0) }
    end

    it "refuses the grant route inside a Sign in as session" do
      grant_id = grant_time_only!

      get "/api/v1/employee/time_only", headers: bearer(contributor.clerk_id, act: { sub: "user_support" }).merge("X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)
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

    it "keeps a grant scoped to its company" do
      enable_phone_clock!(other_company)
      grant_id = grant_time_only!(target_company: other_company)

      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(staff_only)
      expect(response.parsed_body.fetch("grants")).to eq([])
      post "/api/v1/admin/timekeeping_time_only_grants/#{grant_id}/revoke",
        params: { reason: "Wrong company" }.to_json, headers: staff_headers(staff_only)
      expect(response).to have_http_status(:not_found)
    end
  end
end
