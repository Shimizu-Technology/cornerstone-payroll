# frozen_string_literal: true

# A demo company with a manager (client site) and a worker (employee app) who
# can be practiced as, a real company next to it, and the super admin.
# Fictional people only.
module PracticeSessionHelpers
  STAFF_ORIGIN = EmployeeLinkHelpers::PAYROLL_ORIGIN

  def self.included(base)
    base.include EmployeeLinkHelpers

    base.let!(:organization) { create(:organization, name: "Example Bookkeeping") }
    base.let!(:real_company) { create(:company, organization: organization, name: "Example Real Client") }
    base.let!(:demo) do
      create_live_demo_company(organization: organization, name: "Harbor Finch Kitchen", subdomain_slug: "practice-finch",
        client_payroll_approval_required: true)
    end
    base.let!(:root) do
      create(:user, role: :super_admin, organization: organization, company: real_company, clerk_id: "user_practice_root", name: "Rae Root")
    end
    base.let!(:manager) do
      create(:user, :with_client_assignment, role: :client, client_access_level: "manager", organization: organization, company: demo,
        clerk_id: "user_practice_manager", name: "Marisol Example", email: "marisol@example.test")
    end
    base.let!(:employee) do
      create(:employee, company: demo, department: nil, first_name: "Tomas", last_name: "Example", email: "tomas@example.test",
        employment_type: "contractor", contractor_type: "individual", ssn_encrypted: "900-43-1010", w9_on_file: false)
    end
    base.let!(:worker) do
      create(:user, role: :portal_employee, organization: organization, company: demo, clerk_id: "user_practice_worker",
        name: "Tomas Example", email: "tomas@example.test")
    end
    base.let!(:link) { EmployeeAccountLink.create!(user: worker, company: demo, employee: employee, status: "active") }

    base.around do |example|
      saved = ENV.to_h.slice(DemoOutbound::ENV_KEY, "REQUIRE_MFA")
      ENV[DemoOutbound::ENV_KEY] = "marisol@example.test,tomas@example.test,sam@example.test"
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      [ DemoOutbound::ENV_KEY, "REQUIRE_MFA" ].each { |key| ENV[key] = saved[key] }
    end

    base.before do
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
        .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
      EmployeeAppSwitch::Enforcement.reset_cache!
      features = %w[tax_forms profile_requests stubs delivery_consent].index_with(true)
      demo.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_portals", hours_source: "manual",
        client_portal_enabled: true, employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => features } }
      )
      activate_employee_app!(demo, actor: root)
      TenantSubdomainRegistry.invalidate!
    end
  end

  def employee_site
    TenantSubdomainRegistry.tenant_origin(demo.subdomain_slug)
  end

  def staff_headers(user = root, company: demo, **claims)
    bearer(user.clerk_id, **{ fva: [ 30, 30 ], two_factor_enabled: true }.merge(claims))
      .merge("X-Company-Id" => company.id.to_s, "Origin" => STAFF_ORIGIN)
  end

  def start_practice(person = manager, headers: staff_headers)
    type = person.is_a?(Employee) ? "employee" : "client"
    post "/api/v1/auth/practice_session", params: { target_type: type, target_id: person.id }, headers: headers, as: :json
  end

  def practice_pass(person = manager)
    start_practice(person)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("pass")
  end

  # What the practice tab sends: the pass and nothing of the super admin's.
  def as_manager(pass, company: demo, origin: STAFF_ORIGIN)
    { "Authorization" => "Bearer #{pass}", "Origin" => origin, "X-Company-Id" => company&.id&.to_s }.compact
  end

  def as_worker(pass, origin: employee_site, link_id: link.id)
    { "Authorization" => "Bearer #{pass}", "Origin" => origin, "X-Employee-Link-Id" => link_id.to_s }
  end

  def expect_practice_over
    expect(response).to have_http_status(:unauthorized), "#{response.status} #{response.body}"
    expect(response.parsed_body).to eq("error" => PracticeSession::ENDED_MESSAGE, "code" => "practice_session_ended")
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end
end
