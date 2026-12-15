# frozen_string_literal: true

require "rails_helper"

# p3.11 (#884): an authorized administrator hires, invites, issues kiosk access,
# previews a separation, records it and rehires a worker. A time supervisor,
# an employee, an accountant without client management and a View As or Clerk
# "act" session cannot.
RSpec.describe "Admin worker lifecycle (p3.11 / #884)", type: :request do
  include EmployeeLinkHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p311_admin")
  end
  let(:manager) do
    create(:user, role: :manager, organization: organization, company: company, name: "Mia Manager", clerk_id: "user_p311_manager")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.sup@demo-clock.example", clerk_id: "user_p311_supervisor")
  end
  let(:accountant) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Ash Accountant", clerk_id: "user_p311_accountant")
  end
  let(:client_user) do
    create(:user, role: :client, organization: organization, company: company, name: "Cal Client", email: "cal.client@demo-clock.example", clerk_id: "user_p311_client").tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:portal_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Worker",
      email: "ana.worker@demo-clock.example", clerk_id: "user_p311_portal")
  end
  let(:super_admin) do
    create(:user, role: :super_admin, organization: organization, company: company, view_as_allowed: true, clerk_id: "user_p311_super")
  end
  let(:setup) { native_pay_setup!(company, admin) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sam.sup@demo-clock.example,ana.worker@demo-clock.example,cal.client@demo-clock.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    ensure_verified_test_tax_years(2026)
    setup
    enable_employee_app!(company)
  end

  def headers(user)
    { "X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id))
  end

  def hire_params
    { employee: {
      first_name: "Lena", last_name: "Hire", email: "lena.hire@demo-clock.example", phone: "671-555-0188",
      date_of_birth: "1994-03-04", ssn: "900701234", ssn_confirmation: "900701234", employment_type: "hourly", pay_rate: 18,
      pay_frequency: "biweekly", filing_status: "single", hire_date: "2026-11-02", w4_effective_on: "2026-11-02",
      address_line1: "1 Marine Corps Dr", city: "Hagatna", state: "GU", zip: "96910", company_id: company.id
    } }
  end

  def assign_site!(employee)
    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin }
      site = assignments.create_site!(company: company, params: { name: "Harbor Finch Galley", code: "GAL" }, authorize: auth)[:id]
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ site ], primary_site_id: site }, authorize: auth)
    end
  end

  it "lets an administrator hire, invite, issue kiosk access, preview separation, record it and rehire" do
    post "/api/v1/admin/employees", params: hire_params.to_json, headers: headers(admin)
    expect(response).to have_http_status(:created), response.body
    employee = Employee.unscoped.find(response.parsed_body.dig("data", "id"))
    expect(employee).to have_attributes(company_id: company.id, status: "active")

    post "/api/v1/admin/employees/#{employee.id}/employee_app/invite", params: { delivery: "code" }.to_json, headers: headers(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(EmployeeAccountLink.unscoped.where(employee_id: employee.id, status: "invited")).to exist

    assign_site!(employee)
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: headers(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["pin"]).to be_present
    expect(TimekeepingKioskWorkerCredential.unscoped.where(employee_id: employee.id, status: "active")).to exist

    get "/api/v1/admin/employees/#{employee.id}/separation_preview",
      params: { effective_date: "2026-12-11", separation_kind: "discharge" }, headers: headers(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    preview = response.parsed_body.fetch("separation_preview")
    expect(preview).to include("can_record_separation" => true, "rehearsal_only" => true)
    expect(preview["access_revocation"]).to include("kiosk_credential" => "active", "employee_app" => "invited")
    expect(preview["final_pay_deadline"]).to include("rule_key" => "discharge_next_business_day", "deadline_on" => "2026-12-14")
    expect(Employee.unscoped.find(employee.id).status).to eq("active")

    post "/api/v1/admin/employees/#{employee.id}/terminate", headers: headers(admin),
      params: { termination: { effective_date: "2026-12-11", last_worked_on: "2026-12-11", reason_category: "involuntary" } }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload).to have_attributes(status: "terminated", termination_date: Date.new(2026, 12, 11))

    post "/api/v1/admin/employees/#{employee.id}/reactivate", headers: headers(admin),
      params: { reactivation: { effective_date: "2026-12-18" } }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload).to have_attributes(status: "active", termination_date: nil)
    expect(employee.employee_status_events.order(:id).pluck(:event_type)).to eq(%w[terminated reactivated])
  end

  it "answers a manager the same way and refuses an accountant without client management" do
    employee = TenantScope.as_system(reason: "p3.11 lifecycle fixture") do
      create(:employee, :hourly, company: company, department: nil, hire_date: Date.new(2026, 11, 2))
    end
    path = "/api/v1/admin/employees/#{employee.id}/separation_preview"
    get path, params: { effective_date: "2026-12-11", separation_kind: "resignation" }, headers: headers(manager)
    expect(response).to have_http_status(:ok)
    get path, params: { effective_date: "2026-12-11", separation_kind: "resignation" }, headers: headers(accountant)
    expect(response).to have_http_status(:forbidden)
  end

  describe "who is refused every lifecycle and final-pay action" do
    let(:employee) do
      TenantScope.as_system(reason: "p3.11 lifecycle fixture") do
        create(:employee, :hourly, company: company, department: nil, hire_date: Date.new(2026, 11, 2),
          status: "terminated", termination_date: Date.new(2026, 12, 11))
      end
    end

    def actions
      id = employee.id
      rehearsal = "/api/v1/admin/employees/#{id}/final_pay_rehearsals"
      [
        [ :post, "/api/v1/admin/employees", hire_params ],
        [ :post, "/api/v1/admin/employees/#{id}/employee_app/invite", { delivery: "code" } ],
        [ :post, "/api/v1/admin/timekeeping_kiosks/workers/#{id}/pin", {} ],
        [ :put, "/api/v1/admin/timekeeping_kiosks/workers/#{id}/credential", { worker_code: "A1", pin: "4821" } ],
        [ :get, "/api/v1/admin/employees/#{id}/separation_preview", { effective_date: "2026-12-11", separation_kind: "discharge" } ],
        [ :post, "/api/v1/admin/employees/#{id}/terminate", { termination: { effective_date: "2026-12-11" } } ],
        [ :post, "/api/v1/admin/employees/#{id}/reactivate", { reactivation: { effective_date: "2026-12-18" } } ],
        [ :get, rehearsal, {} ],
        [ :get, "#{rehearsal}/1", {} ],
        [ :post, rehearsal, { pay_period_id: 1, separation_kind: "discharge" } ],
        [ :post, "#{rehearsal}/1/delivery", { method: "paper_check", delivered_at: "2026-12-14T08:00:00Z", reference: "CHK-1042" } ],
        [ :post, "#{rehearsal}/1/dispute", { total_claimed_cents: 100, conceded_amount_cents: 50, unconditional: true } ],
        [ :post, "#{rehearsal}/1/notices", { recipient: "worker", recorded_at: "2026-12-14T08:00:00Z", reference: "Letter 1" } ],
        [ :post, "#{rehearsal}/1/conceded_payment", { amount_cents: 50, method: "paper_check", delivered_at: "2026-12-14T08:00:00Z", reference: "CHK-2", unconditional: true } ],
        [ :post, "#{rehearsal}/1/resolution", { resolution_kind: "paid_in_full", note: "Remaining wages paid", reference: "Case 1" } ]
      ]
    end

    let(:pay_figures) { /gross|net_pay|earned_gross_cents|pay_rate|wage|_cents|claimed|conceded/i }

    def final_pay_actions
      actions.select { |_verb, path, _params| path.include?("separation_preview") || path.include?("final_pay_rehearsals") }
    end

    # Every refused response is checked for pay figures, not just the last one.
    def refused_for(headers_for_user, calls = actions)
      calls.map do |verb, path, params|
        send(verb, path, params: verb == :get ? params : params.to_json, headers: headers_for_user)
        expect(response.body).not_to match(pay_figures), "#{verb} #{path}: #{response.body}"
        [ verb, path, response.status ]
      end
    end

    it "refuses a time supervisor with 403 and never returns pay figures" do
      statuses = refused_for(headers(supervisor))
      expect(statuses.map(&:last).uniq).to eq([ 403 ])
    end

    it "refuses an employee login and a client administrator, with no pay figures" do
      [ portal_user, client_user ].each do |user|
        # A demo login on the staff host is turned away at sign-in (401); the rest are 403.
        statuses = refused_for(headers(user)).map(&:last).uniq
        expect(statuses).to all(be_in([ 401, 403 ]))
      end
    end

    it "refuses an accountant without client management on every separation and final pay action, with no pay figures" do
      statuses = refused_for(headers(accountant), final_pay_actions)
      expect(statuses.size).to eq(9)
      expect(statuses.map(&:last).uniq).to eq([ 403 ])
    end

    it "refuses a Clerk act (sign in as) session on every separation and final pay action, with no pay figures" do
      act_headers = headers(admin).merge(bearer(admin.clerk_id, act: { "sub" => "user_support" }))
      final_pay_actions.each do |verb, path, params|
        send(verb, path, params: verb == :get ? params : params.to_json, headers: act_headers)
        expect(response).to have_http_status(:forbidden), "#{verb} #{path}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("view_as_forbidden")
        expect(response.body).not_to match(pay_figures)
      end
    end

    it "refuses a View As grant on the separation and final pay endpoints" do
      post "/api/v1/auth/view_as", headers: headers(super_admin),
        params: { target_type: "client", target_id: client_user.id, reason: "Check final pay access" }.to_json
      expect(response).to have_http_status(:created)
      view_headers = headers(super_admin).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
      # A View As support view reaches the client surface only; the admin
      # workspace, where worker lifecycle and final pay live, is unavailable.
      final_pay_actions.each do |verb, path, params|
        send(verb, path, params: verb == :get ? params : params.to_json, headers: view_headers)
        expect(response.status).to be_in([ 403, 404 ]), "#{verb} #{path}: #{response.body}"
        expect(response.parsed_body["code"]).to be_in(%w[view_as_unavailable view_as_read_only])
        expect(response.body).not_to match(pay_figures)
      end
    end
  end

  it "documents the supervisor restrictions in the roles and access guide" do
    cannot = Timekeeping::RolesAccessGuide::ROLES.find { |role| role[:key] == "time_supervisor" }.fetch(:cannot)
    expect(cannot).to include(a_string_matching(/Hire, invite, issue kiosk access to, separate or rehire workers/))
    expect(cannot).to include(a_string_matching(/final pay/i))
  end
end
