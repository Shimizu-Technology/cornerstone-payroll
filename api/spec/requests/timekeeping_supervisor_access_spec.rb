# frozen_string_literal: true

require "rails_helper"

# p3.01 (#874): a company-scoped time supervisor reviews team time in its own
# company and review groups, reads Roles & access, and opens its own employee
# view with the same identity. Everything else is refused, and its own shifts
# always need another reviewer.
RSpec.describe "Company-scoped time supervisor access", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let!(:home_company) { create(:company, organization: organization, name: "Live Home Co", payroll_environment: "live") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Supervisor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-supervisor-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-supervisor-demo" })
  end
  let!(:sibling_demo_company) do
    create(:company,
      organization: organization,
      name: "Sibling Supervisor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "sibling-supervisor-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sibling-supervisor-demo" })
  end
  let!(:other_org_company) do
    create(:company,
      organization: other_organization,
      name: "Other Org Supervisor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-org-supervisor-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-org-supervisor-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_sup_org_admin")
  end
  let(:other_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_org_company, name: "Otto Admin", clerk_id: "user_sup_other_admin")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.sup@demo-clock.example", clerk_id: "user_sup_supervisor")
  end
  let(:second_supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Tina Second",
      email: "tina.sup@demo-clock.example", clerk_id: "user_sup_second")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor", employment_type: "hourly") }
  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.sup@demo-clock.example", clerk_id: "user_sup_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.sup@demo-clock.example", clerk_id: "user_sup_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  # The supervisor also works here: one identity, one employee link.
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    saved_frontend = ENV["FRONTEND_URL"]
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben sam tina new].map { |name| "#{name}.sup@demo-clock.example" }.join(",")
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 7, 30))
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
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
    end
    TenantScope.with_company(sibling_demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(sibling_demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
    TenantScope.with_company(other_org_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_org_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: other_org_admin, expected_id: nil)
    end

    CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: second_supervisor, company: company, granted_by: org_admin)
  end

  def headers_for(user, target_company: company, extra: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id)).merge(extra)
  end

  def worker_headers(user, link)
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def revision_token(shift_id, user)
    get "/api/v1/supervisor/timekeeping_reviews/shifts/#{shift_id}", headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("shift", "source_revision", "revision_token")
  end

  # North: Ana and the supervisor's own employee record. South: Ben. The
  # supervisor and the second supervisor review North only.
  def setup_team!
    ids = {}
    travel_to Time.zone.parse("2026-12-06 07:00:00 +10:00") do
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Harbor Yard", code: "HY" }.to_json, headers: headers_for(org_admin)
      ids[:site] = response.parsed_body.dig("site", "id")
      post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Kitchen", code: "KT" }.to_json, headers: headers_for(org_admin)
      ids[:category] = response.parsed_body.dig("work_category", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "North", code: "N" }.to_json, headers: headers_for(org_admin)
      ids[:north] = response.parsed_body.dig("review_group", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "South", code: "S" }.to_json, headers: headers_for(org_admin)
      ids[:south] = response.parsed_body.dig("review_group", "id")

      { employee_a => ids[:north], employee_s => ids[:north], employee_b => ids[:south] }.each do |employee, group_id|
        put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
          params: { review_group_id: group_id, site_ids: [ ids[:site] ], primary_site_id: ids[:site], work_category_ids: [ ids[:category] ] }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:ok), response.body
      end

      # Time supervisors are eligible reviewers once assigned to the company.
      get "/api/v1/admin/timekeeping_assignments", headers: headers_for(org_admin)
      expect(response.parsed_body["eligible_reviewers"].map { |row| row["id"] }).to include(supervisor.id, second_supervisor.id)
      [ supervisor, second_supervisor ].each do |reviewer|
        post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:north]}/reviewers",
          params: { user_id: reviewer.id }.to_json, headers: headers_for(org_admin)
        expect(response).to have_http_status(:created), response.body
      end
    end

    travel_to Time.zone.parse("2026-12-06 08:00:00 +10:00") do
      { a: [ worker_a, link_a ], b: [ worker_b, link_b ], s: [ supervisor, link_s ] }.each do |key, (user, link)|
        post "/api/v1/employee/clock/in",
          params: { action_key: "sup-#{key}-in", site_id: ids[:site], work_category_id: ids[:category] }.to_json,
          headers: worker_headers(user, link)
        expect(response).to have_http_status(:created), response.body
        ids[:"shift_#{key}"] = response.parsed_body.dig("shift", "id")
      end
    end
    travel_to Time.zone.parse("2026-12-06 12:00:00 +10:00") do
      { a: [ worker_a, link_a ], b: [ worker_b, link_b ], s: [ supervisor, link_s ] }.each do |key, (user, link)|
        post "/api/v1/employee/clock/out", params: { action_key: "sup-#{key}-out" }.to_json, headers: worker_headers(user, link)
        expect(response).to have_http_status(:ok), response.body
      end
    end
    ids
  end

  describe "what a supervisor can do" do
    it "reviews team time only in its own review group and reads the Roles & access guide" do
      ids = setup_team!

      get "/api/v1/supervisor/context", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body["companies"].map { |row| row["id"] }).to eq([ company.id ])

      get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["assigned_review_groups"].map { |group| group["id"] }).to eq([ ids[:north] ])
      shift_ids = body["shifts"].map { |shift| shift["id"] }
      expect(shift_ids).to contain_exactly(ids[:shift_a], ids[:shift_s])
      expect(shift_ids).not_to include(ids[:shift_b])
      own_row = body["shifts"].find { |shift| shift["id"] == ids[:shift_s] }
      expect(own_row["self_review_blocked"]).to be(true)
      # Hours only: nothing about pay leaves the review surface.
      expect(response.body).not_to match(/pay_rate|hourly_rate|gross|net_pay|ssn|routing|account_number/i)
      expect(response.body).not_to match(/pay_basis|standard_weekly_hours|work_profile_pay_basis|work_profile_overtime_status/)

      get "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_b]}", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

      token = revision_token(ids[:shift_a], supervisor)
      post "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_a]}/decisions",
        params: {
          action_key: "sup-approve-a", review_status: "approved", reason: "Matches the schedule",
          expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: token
        }.to_json,
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("decision", "actor_user_id")).to eq(supervisor.id)
      expect(response.body).not_to match(/pay_basis|standard_weekly_hours|work_profile_overtime_status/)

      get "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_a]}", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      detail = response.parsed_body
      expect(detail["shift"]["decisions"]).not_to be_empty
      expect(detail.dig("shift", "pay_policy", "work_profile")).to include("overtime_review_applies" => true)
      expect(response.body).not_to match(/pay_basis|standard_weekly_hours|work_profile_pay_basis|work_profile_overtime_status/)

      get "/api/v1/supervisor/roles_access", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      guide = response.parsed_body
      expect(guide.dig("viewer", "role")).to eq("time_supervisor")
      expect(guide.dig("viewer", "review_groups").map { |group| group["id"] }).to eq([ ids[:north] ])
      expect(guide.dig("viewer", "employee_view_available")).to be(true)
      expect(guide.dig("self_review", "key")).to eq("another_reviewer_required")
      expect(guide["roles"].map { |role| role["key"] }).to eq(
        %w[employee time_supervisor client_administrator firm_payroll_staff firm_administrator]
      )
      supervisor_role = guide["roles"].find { |role| role["key"] == "time_supervisor" }
      expect(supervisor_role["cannot"].join(" ")).to include("pay rates", "payroll", "any other company", "their own shifts")
      expect(supervisor_role["can"].join(" ")).to include("Download team hours", "shift activity for those people")
      expect(supervisor_role["cannot"].join(" ")).to include("payroll record activity history")
      staff_role = guide["roles"].find { |role| role["key"] == "firm_payroll_staff" }
      expect(staff_role["can"].join(" ")).to include("hours exports", "activity history")
    end

    it "opens its own employee view with the same identity and can switch back" do
      get "/api/v1/auth/me", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      me = response.parsed_body
      expect(me.dig("roles", "time_supervisor")).to be(true)
      expect(me.dig("roles", "staff")).to be(false)
      expect(me.dig("roles", "client")).to be(false)
      expect(me.dig("roles", "employee_links_count")).to eq(1)
      expect(me.dig("user", "capabilities")).to eq([])
      expect(me.dig("user", "assigned_company_ids")).to eq([])

      get "/api/v1/employee/context", headers: worker_headers(supervisor, link_s)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["supervisor_workspace_url"]).to eq("https://payroll.example.test/supervisor")

      # A plain worker's employee view never offers the supervisor workspace.
      get "/api/v1/employee/context", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).not_to have_key("supervisor_workspace_url")
    end

    it "keeps an employee view entrance for a supervisor who works for two companies" do
      sibling_employee = create(:employee, company: sibling_demo_company, department: nil, first_name: "Sam", last_name: "Supervisor", employment_type: "hourly")
      EmployeeAccountLink.create!(user: supervisor, company: sibling_demo_company, employee: sibling_employee, status: "active")
      enable_employee_app!(sibling_demo_company, subdomain: true)
      TenantSubdomainRegistry.invalidate!
      CompanyAssignment.create!(user: supervisor, company: sibling_demo_company, granted_by: org_admin)

      harbor = EmployeeLinks::AppUrl.origin_for(company)
      sibling = EmployeeLinks::AppUrl.origin_for(sibling_demo_company)
      expect([ harbor, sibling ].uniq.size).to eq(2)

      get "/api/v1/supervisor/context", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["employee_app_urls"]).to contain_exactly(
        { "company_id" => company.id, "company_name" => company.name, "url" => harbor },
        { "company_id" => sibling_demo_company.id, "company_name" => sibling_demo_company.name, "url" => sibling }
      )
      # The active company's entrance, so the primary link still works.
      expect(body["employee_app_url"]).to eq(harbor)

      get "/api/v1/supervisor/context", headers: headers_for(supervisor, target_company: sibling_demo_company)
      expect(response.parsed_body["employee_app_url"]).to eq(sibling)

      get "/api/v1/auth/me", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("user", "employee_app_urls").map { |row| row["url"] }).to contain_exactly(harbor, sibling)
    end

    it "lets firm staff read the same guide on a company with the phone clock on" do
      get "/api/v1/admin/timekeeping_roles_access", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body.dig("viewer", "role")).to eq("firm_administrator")

      get "/api/v1/admin/timekeeping_roles_access", headers: headers_for(org_admin, target_company: home_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end

  describe "self-review across view switching" do
    it "never lets the supervisor approve, deny or correct its own shift, before or after using its employee view" do
      ids = setup_team!
      own_token = revision_token(ids[:shift_s], supervisor)

      attempt_own_review = lambda do |suffix|
        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_s]}/decisions",
          params: {
            action_key: "sup-self-approve-#{suffix}", review_status: "approved", reason: "My own day",
            expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: own_token
          }.to_json,
          headers: headers_for(supervisor, extra: { "X-Workspace-View" => "supervisor" })
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")

        post "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_s]}/corrections",
          params: {
            action_key: "sup-self-correct-#{suffix}",
            corrected_clocked_in_at: "2026-12-06T07:00:00+10:00", corrected_clocked_out_at: "2026-12-06T13:00:00+10:00",
            reason: "Add an hour to my own day",
            expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: own_token
          }.to_json,
          headers: headers_for(supervisor)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")
      end

      attempt_own_review.call("before")

      # Switch to the employee view (same identity), then back.
      get "/api/v1/employee/context", headers: worker_headers(supervisor, link_s)
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/clock", headers: worker_headers(supervisor, link_s)
      expect(response.status).to be < 500

      attempt_own_review.call("after")

      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(shift_id: ids[:shift_s]).count).to eq(0)
        expect(TimekeepingShiftCorrection.where(shift_id: ids[:shift_s]).count).to eq(0)
      end

      # A different authorized reviewer can decide it.
      second_token = revision_token(ids[:shift_s], second_supervisor)
      post "/api/v1/supervisor/timekeeping_reviews/shifts/#{ids[:shift_s]}/decisions",
        params: {
          action_key: "second-approves-sam", review_status: "approved", reason: "Reviewed by a second supervisor",
          expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: second_token
        }.to_json,
        headers: headers_for(second_supervisor)
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "what a supervisor is denied" do
    let(:pay_period) { create(:pay_period, company: company) }

    it "refuses every payroll, pay, identity and administrator surface in the staff namespace" do
      denied = [
        [ :get, "/api/v1/admin/employees" ],
        [ :get, "/api/v1/admin/employees/#{employee_a.id}" ],
        [ :patch, "/api/v1/admin/employees/#{employee_a.id}" ],
        [ :get, "/api/v1/admin/pay_periods" ],
        [ :get, "/api/v1/admin/pay_periods/#{pay_period.id}" ],
        [ :post, "/api/v1/admin/pay_periods/#{pay_period.id}/approve" ],
        [ :post, "/api/v1/admin/pay_periods/#{pay_period.id}/commit" ],
        [ :post, "/api/v1/admin/pay_periods/#{pay_period.id}/void" ],
        [ :get, "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items" ],
        [ :get, "/api/v1/admin/pay_stubs/employee/#{employee_a.id}" ],
        [ :get, "/api/v1/admin/pay_stubs/1/download" ],
        [ :get, "/api/v1/admin/reports/payroll_register" ],
        [ :get, "/api/v1/admin/reports/payroll_register_pdf" ],
        [ :get, "/api/v1/admin/check_register" ],
        [ :get, "/api/v1/admin/audit_logs" ],
        [ :get, "/api/v1/admin/users" ],
        [ :post, "/api/v1/admin/users" ],
        [ :get, "/api/v1/admin/company_assignments" ],
        [ :get, "/api/v1/admin/companies/#{company.id}" ],
        [ :patch, "/api/v1/admin/companies/#{company.id}" ],
        [ :post, "/api/v1/admin/companies" ],
        [ :get, "/api/v1/admin/companies/#{company.id}/entitlements" ],
        [ :get, "/api/v1/admin/organizations/#{organization.id}/module_switches" ],
        [ :get, "/api/v1/admin/tax_configs" ],
        [ :get, "/api/v1/admin/timekeeping_reviews" ],
        [ :get, "/api/v1/admin/timekeeping_assignments" ],
        [ :get, "/api/v1/admin/timekeeping_kiosks" ],
        [ :get, "/api/v1/admin/timekeeping_roles_access" ]
      ]
      denied.each do |verb, path|
        public_send(verb, path, params: (verb == :get ? nil : {}.to_json), headers: headers_for(supervisor))
        # 403, or a non-enumerating 404 where a guard resolves the company first.
        expect(response.status).to be_in([ 403, 404 ]), "#{verb.upcase} #{path} answered #{response.status}: #{response.body}"
      end
    end

    it "refuses the service-level exception attestation, even for a reviewer in the group" do
      ids = setup_team!

      expect do
        TenantScope.with_company(company.id) do
          Timekeeping::PhoneClock.attest_exception!(
            company: company, actor: supervisor, shift_id: ids[:shift_a], exception_type: "meal_waiver",
            action_key: "sup-attest-a", reason: "Attempt", evidence_summary: "Attempt"
          )
        end
      end.to raise_error(Timekeeping::PhoneClock::ForbiddenError)
    end

    it "refuses the client portal, its pay statements and registers" do
      [
        "/api/v1/client/employees",
        "/api/v1/client/employees/#{employee_a.id}",
        "/api/v1/client/pay_periods",
        "/api/v1/client/pay_stubs/employee/#{employee_a.id}",
        "/api/v1/client/pay_stubs/1/download",
        "/api/v1/client/reports/payroll_register",
        "/api/v1/client/reports/payroll_register_pdf"
      ].each do |path|
        get path, headers: headers_for(supervisor)
        expect(response).to have_http_status(:forbidden), "GET #{path} answered #{response.status}: #{response.body}"
      end

      get "/api/v1/companies", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["companies"]).to eq([])

      get "/api/v1/notification_settings", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
    end

    it "never opens a coworker's employee records or pay statements through the employee app" do
      get "/api/v1/employee/statements", headers: worker_headers(supervisor, link_a)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/context", headers: worker_headers(supervisor, link_b)
      expect(response).to have_http_status(:not_found)
    end

    it "refuses every other company, a revoked assignment, a switched-off clock and support view-as" do
      setup_team!

      [ sibling_demo_company, other_org_company, home_company ].each do |target|
        get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor, target_company: target)
        expect(response).to have_http_status(:forbidden), "#{target.name}: #{response.status} #{response.body}"
        expect(response.parsed_body["code"]).to eq("company_context_unavailable")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
      get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor, extra: { "X-Company-Id" => "abc" })
      expect(response).to have_http_status(:forbidden)

      # Staff, client and employee identities never enter the supervisor namespace.
      [ org_admin, worker_a ].each do |user|
        get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("time_supervisor_required")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end

      # Employer attestation stays staff-only: no supervisor route exists.
      post "/api/v1/supervisor/timekeeping_reviews/shifts/1/exceptions/attest", params: {}.to_json, headers: headers_for(supervisor)
      expect(response).to have_http_status(:not_found)

      # Support view-as fails closed (ViewAsEnforcement answers first for an unusable grant).
      get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor, extra: { ViewAsGrant::HEADER => "grant-token" })
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.parsed_body).not_to have_key("shifts")

      TenantScope.with_company(company.id) do
        latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Supervisor dark check")
      end
      get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      CompanyAssignment.where(user: supervisor, company: company).destroy_all
      get "/api/v1/supervisor/roles_access", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("company_context_unavailable")
    end

    it "refuses an expired assignment and a deactivated login on the next request" do
      CompanyAssignment.where(user: supervisor, company: company).update_all(expires_at: 1.minute.ago)
      get "/api/v1/supervisor/roles_access", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)

      CompanyAssignment.where(user: supervisor, company: company).update_all(expires_at: nil)
      supervisor.update!(active: false)
      get "/api/v1/supervisor/roles_access", headers: headers_for(supervisor)
      expect(response.status).to be_in([ 401, 403 ])
    end
  end

  describe "a deactivated then reactivated supervisor login" do
    it "refuses its pre-deactivation session on both the supervisor workspace and the employee app" do
      old_session = bearer(supervisor.clerk_id, sid: "sess_before_deactivation")

      get "/api/v1/supervisor/context", headers: headers_for(supervisor, extra: old_session)
      expect(response).to have_http_status(:ok)

      supervisor.update!(active: false)
      supervisor.update!(active: true)
      deactivated_at = supervisor.reload.deactivated_at
      expect(deactivated_at).to be_present

      # Clerk's view of each session, relative to the deactivation the fence reads.
      clerk_session!("sess_before_deactivation", user_id: supervisor.clerk_id, created_at: deactivated_at - 1.hour)
      clerk_session!("sess_after_reactivation", user_id: supervisor.clerk_id, created_at: deactivated_at + 10.minutes)
      new_session = bearer(supervisor.clerk_id, sid: "sess_after_reactivation")

      [
        [ "/api/v1/supervisor/context", headers_for(supervisor, extra: old_session) ],
        [ "/api/v1/supervisor/timekeeping_reviews", headers_for(supervisor, extra: old_session) ],
        [ "/api/v1/employee/context", worker_headers(supervisor, link_s).merge(old_session) ],
        [ "/api/v1/employee/clock", worker_headers(supervisor, link_s).merge(old_session) ]
      ].each do |path, headers|
        get path, headers: headers
        expect(response).to have_http_status(:unauthorized), "#{path}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("session_predates_reactivation"), "#{path}: #{response.body}"
      end

      post "/api/v1/employee/clock/in",
        params: { action_key: "fenced-old-session" }.to_json,
        headers: worker_headers(supervisor, link_s).merge(old_session)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("session_predates_reactivation")

      get "/api/v1/supervisor/context", headers: headers_for(supervisor, extra: new_session)
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/context", headers: worker_headers(supervisor, link_s).merge(new_session)
      expect(response).to have_http_status(:ok)
    end
  end

  describe "inviting a time supervisor" do
    before do
      allow_any_instance_of(PayrollInvitation).to receive(:send_invite).and_return(success: false, error: "not sent in tests")
    end

    it "lets an organization admin invite one only for companies with the phone clock on" do
      post "/api/v1/admin/users",
        params: { user: { email: "new.sup@demo-clock.example", name: "New Supervisor", role: "time_supervisor", company_ids: [ company.id ] } }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      created = User.find_by!(email: "new.sup@demo-clock.example")
      expect(created).to be_time_supervisor
      expect(created.company_id).to eq(company.id)
      expect(created.supervisor_company_ids).to eq([ company.id ])
      expect(created.accessible_company_ids).to eq([])

      post "/api/v1/admin/users",
        params: { user: { email: "live.sup@example.test", name: "Live Supervisor", role: "time_supervisor", company_ids: [ home_company.id ] } }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("phone clock")

      post "/api/v1/admin/users",
        params: { user: { email: "none.sup@example.test", name: "No Company", role: "time_supervisor" } }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("time_supervisor_company_required")
    end

    it "keeps a supervisor login's role fixed" do
      patch "/api/v1/admin/users/#{supervisor.id}",
        params: { user: { role: "manager" } }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("time_supervisor_role_fixed")
      expect(supervisor.reload).to be_time_supervisor
    end
  end
end
