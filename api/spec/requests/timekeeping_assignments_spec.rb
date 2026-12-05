# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping schedules and allowed work categories", type: :request do
  include EmployeeLinkHelpers
  let!(:organization) { create(:organization) }
  let!(:demo_company) do
    create(
      :company,
      organization: organization,
      name: "Harbor Demo Works",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-demo" }
    )
  end
  let!(:other_demo_company) do
    create(
      :company,
      organization: organization,
      name: "Lagoon Demo Works",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lagoon-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lagoon-demo" }
    )
  end
  let!(:real_company) do
    create(:company, organization: organization, name: "Real Client Co", demo: false)
  end

  let!(:manager) do
    create(:user, role: :manager, organization: organization, company: demo_company, clerk_id: "user_tk_assign_mgr", email: "mgr@demo-assign.example")
  end
  let!(:accountant) do
    create(:user, role: :accountant, organization: organization, company: demo_company, clerk_id: "user_tk_assign_acct", email: "acct@demo-assign.example")
  end
  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: demo_company, clerk_id: "user_tk_assign_admin", email: "admin@demo-assign.example")
  end

  let!(:employee_a) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, first_name: "Alex", last_name: "Rivera", email: "alex.rivera@demo-assign.example")
    end
  end
  let!(:employee_b) do
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, first_name: "Morgan", last_name: "Santos", email: "morgan.santos@demo-assign.example")
    end
  end
  let!(:worker_user_a) do
    create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: "user_tk_assign_worker_a", email: "alex.rivera@demo-assign.example")
  end
  let!(:worker_user_b) do
    create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: "user_tk_assign_worker_b", email: "morgan.santos@demo-assign.example")
  end
  let!(:link_a) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee_a, user: worker_user_a, status: "active", activated_at: 2.days.ago)
    end
  end
  let!(:link_b) do
    TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee_b, user: worker_user_b, status: "active", activated_at: 2.days.ago)
    end
  end

  let(:demo_origin) { "https://#{demo_company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  def staff_headers(user, company = demo_company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Company-Id" => company.id.to_s
    )
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "Origin" => demo_origin
    )
  end

  around do |example|
    saved = ENV.to_h.slice("AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY)
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "alex.rivera@demo-assign.example,morgan.santos@demo-assign.example"
    example.run
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    [ demo_company, other_demo_company ].each do |co|
      enable_employee_app!(co, subdomain: true)
      TenantScope.with_company(co.id) do
        ModuleSwitch.turn_on_for_demo!(co, Timekeeping::Assignments::SWITCH_KEY, actor: org_admin, expected_id: nil)
      end
    end
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    CompanyAssignment.create!(user: manager, company: demo_company)
    CompanyAssignment.create!(user: accountant, company: demo_company)
  end

  it "lets an authorized operator assign schedules, sites, review groups and work categories, lets the worker see and record valid choices, and blocks unassigned, archived, and stale submissions while preserving historical evidence" do
    # 1. Operator creates representative catalog entries.
    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "North Yard", code: "NY" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    north_site_id = response.parsed_body.dig("site", "id")

    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "South Depot", code: "SD" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    south_site_id = response.parsed_body.dig("site", "id")

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "Field Crew A" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    group_a_id = response.parsed_body.dig("review_group", "id")

    post "/api/v1/admin/timekeeping_assignments/work_categories",
      params: { name: "Installation", code: "INST" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    install_cat_id = response.parsed_body.dig("work_category", "id")

    post "/api/v1/admin/timekeeping_assignments/work_categories",
      params: { name: "Inspection", code: "INSP" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    inspect_cat_id = response.parsed_body.dig("work_category", "id")

    post "/api/v1/admin/timekeeping_assignments/schedules",
      params: {
        name: "Weekday Day Shift",
        workdays: [ 1, 2, 3, 4, 5 ],
        start_time_minutes: 480,
        end_time_minutes: 1020,
        early_clock_in_minutes: 5
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:created)
    day_schedule_id = response.parsed_body.dig("schedule", "id")

    # 2. Operator assigns worker A (North Yard + Installation only; South Depot & Inspection unassigned).
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: {
        schedule_id: day_schedule_id,
        review_group_id: group_a_id,
        site_ids: [ north_site_id ],
        primary_site_id: north_site_id,
        work_category_ids: [ install_cat_id ]
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("assignment", "version")).to eq(1)

    # 3. Operator can see the assignment in workspace and worker detail.
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    worker_row = response.parsed_body.fetch("workers").find { |w| w["employee_id"] == employee_a.id }
    expect(worker_row.dig("assignment", "schedule", "name")).to eq("Weekday Day Shift")
    expect(worker_row.dig("assignment", "review_group", "name")).to eq("Field Crew A")

    # 4. Worker A sees their assigned schedule and allowed choices (and NOT unassigned South Depot / Inspection).
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["can_select_work"]).to eq(true)
    expect(body["assignment_version"]).to eq(1)
    expect(body.dig("schedule", "name")).to eq("Weekday Day Shift")
    expect(body.dig("review_group", "name")).to eq("Field Crew A")
    expect(body["allowed_sites"].map { |s| s["id"] }).to eq([ north_site_id ])
    expect(body["allowed_work_categories"].map { |c| c["id"] }).to eq([ install_cat_id ])

    # Worker B (unassigned) sees no allowed choices and cannot select Worker A's choices.
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_b, link_b)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["can_select_work"]).to eq(false)
    expect(response.parsed_body["allowed_sites"]).to eq([])

    post "/api/v1/employee/schedule/selections",
      params: { site_id: north_site_id, work_category_id: install_cat_id },
      as: :json, headers: worker_headers(worker_user_b, link_b)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("no_active_assignment")

    # 5. Worker A cannot select unassigned South Depot or Inspection.
    post "/api/v1/employee/schedule/selections",
      params: { site_id: south_site_id, work_category_id: install_cat_id, expected_assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_not_assigned")

    post "/api/v1/employee/schedule/selections",
      params: { site_id: north_site_id, work_category_id: inspect_cat_id, expected_assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("work_category_not_assigned")

    # 6. Worker A records a valid assigned work choice.
    post "/api/v1/employee/schedule/selections",
      params: { site_id: north_site_id, work_category_id: install_cat_id, expected_assignment_version: 1, note: "Morning dispatch" },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:created)
    evidence_id = response.parsed_body.dig("selection", "id")
    expect(response.parsed_body.dig("selection", "site_name")).to eq("North Yard")
    expect(response.parsed_body.dig("selection", "work_category_name")).to eq("Installation")

    # 7. Operator archives North Yard and Installation.
    post "/api/v1/admin/timekeeping_assignments/sites/#{north_site_id}/archive",
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("site", "status")).to eq("archived")

    post "/api/v1/admin/timekeeping_assignments/work_categories/#{install_cat_id}/archive",
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)

    # Operator cannot assign archived site to new assignment.
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { site_ids: [ north_site_id ], work_category_ids: [ inspect_cat_id ] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_archived")

    # Worker A's stale UI submission of archived site is rejected server-side.
    post "/api/v1/employee/schedule/selections",
      params: { site_id: north_site_id, work_category_id: install_cat_id, expected_assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_archived")

    # Worker A's existing evidence remains readable even after archival!
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["allowed_sites"]).to eq([])
    expect(response.parsed_body["allowed_work_categories"]).to eq([])
    expect(response.parsed_body["recorded_choices"].length).to eq(1)
    expect(response.parsed_body["recorded_choices"].first["id"]).to eq(evidence_id)
    expect(response.parsed_body["recorded_choices"].first["site_name"]).to eq("North Yard")
    expect(response.parsed_body["recorded_choices"].first["site_status"]).to eq("archived")
    expect(response.parsed_body["recorded_choices"].first["work_category_status"]).to eq("archived")

    # 8. Operator reassigns Worker A to South Depot + Inspection (version 2).
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: {
        schedule_id: day_schedule_id,
        review_group_id: group_a_id,
        site_ids: [ south_site_id ],
        primary_site_id: south_site_id,
        work_category_ids: [ inspect_cat_id ]
      }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("assignment", "version")).to eq(2)

    # Stale UI submission carrying old assignment version 1 is rejected with 409.
    post "/api/v1/employee/schedule/selections",
      params: { site_id: south_site_id, work_category_id: inspect_cat_id, expected_assignment_version: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("assignment_changed")
    expect(response.parsed_body["current_assignment_version"]).to eq(2)

    # Operator worker detail shows both versions in history and preserves the archived v1 evidence!
    get "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["assignment_history"].map { |a| [ a["version"], a["status"] ] }).to eq([ [ 2, "active" ], [ 1, "superseded" ] ])
    expect(response.parsed_body["work_choice_evidence"].map { |e| e["id"] }).to eq([ evidence_id ])
  end

  it "enforces role, switch-off, former-worker, and cross-tenant boundaries" do
    # Accountant without manage_client_administration delegation is denied.
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(accountant)
    expect(response).to have_http_status(:forbidden)

    # Real (non-demo) company is always switched off.
    CompanyAssignment.create!(user: manager, company: real_company)
    get "/api/v1/admin/timekeeping_assignments", headers: staff_headers(manager, real_company)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")

    # Cross-company catalog item cannot be assigned across tenants.
    other_site_id = nil
    TenantScope.with_company(other_demo_company.id) do
      other_site = TimekeepingSite.create!(company: other_demo_company, name: "Other Co Yard", created_by_user: org_admin)
      other_site_id = other_site.id
    end

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { site_ids: [ other_site_id ] },
      as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("site_not_found")

    # Role change (demoting manager to accountant) immediately revokes operator access.
    manager.update!(role: :accountant)
    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "Blocked Site" }, as: :json, headers: staff_headers(manager)
    expect(response).to have_http_status(:forbidden)

    # Former worker within former_access_until can still read historical evidence, but cannot submit new selections.
    TenantScope.with_company(demo_company.id) do
      link_a.update!(status: "former", former_access_until: 2.days.from_now)
    end
    get "/api/v1/employee/schedule", headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["can_select_work"]).to eq(false)

    post "/api/v1/employee/schedule/selections",
      params: { site_id: 1, work_category_id: 1 },
      as: :json, headers: worker_headers(worker_user_a, link_a)
    expect(response).to have_http_status(:not_found)
  end
end
