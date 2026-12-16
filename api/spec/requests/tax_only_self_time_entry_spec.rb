# frozen_string_literal: true

require "rails_helper"

# p2.12: tax_only self-time-entry across two strictly separated paths:
#   Path A — Self-only EmployeeAccountLink for paid Cornerstone staff (/clock, /clock/work)
#   Path B — TimekeepingTimeOnlyGrant for non-payroll tax_only contributors (/time)
# All Payroll staff/client/admin boundaries, MFA, RLS, demo isolation, and
# payable-vs-costing separation remain airtight.
RSpec.describe "Tax-only self-time-entry (p2.12)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:staff_url) { "https://payroll.example.test" }
  let(:tax_entrance_url) { "https://tax.example.test/staff/sign-in" }

  let(:demo_origin) { TenantSubdomainRegistry.tenant_origin("tax-self-demo") }
  let(:second_demo_origin) { TenantSubdomainRegistry.tenant_origin("tax-self-demo-two") }
  let(:other_org_origin) { TenantSubdomainRegistry.tenant_origin("other-org-tax-demo") }

  let(:demo_org) { create(:organization, name: "Cornerstone Demo Org", demo: true, tax_staff_shared_login_enabled: true) }
  let(:live_org) { create(:organization, name: "Cornerstone Live Org", demo: false, tax_staff_shared_login_enabled: true) }
  let(:other_demo_org) { create(:organization, name: "Other Demo Org", demo: true) }

  let(:demo_company) do
    create(:company,
      organization: demo_org,
      name: "Cornerstone Demo Employer",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tax-self-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tax-self-demo" })
  end
  let(:second_demo_company) do
    create(:company,
      organization: demo_org,
      name: "Cornerstone Second Employer",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tax-self-demo-two",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tax-self-demo-two" })
  end
  let(:live_company_in_live_org) do
    create(:company, organization: live_org, name: "Cornerstone Live Employer", payroll_environment: "live", demo: false)
  end
  let(:demo_company_in_live_org) do
    create(:company,
      organization: live_org,
      name: "Live Org Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "live-org-demo-co",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "live-org-demo-co" })
  end
  let(:other_org_demo_company) do
    create(:company,
      organization: other_demo_org,
      name: "Other Org Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-org-tax-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-org-tax-demo" })
  end

  let(:demo_org_admin) do
    create(:user, role: :org_admin, organization: demo_org, company: demo_company,
      email: "admin@tax-self-demo.example", clerk_id: "user_p212_demo_admin")
  end
  let(:live_org_admin) do
    create(:user, role: :org_admin, organization: live_org, company: live_company_in_live_org,
      email: "admin@live-org.example", clerk_id: "user_p212_live_admin")
  end
  let(:other_demo_admin) do
    create(:user, role: :org_admin, organization: other_demo_org, company: other_org_demo_company,
      email: "other.admin@tax-self-demo.example", clerk_id: "user_p212_other_admin")
  end
  let(:demo_client_user) do
    user = create(:user, role: :client, organization: demo_org, company: demo_company,
      email: "client@tax-self-demo.example", clerk_id: "user_p212_client")
    CompanyAssignment.create!(user: user, company: demo_company, granted_by: demo_org_admin)
    user
  end
  let(:coworker_user) do
    create(:user, role: :portal_employee, organization: demo_org, company: demo_company,
      email: "coworker@tax-self-demo.example", clerk_id: "user_p212_coworker")
  end

  # Standalone tax_only logins (company_id: nil)
  let(:paid_tax_staff) do
    create(:user, role: :tax_only, organization: demo_org, company: nil,
      name: "Pat Paid", email: "pat.paid@tax-self-demo.example", clerk_id: "user_p212_paid_tax")
  end
  let(:costing_tax_staff) do
    create(:user, role: :tax_only, organization: demo_org, company: nil,
      name: "Cory Costing", email: "cory.costing@tax-self-demo.example", clerk_id: "user_p212_costing_tax")
  end
  let(:unlinked_tax_staff) do
    create(:user, role: :tax_only, organization: demo_org, company: nil,
      name: "Una Unlinked", email: "una.unlinked@tax-self-demo.example", clerk_id: "user_p212_unlinked_tax")
  end
  let(:live_tax_staff) do
    create(:user, role: :tax_only, organization: live_org, company: nil,
      name: "Liv Live", email: "liv.live@live-org.example", clerk_id: "user_p212_live_tax")
  end

  let(:paid_employee) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, department: nil, first_name: "Pat", last_name: "Paid",
        email: "pat.paid@tax-self-demo.example")
    end
  end
  let(:coworker_employee) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, department: nil, first_name: "Sam", last_name: "Coworker",
        email: "coworker@tax-self-demo.example")
    end
  end

  let!(:paid_tax_link) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(user: paid_tax_staff, company: demo_company, employee: paid_employee,
        status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:coworker_link) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(user: coworker_user, company: demo_company, employee: coworker_employee,
        status: "active", activated_at: 2.days.ago)
    end
  end

  around do |example|
    keys = [
      DemoOutbound::ENV_KEY,
      "FRONTEND_URL",
      "TAX_STAFF_ENTRANCE_URL",
      "REQUIRE_MFA",
      "RLS_CONTEXT_GUARD_MODE"
    ]
    saved = keys.index_with { |k| ENV[k] }
    ENV[DemoOutbound::ENV_KEY] = %w[
      admin other.admin client coworker pat.paid cory.costing una.unlinked
      matching.emp live.tax
    ].map { |name| "#{name}@tax-self-demo.example" }.join(",")
    ENV["FRONTEND_URL"] = "#{staff_url}/app"
    ENV["TAX_STAFF_ENTRANCE_URL"] = tax_entrance_url
    # Keep REQUIRE_MFA=false so tests also prove tax_only MFA enforcement is unconditional.
    ENV["REQUIRE_MFA"] = "false"
    ENV["RLS_CONTEXT_GUARD_MODE"] = "raise"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 11, 10, 0))
    example.run
  ensure
    travel_back
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(demo_company, subdomain: true)
    enable_employee_app!(second_demo_company, subdomain: true)
    enable_employee_app!(other_org_demo_company, subdomain: true)
    enable_employee_app!(live_company_in_live_org, subdomain: false)
    enable_employee_app!(demo_company_in_live_org, subdomain: true)
    turn_on_demo_phone_clock!(demo_company, actor: demo_org_admin)
    turn_on_demo_phone_clock!(other_org_demo_company, actor: other_demo_admin)
    turn_on_demo_phone_clock!(demo_company_in_live_org, actor: live_org_admin)
    refresh_practice_choices!(demo_company)
    setup_tax_grants!
    assign_review_group!(demo_company, paid_employee, demo_org_admin)
  end

  def turn_on_demo_phone_clock!(target_company, actor:)
    TenantScope.with_company(target_company.id) do
      latest_id = CompanyModuleSwitch.where(company: target_company, key: Timekeeping::PhoneClock::SWITCH_KEY).maximum(:id)
      ModuleSwitch.turn_on_for_demo!(target_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: actor, expected_id: latest_id)
    end
  end

  def setup_tax_grants!
    TenantScope.as_system(reason: "Seed active Tax staff access grants for p2.12 specs") do
      [
        [ paid_tax_staff, demo_org, demo_org_admin, 51_001 ],
        [ costing_tax_staff, demo_org, demo_org_admin, 51_002 ],
        [ unlinked_tax_staff, demo_org, demo_org_admin, 51_003 ],
        [ live_tax_staff, live_org, live_org_admin, 51_004 ]
      ].each do |user, org, granter, tax_user_id|
        TaxStaffAccessGrant.create!(
          organization: org, user: user, tax_role: "employee", tax_user_id: tax_user_id,
          status: "active", granted_by: granter, granted_at: 1.day.ago
        )
      end
    end
  end

  def mfa_bearer(user, azp: EmployeeLinkHelpers::PAYROLL_ORIGIN, **extra)
    bearer(user.clerk_id, azp: azp, fva: [ 0, 0 ], two_factor_enabled: true, **extra)
  end

  def demo_mfa_headers(user, azp: demo_origin, origin: azp, **extra)
    mfa_bearer(user, azp: azp).merge("Origin" => origin).merge(extra)
  end

  def staff_headers(user, target_company: demo_company)
    mfa_bearer(user).merge("X-Company-Id" => target_company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def grant_time_only!(target_user, target_company: demo_company, actor: demo_org_admin, reason: "Non-payroll tax costing")
    post "/api/v1/admin/timekeeping_time_only_grants",
      params: { user_id: target_user.id, reason: reason }.to_json,
      headers: staff_headers(actor, target_company: target_company)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("grant", "id")
  end

  describe "Path A — tax_only user with active self-only EmployeeAccountLink (/clock and /clock/work)" do
    it "exposes vetted employee_app_url on /auth/me while keeping company_id nil and all Payroll admin/companies routes 403" do
      expect(paid_tax_staff.reload.company_id).to be_nil

      get "/api/v1/auth/me", headers: mfa_bearer(paid_tax_staff)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body

      expect(body.fetch("user")).to include(
        "role" => "tax_only",
        "company_id" => nil,
        "company_name" => nil,
        "home_company_id" => nil,
        "assigned_company_ids" => [],
        "capabilities" => [],
        "company_capabilities" => {},
        "tax_staff_entrance_url" => tax_entrance_url,
        "employee_app_url" => demo_origin
      )
      expect(body.fetch("user")).not_to have_key("employee_app_urls")
      expect(body.fetch("user")).not_to have_key("time_entry_url")
      expect(body.fetch("user")).not_to have_key("staff_console_url")
      expect(body.fetch("roles")).to include("staff" => false, "client" => false, "tax_staff" => true)
      expect(body.fetch("features")).to be_nil

      # Payroll companies and admin/client console routes remain strictly blocked.
      get "/api/v1/companies", headers: mfa_bearer(paid_tax_staff)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_only_payroll_forbidden")

      [
        "/api/v1/admin/employees",
        "/api/v1/admin/users",
        "/api/v1/admin/pay_periods",
        "/api/v1/admin/timekeeping_time_only_grants",
        "/api/v1/client/employees"
      ].each do |path|
        get path, headers: staff_headers(paid_tax_staff)
        expect(response).to have_http_status(:forbidden), "expected 403 for #{path}, got #{response.status}"
      end
    end

    it "exposes employee_app_urls when a tax_only user holds >1 openable self-only employee link" do
      second_employee = TenantScope.with_company(second_demo_company.id) do
        create(:employee, company: second_demo_company, department: nil, first_name: "Pat", last_name: "Paid",
          email: "pat.paid@tax-self-demo.example")
      end
      TenantScope.with_company(second_demo_company.id) do
        EmployeeAccountLink.create!(user: paid_tax_staff, company: second_demo_company, employee: second_employee,
          status: "active", activated_at: 1.day.ago)
      end

      get "/api/v1/auth/me", headers: mfa_bearer(paid_tax_staff)
      expect(response).to have_http_status(:ok), response.body
      user_json = response.parsed_body.fetch("user")
      expect(user_json).not_to have_key("employee_app_url")
      expect(user_json.fetch("employee_app_urls")).to contain_exactly(
        { "company_id" => demo_company.id, "company_name" => demo_company.name, "url" => demo_origin },
        { "company_id" => second_demo_company.id, "company_name" => second_demo_company.name, "url" => second_demo_origin }
      )
      expect(user_json["company_id"]).to be_nil
      expect(user_json["assigned_company_ids"]).to eq([])
    end

    it "opens /employee/links, /context, /clock, and /work_lines (Log my day) for their own link under MFA + RLS, and blocks other links" do
      link_headers = demo_mfa_headers(paid_tax_staff, "X-Employee-Link-Id" => paid_tax_link.id.to_s, "CONTENT_TYPE" => "application/json")

      get "/api/v1/employee/links", headers: demo_mfa_headers(paid_tax_staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links").map { |row| row["id"] }).to eq([ paid_tax_link.id ])

      get "/api/v1/employee/workspaces", headers: demo_mfa_headers(paid_tax_staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("employee_app" => true, "staff_console_url" => nil, "time_only_grants" => [])

      get "/api/v1/employee/context", headers: link_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("features", "phone_clock")).to be(true)

      get "/api/v1/employee/clock", headers: link_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "clocked_out", "can_clock" => true)

      post "/api/v1/employee/clock/in",
        params: { action_key: "p212-clock-in-1" }.to_json,
        headers: link_headers
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).to include("status" => "working", "saved" => true)

      get "/api/v1/employee/work_lines", headers: link_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["enabled"]).to be(true)

      post "/api/v1/employee/work_lines/day_logs",
        params: {
          action_key: "p212-day-log-1",
          work_date: PayrollBusinessClock.today.iso8601,
          lines: [ { minutes: 90, description: "Tax return preparation" } ]
        }.to_json,
        headers: link_headers
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("work_log", "total_minutes")).to eq(90)

      # Cannot open a coworker's employee link.
      coworker_headers = demo_mfa_headers(paid_tax_staff, "X-Employee-Link-Id" => coworker_link.id.to_s)
      [ "/api/v1/employee/context", "/api/v1/employee/clock", "/api/v1/employee/work_lines" ].each do |path|
        get path, headers: coworker_headers
        expect(response).to have_http_status(:not_found), "expected 404 for coworker link on #{path}"
      end

      # Still has nil company_id and zero assignments.
      expect(paid_tax_staff.reload.company_id).to be_nil
      expect(paid_tax_staff.accessible_company_ids).to eq([])
    end

    it "enforces MFA even when REQUIRE_MFA is false, fences pre-deactivation sessions, and refuses Clerk impersonation" do
      # Un-enrolled / unverified 2FA refused with 403 on clock, work_lines, and workspaces.
      no_mfa_headers = bearer(paid_tax_staff.clerk_id, azp: demo_origin, fva: [ 0, -1 ], two_factor_enabled: false)
        .merge("Origin" => demo_origin, "X-Employee-Link-Id" => paid_tax_link.id.to_s)
      [ "/api/v1/employee/clock", "/api/v1/employee/work_lines", "/api/v1/employee/workspaces" ].each do |path|
        get path, headers: no_mfa_headers
        expect(response).to have_http_status(:forbidden), "expected 403 MFA on #{path}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")
      end

      # Clerk impersonation (act claim) refused 404 across ALL Employee Portal routes and omitted on /auth/me.
      act_headers = mfa_bearer(paid_tax_staff, azp: demo_origin, act: { "sub" => "user_support" })
        .merge("Origin" => demo_origin, "X-Employee-Link-Id" => paid_tax_link.id.to_s)
      [
        "/api/v1/employee/links",
        "/api/v1/employee/context",
        "/api/v1/employee/statements",
        "/api/v1/employee/tax_forms",
        "/api/v1/employee/profile",
        "/api/v1/employee/clock",
        "/api/v1/employee/work_lines",
        "/api/v1/employee/workspaces"
      ].each do |path|
        get path, headers: act_headers
        expect(response).to have_http_status(:not_found), "expected 404 under act on #{path}"
      end

      # View-As employee view refuses tax_only link holders (parity with firm staff), while resolving regular employees.
      TenantScope.with_company(demo_company.id) do
        expect(ViewAsEmployeeContext.resolve(paid_employee, demo_company)).to be_nil
        expect(ViewAsEmployeeContext.resolve(coworker_employee, demo_company)).to be_present
      end

      get "/api/v1/auth/me", headers: mfa_bearer(paid_tax_staff, act: { "sub" => "user_support" })
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("user")).not_to have_key("employee_app_url")
      expect(response.parsed_body.fetch("user")).not_to have_key("time_entry_url")
      expect(response.parsed_body.dig("roles", "employee_links_count")).to eq(0)

      # Pre-deactivation session fenced on Employee Portal after deactivation + reactivation.
      closed_at = 20.minutes.ago
      paid_tax_staff.update!(deactivated_at: closed_at)
      clerk_session!("sess_#{paid_tax_staff.clerk_id}", user_id: paid_tax_staff.clerk_id, created_at: closed_at - 1.minute)
      get "/api/v1/employee/clock", headers: demo_mfa_headers(paid_tax_staff, "X-Employee-Link-Id" => paid_tax_link.id.to_s)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
    end

    it "refuses a TimeOnlyGrant for a tax_only user who is a payable worker at the same company (link or matching employee email)" do
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: paid_tax_staff.id, reason: "Attempt costing overlap" }.to_json,
        headers: staff_headers(demo_org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "payable_worker")

      # Even without an EmployeeAccountLink, a tax_only login matching an active Employee's email is refused.
      matching_email = "matching.emp@tax-self-demo.example"
      TenantScope.with_company(demo_company.id) do
        create(:employee, company: demo_company, department: nil, first_name: "Mina", last_name: "Match", email: matching_email)
      end
      matching_tax_user = create(:user, role: :tax_only, organization: demo_org, company: nil,
        name: "Mina Match", email: matching_email, clerk_id: "user_p212_matching_tax")

      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: matching_tax_user.id, reason: "Attempt email overlap" }.to_json,
        headers: staff_headers(demo_org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "payable_worker")
    end
  end

  describe "Path B — non-payroll tax_only contributor with TimekeepingTimeOnlyGrant (/time)" do
    it "grants time-only access, exposes vetted time_entry_url, submits costing entries, and blocks Payroll/employee data" do
      # Appears in admin candidate list while client role and paid_tax_staff do not.
      demo_client_user
      get "/api/v1/admin/timekeeping_time_only_grants", headers: staff_headers(demo_org_admin)
      expect(response).to have_http_status(:ok)
      candidate_ids = response.parsed_body.fetch("candidates").map { |row| row.fetch("id") }
      expect(candidate_ids).to include(costing_tax_staff.id.to_s)
      expect(candidate_ids).not_to include(paid_tax_staff.id.to_s, demo_client_user.id.to_s)

      grant_id = grant_time_only!(costing_tax_staff)
      employees_before = Employee.unscoped.count
      links_before = EmployeeAccountLink.count

      # /auth/me exposes tax_staff_entrance_url + vetted time_entry_url only; no employee_app_url, no Payroll company.
      get "/api/v1/auth/me", headers: mfa_bearer(costing_tax_staff)
      expect(response).to have_http_status(:ok)
      user_json = response.parsed_body.fetch("user")
      expect(user_json).to include(
        "role" => "tax_only",
        "company_id" => nil,
        "home_company_id" => nil,
        "assigned_company_ids" => [],
        "tax_staff_entrance_url" => tax_entrance_url,
        "time_entry_url" => "#{demo_origin}/time"
      )
      expect(user_json).not_to have_key("employee_app_url")
      expect(user_json).not_to have_key("employee_app_urls")
      expect(user_json).not_to have_key("staff_console_url")

      # /employee/workspaces returns the grant and staff_console_url: nil.
      get "/api/v1/employee/workspaces", headers: demo_mfa_headers(costing_tax_staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(
        "employee_app" => false,
        "staff_console_url" => nil,
        "time_only_grants" => [ { "id" => grant_id, "company_name" => demo_company.name, "demo" => true } ]
      )

      # Read & submit costing entry under MFA + origin/azp + RLS.
      grant_headers = demo_mfa_headers(costing_tax_staff, "X-Time-Only-Grant-Id" => grant_id, "CONTENT_TYPE" => "application/json")
      get "/api/v1/employee/time_only", headers: grant_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("purpose" => "costing")

      post "/api/v1/employee/time_only/entries",
        params: {
          action_key: "p212-costing-1",
          work_date: PayrollBusinessClock.today.iso8601,
          minutes: 75,
          description: "Client tax advisory call"
        }.to_json,
        headers: grant_headers
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("entry")).to include("minutes" => 75, "description" => "Client tax advisory call")

      # Zero employee, link, shift, or daily time records created.
      expect(Employee.unscoped.count).to eq(employees_before)
      expect(EmployeeAccountLink.count).to eq(links_before)
      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingShift.count).to eq(0)
        expect(DailyTimeRecord.count).to eq(0)
        expect(TimekeepingTimeOnlyEntry.where(user_id: costing_tax_staff.id).count).to eq(1)
      end

      # Cannot open any employee link, pay stub, or Payroll staff/companies route.
      get "/api/v1/companies", headers: mfa_bearer(costing_tax_staff)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_only_payroll_forbidden")

      [ "/api/v1/employee/context", "/api/v1/employee/statements", "/api/v1/employee/clock", "/api/v1/employee/work_lines" ].each do |path|
        get path, headers: demo_mfa_headers(costing_tax_staff, "X-Employee-Link-Id" => paid_tax_link.id.to_s)
        expect(response).to have_http_status(:not_found), "expected 404 on #{path}"
      end
    end

    it "enforces MFA, origin/azp, impersonation 404, client role refusal, and immediate cutover if user becomes payable" do
      grant_id = grant_time_only!(costing_tax_staff)

      # client role still refused.
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: demo_client_user.id, reason: "Should be refused" }.to_json,
        headers: staff_headers(demo_org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_user")

      # Unverified MFA refused 403 even with REQUIRE_MFA=false.
      no_mfa = bearer(costing_tax_staff.clerk_id, azp: demo_origin, fva: [ 0, -1 ], two_factor_enabled: true)
        .merge("Origin" => demo_origin, "X-Time-Only-Grant-Id" => grant_id)
      get "/api/v1/employee/time_only", headers: no_mfa
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_required")

      # Wrong azp / wrong origin returns 404.
      get "/api/v1/employee/time_only", headers: demo_mfa_headers(costing_tax_staff, azp: staff_url, "X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/time_only", headers: demo_mfa_headers(costing_tax_staff, origin: second_demo_origin, "X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)

      # Clerk impersonation (act claim) returns 404.
      act_grant_headers = mfa_bearer(costing_tax_staff, azp: demo_origin, act: { "sub" => "user_support" })
        .merge("Origin" => demo_origin, "X-Time-Only-Grant-Id" => grant_id)
      get "/api/v1/employee/time_only", headers: act_grant_headers
      expect(response).to have_http_status(:not_found)

      # View-as header returns 404.
      get "/api/v1/employee/time_only",
        headers: demo_mfa_headers(costing_tax_staff, "X-Time-Only-Grant-Id" => grant_id, ViewAsGrant::HEADER => "fake-view-as-token")
      expect(response).to have_http_status(:not_found)

      # If costing_tax_staff becomes an employee at demo_company, the grant immediately stops working.
      TenantScope.with_company(demo_company.id) do
        emp = create(:employee, company: demo_company, department: nil, first_name: "Cory", last_name: "Costing",
          email: costing_tax_staff.email)
        EmployeeAccountLink.create!(user: costing_tax_staff, company: demo_company, employee: emp,
          status: "active", activated_at: Time.current)
      end

      get "/api/v1/employee/time_only", headers: demo_mfa_headers(costing_tax_staff, "X-Time-Only-Grant-Id" => grant_id)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/auth/me", headers: mfa_bearer(costing_tax_staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("user")).not_to have_key("time_entry_url")
      expect(response.parsed_body.fetch("user")).to include("employee_app_url" => demo_origin)
    end
  end

  describe "tax_only user with neither employee link nor time-only grant" do
    it "omits both employee_app_url and time_entry_url on /auth/me" do
      get "/api/v1/auth/me", headers: mfa_bearer(unlinked_tax_staff)
      expect(response).to have_http_status(:ok)
      user_json = response.parsed_body.fetch("user")
      expect(user_json).to include("tax_staff_entrance_url" => tax_entrance_url, "company_id" => nil, "assigned_company_ids" => [])
      expect(user_json).not_to have_key("employee_app_url")
      expect(user_json).not_to have_key("employee_app_urls")
      expect(user_json).not_to have_key("time_entry_url")
      expect(user_json).not_to have_key("staff_console_url")

      get "/api/v1/employee/workspaces", headers: demo_mfa_headers(unlinked_tax_staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("employee_app" => false, "staff_console_url" => nil, "time_only_grants" => [])
    end
  end

  describe "demo/live boundary, cross-org isolation, and real-org off-by-default" do
    it "refuses crossing the demo/live boundary or organization boundary for standalone tax_only logins" do
      # Live-org standalone tax_only cannot be granted time-only on a demo company in the same live org.
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: live_tax_staff.id, reason: "Cross demo boundary" }.to_json,
        headers: staff_headers(live_org_admin, target_company: demo_company_in_live_org)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_user")

      # Demo-org standalone tax_only cannot be granted time-only in another demo organization.
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: costing_tax_staff.id, reason: "Cross org attempt" }.to_json,
        headers: staff_headers(other_demo_admin, target_company: other_org_demo_company)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_user")

      # Even if a link existed across the demo boundary, demo_boundary_allows? refuses it.
      expect(EmployeeLinks.demo_boundary_allows?(live_tax_staff, demo_company_in_live_org)).to be(false)
      expect(EmployeeLinks.demo_boundary_allows?(paid_tax_staff, live_company_in_live_org)).to be(false)
      expect(EmployeeLinks.demo_boundary_allows?(paid_tax_staff, other_org_demo_company)).to be(false)
      expect(EmployeeLinks.demo_boundary_allows?(live_tax_staff, live_company_in_live_org)).to be(true)
    end

    it "keeps timekeeping.phone_clock and time-only off by default for real (non-demo) organizations" do
      live_emp = TenantScope.with_company(live_company_in_live_org.id) do
        create(:employee, company: live_company_in_live_org, department: nil, first_name: "Liv", last_name: "Live",
          email: live_tax_staff.email)
      end
      live_link = TenantScope.with_company(live_company_in_live_org.id) do
        EmployeeAccountLink.create!(user: live_tax_staff, company: live_company_in_live_org, employee: live_emp,
          status: "active", activated_at: 1.day.ago)
      end

      expect(ModuleSwitch.on?(live_company_in_live_org, Timekeeping::PhoneClock::SWITCH_KEY)).to be(false)

      # Live-company employee app works for own info, while clock and work_lines stay off (404 module_switched_off).
      live_headers = mfa_bearer(live_tax_staff).merge("X-Employee-Link-Id" => live_link.id.to_s)
      get "/api/v1/employee/context", headers: live_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("features", "phone_clock")).to be_nil

      get "/api/v1/employee/clock", headers: live_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "module_switched_off")

      get "/api/v1/employee/work_lines", headers: live_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "module_switched_off")

      # Time-only grant creation stays refused while phone_clock is off for a real company.
      post "/api/v1/admin/timekeeping_time_only_grants",
        params: { user_id: live_tax_staff.id, reason: "Real org off" }.to_json,
        headers: staff_headers(live_org_admin, target_company: live_company_in_live_org)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "module_switched_off")
    end
  end
end
