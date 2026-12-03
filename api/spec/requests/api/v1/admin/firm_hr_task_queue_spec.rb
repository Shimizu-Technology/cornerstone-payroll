# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Firm-wide HR Task Queue (M5-09)", type: :request do
  let(:org) { create(:organization) }
  let(:company_a) { create(:company, organization: org, name: "Alpha Pacific Foods") }
  let(:company_b) { create(:company, organization: org, name: "Bravo Marine Supply") }
  let(:company_c) { create(:company, organization: org, name: "Coral Reef Hotels") }
  let(:foreign_org) { create(:organization) }
  let(:foreign_company) { create(:company, organization: foreign_org, name: "Delta Island Logistics") }
  let(:demo_company) { create_demo_company(organization: org, name: "Harbor Finch Demo", ein: "00-0000109") }
  let(:admin) { create(:user, company: company_a, organization: org, role: "org_admin", platform_owner: false, created_at: 1.year.ago) }
  let(:accountant) { create(:user, company: company_a, organization: org, role: "accountant", platform_owner: false, created_at: 1.year.ago) }
  let(:client_user) { create(:user, company: company_a, organization: org, role: "client", platform_owner: false) }
  let(:actor_ref) { { user: admin } }
  let(:today) { PayrollBusinessClock.today }

  before do
    ref = actor_ref
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(ref[:user].id) }
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user) { User.find(ref[:user].id) }
  end

  def enable_checklists!(target, actor: admin)
    fresh_actor = User.find(actor.id)
    if target.demo?
      ModuleSwitch.turn_on_for_demo!(target, "hr.checklists", actor: fresh_actor, expected_id: nil)
    else
      ModuleSwitch.turn_on!(target, "hr.checklists", actor: fresh_actor, expected_id: nil)
    end
  end

  def seed_hr_task!(company:, employee:, switch:, task_key: "onboarding_paperwork", owner_party: "client", due_on:, due_basis: "Fixture due date", source_version: nil, status: "open")
    task = HrTaskWriter.seed!(
      employee: employee,
      task_key: task_key,
      source_type: "employee_created",
      source_id: employee.id,
      source_version: source_version,
      module_switch_id: switch.id,
      owner_party: owner_party,
      due_on: due_on,
      due_basis: due_basis
    )
    if status != "open"
      HrTaskWriter.complete!(task: task, actor: admin, status: status, note: "Closed in fixture")
    end
    task.reload
  end

  def client_message!(target)
    author = create(:user, company: target, organization: target.organization, role: "client")
    thread = create(:client_portal_thread, company: target, created_by: author, subject: "Payroll question")
    create(:client_portal_message, company: target, client_portal_thread: thread, author: author)
    thread
  end

  it "runs under RLS context guard in raise mode" do
    expect(RlsContextGuard.mode).to eq("raise")
  end

  it "keeps existing inbox responses byte-for-byte identical and the HR queue empty when every company's switch is off" do
    client_message!(company_a)
    create(:client_document, company: company_a, uploaded_by: client_user)

    get "/api/v1/admin/client_inbox", params: { status: "waiting" }
    expect(response).to have_http_status(:ok)
    baseline_inbox_body = response.body

    get "/api/v1/admin/client_inbox/counts"
    expect(response).to have_http_status(:ok)
    baseline_counts_body = response.body
    expect(response.parsed_body.fetch("data").keys).not_to include(
      "hr_tasks_overdue", "hr_tasks_due_this_week", "hr_tasks_waiting_on_client"
    )

    get "/api/v1/companies"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("companies").first).not_to have_key("hr_checklists_enabled")

    # Turn on, seed open due tasks, then turn off again: retained tasks must stay invisible
    # and existing inbox responses must remain byte-for-byte identical.
    switch = enable_checklists!(company_a)
    emp = create(:employee, company: company_a, first_name: "Elena", last_name: "Santos")
    seed_hr_task!(company: company_a, employee: emp, switch: switch, due_on: today - 1.day, owner_party: "client")
    ModuleSwitch.turn_off!(company_a, "hr.checklists", actor: admin, expected_id: switch.id, reason: "Keep off before rollout")

    get "/api/v1/admin/client_inbox", params: { status: "waiting" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(baseline_inbox_body)

    get "/api/v1/admin/client_inbox/counts"
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(baseline_counts_body)

    get "/api/v1/admin/client_inbox", params: { kind: "hr_task", status: "all" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to eq([])

    get "/api/v1/admin/client_inbox/hr_tasks"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq(
      "data" => [],
      "groups" => [],
      "counts" => { "overdue" => 0, "due_this_week" => 0, "waiting_on_client" => 0 },
      "meta" => { "next_cursor" => nil, "per_page" => 25, "as_of" => today.iso8601 }
    )
  end

  it "scopes the mixed-client queue strictly to live, non-demo, accessible companies with hr.checklists on" do
    # Company A: live + accessible + switch on -> INCLUDED
    # Company B: live + accessible + switch off (even with retained open task) -> EXCLUDED
    # Company C: live + switch on + no assignment for accountant -> EXCLUDED
    # Foreign company: live + switch on + other organization -> EXCLUDED
    # Demo company: demo + accessible + switch on -> EXCLUDED
    # Sandbox company: ready sandbox + accessible -> EXCLUDED
    sandbox = create(:company, organization: org, name: "Alpha Sandbox",
      payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: company_a, migration_rehearsal_status: "ready",
      test_workspace_expires_at: 7.days.from_now)

    create(:company_assignment, user: accountant, company: company_a)
    create(:company_assignment, user: accountant, company: company_b)
    create(:company_assignment, user: accountant, company: demo_company)
    create(:company_assignment, user: accountant, company: sandbox, workspace_access_level: "operator")

    switch_a = enable_checklists!(company_a)
    switch_b = enable_checklists!(company_b)
    switch_c = enable_checklists!(company_c)
    foreign_admin = create(:user, company: foreign_company, organization: foreign_org, role: "org_admin")
    switch_foreign = enable_checklists!(foreign_company, actor: foreign_admin)
    switch_demo = enable_checklists!(demo_company)

    emp_a = create(:employee, company: company_a, first_name: "Elena", last_name: "Santos")
    emp_b = create(:employee, company: company_b, first_name: "Marco", last_name: "Cruz")
    emp_c = create(:employee, company: company_c, first_name: "Lina", last_name: "Reyes")
    emp_foreign = create(:employee, company: foreign_company, first_name: "Owen", last_name: "Flores")
    emp_demo = create(:employee, company: demo_company, first_name: "Nora", last_name: "Diaz")

    task_a = seed_hr_task!(company: company_a, employee: emp_a, switch: switch_a, due_on: today - 1.day, owner_party: "client")
    seed_hr_task!(company: company_b, employee: emp_b, switch: switch_b, due_on: today - 1.day, owner_party: "client")
    ModuleSwitch.turn_off!(company_b, "hr.checklists", actor: admin, expected_id: switch_b.id, reason: "Paused")
    seed_hr_task!(company: company_c, employee: emp_c, switch: switch_c, due_on: today - 1.day, owner_party: "client")
    seed_hr_task!(company: foreign_company, employee: emp_foreign, switch: switch_foreign, due_on: today - 1.day, owner_party: "client")
    seed_hr_task!(company: demo_company, employee: emp_demo, switch: switch_demo, due_on: today - 1.day, owner_party: "client")

    actor_ref[:user] = accountant

    get "/api/v1/admin/client_inbox/hr_tasks"
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    body = response.parsed_body
    expect(body.fetch("data").map { |row| row.fetch("id") }).to eq([ task_a.id ])
    expect(body.fetch("groups").map { |group| group.fetch("company_id") }).to eq([ company_a.id ])
    expect(body.fetch("counts")).to eq("overdue" => 1, "due_this_week" => 0, "waiting_on_client" => 1)

    # Explicitly filtering by excluded companies yields empty results.
    [ company_b, company_c, foreign_company, demo_company, sandbox ].each do |excluded|
      get "/api/v1/admin/client_inbox/hr_tasks", params: { company_id: excluded.id }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to eq([])
      expect(response.parsed_body.fetch("counts")).to eq("overdue" => 0, "due_this_week" => 0, "waiting_on_client" => 0)
    end

    # Same isolation in Client Inbox item kind and counts.
    get "/api/v1/admin/client_inbox", params: { kind: "hr_task", status: "waiting" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").map { |row| row.fetch("id") }).to eq([ task_a.id ])
    expect(response.parsed_body.fetch("data").sole).to include(
      "kind" => "hr_task",
      "company_id" => company_a.id,
      "employee_id" => emp_a.id,
      "employee_name" => "Elena Santos",
      "owner_party" => "client",
      "due_bucket" => "overdue",
      "state_label" => "Overdue · Waiting on client"
    )

    get "/api/v1/admin/client_inbox/counts"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to include(
      "waiting_count" => 1,
      "hr_tasks_overdue" => 1,
      "hr_tasks_due_this_week" => 0,
      "hr_tasks_waiting_on_client" => 1
    )

    # Companies index exposes hr_checklists_enabled only on live, non-demo, switched-on companies.
    get "/api/v1/companies"
    expect(response).to have_http_status(:ok)
    by_id = response.parsed_body.fetch("companies").index_by { |c| c.fetch("id") }
    expect(by_id.fetch(company_a.id)["hr_checklists_enabled"]).to be(true)
    expect(by_id.fetch(company_b.id)).not_to have_key("hr_checklists_enabled")
    expect(by_id.fetch(demo_company.id)).not_to have_key("hr_checklists_enabled")
    expect(by_id.fetch(sandbox.id)).not_to have_key("hr_checklists_enabled")
  end

  it "groups by client, computes separate overdue/due-this-week/waiting-on-client counts, excludes future/undated/closed tasks, and filters by owner and due bucket" do
    switch_a = enable_checklists!(company_a)
    switch_b = enable_checklists!(company_b)
    i9_switch_a = ModuleSwitch.turn_on!(company_a, "hr.i9_dates", actor: admin, expected_id: nil)

    emp_a1 = create(:employee, company: company_a, first_name: "Elena", last_name: "Santos")
    emp_a2 = create(:employee, company: company_a, first_name: "David", last_name: "Borja")
    emp_b1 = create(:employee, company: company_b, first_name: "Tessa", last_name: "Ada")

    overdue_client = seed_hr_task!(company: company_a, employee: emp_a1, switch: switch_a,
      task_key: "onboarding_paperwork", owner_party: "client", due_on: today - 2.days)
    due_today_staff = seed_hr_task!(company: company_a, employee: emp_a2, switch: switch_a,
      task_key: "client_portal_access", owner_party: "cornerstone", due_on: today)
    due_end_of_week_employee = seed_hr_task!(company: company_b, employee: emp_b1, switch: switch_b,
      task_key: "onboarding_paperwork", owner_party: "employee", due_on: today + 6.days)
    due_week_client_b = seed_hr_task!(company: company_b, employee: emp_b1, switch: switch_b,
      task_key: "personal_contact_on_file", owner_party: "client", due_on: today + 2.days)

    # Excluded tasks: future (today + 7), undated (nil), done, waived, and closed child switch.
    seed_hr_task!(company: company_a, employee: emp_a1, switch: switch_a,
      task_key: "property_return", owner_party: "client", due_on: today + 7.days)
    seed_hr_task!(company: company_a, employee: emp_a2, switch: switch_a,
      task_key: "property_return", owner_party: "client", due_on: nil)
    seed_hr_task!(company: company_a, employee: emp_a1, switch: switch_a,
      task_key: "personal_contact_on_file", owner_party: "client", due_on: today - 1.day, status: "done")
    seed_hr_task!(company: company_b, employee: emp_b1, switch: switch_b,
      task_key: "property_return", owner_party: "cornerstone", due_on: today - 1.day, status: "waived")
    seed_hr_task!(company: company_a, employee: emp_a1, switch: i9_switch_a,
      task_key: "i9_section_2", owner_party: "client", due_on: today - 1.day)
    ModuleSwitch.turn_off!(company_a, "hr.i9_dates", actor: admin, expected_id: i9_switch_a.id, reason: "Pause I-9")

    get "/api/v1/admin/client_inbox/hr_tasks"
    expect(response).to have_http_status(:ok)
    body = response.parsed_body

    expect(body.fetch("counts")).to eq(
      "overdue" => 1,
      "due_this_week" => 3,
      "waiting_on_client" => 2
    )
    expect(body.fetch("groups").map { |g| g.fetch("company_name") }).to eq([
      "Alpha Pacific Foods",
      "Bravo Marine Supply"
    ])
    alpha_group, bravo_group = body.fetch("groups")
    expect(alpha_group).to include("overdue_count" => 1, "due_this_week_count" => 1, "waiting_on_client_count" => 1)
    expect(alpha_group.fetch("tasks").map { |t| t.fetch("id") }).to eq([ overdue_client.id, due_today_staff.id ])
    expect(bravo_group).to include("overdue_count" => 0, "due_this_week_count" => 2, "waiting_on_client_count" => 1)
    expect(bravo_group.fetch("tasks").map { |t| t.fetch("id") }).to eq([ due_week_client_b.id, due_end_of_week_employee.id ])

    # Filter by owner_party
    get "/api/v1/admin/client_inbox/hr_tasks", params: { owner_party: "client" }
    expect(response.parsed_body.fetch("data").map { |t| t.fetch("id") }).to eq([ overdue_client.id, due_week_client_b.id ])

    get "/api/v1/admin/client_inbox/hr_tasks", params: { owner_party: "cornerstone" }
    expect(response.parsed_body.fetch("data").map { |t| t.fetch("id") }).to eq([ due_today_staff.id ])

    get "/api/v1/admin/client_inbox/hr_tasks", params: { owner_party: "employee" }
    expect(response.parsed_body.fetch("data").map { |t| t.fetch("id") }).to eq([ due_end_of_week_employee.id ])

    # Filter by due bucket
    get "/api/v1/admin/client_inbox/hr_tasks", params: { due: "overdue" }
    expect(response.parsed_body.fetch("data").map { |t| t.fetch("id") }).to eq([ overdue_client.id ])

    get "/api/v1/admin/client_inbox/hr_tasks", params: { due: "due_this_week" }
    expect(response.parsed_body.fetch("data").map { |t| t.fetch("id") }).to eq([
      due_today_staff.id, due_week_client_b.id, due_end_of_week_employee.id
    ])

    # Owner party filter also works on Client Inbox hr_task kind
    get "/api/v1/admin/client_inbox", params: { kind: "hr_task", owner_party: "client", status: "waiting" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").map { |r| r.fetch("id") }).to contain_exactly(overdue_client.id, due_week_client_b.id)

    # Invalid parameters rejected with 422
    get "/api/v1/admin/client_inbox/hr_tasks", params: { owner_party: "invalid" }
    expect(response).to have_http_status(:unprocessable_entity)
    get "/api/v1/admin/client_inbox/hr_tasks", params: { due: "next_month" }
    expect(response).to have_http_status(:unprocessable_entity)
    get "/api/v1/admin/client_inbox", params: { kind: "hr_task", owner_party: "invalid" }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "paginates across clients with a signed snapshot seek cursor and rejects tampered or filter-mismatched cursors" do
    switch_a = enable_checklists!(company_a)
    switch_b = enable_checklists!(company_b)

    emp_a1 = create(:employee, company: company_a, first_name: "Ana", last_name: "Cruz")
    emp_a2 = create(:employee, company: company_a, first_name: "Ben", last_name: "Cruz")
    emp_a3 = create(:employee, company: company_a, first_name: "Cara", last_name: "Cruz")
    emp_b1 = create(:employee, company: company_b, first_name: "Dan", last_name: "Reyes")
    emp_b2 = create(:employee, company: company_b, first_name: "Eva", last_name: "Reyes")

    expected_order = [
      seed_hr_task!(company: company_a, employee: emp_a1, switch: switch_a, due_on: today - 3.days),
      seed_hr_task!(company: company_a, employee: emp_a2, switch: switch_a, due_on: today - 1.day),
      seed_hr_task!(company: company_a, employee: emp_a3, switch: switch_a, due_on: today + 1.day),
      seed_hr_task!(company: company_b, employee: emp_b1, switch: switch_b, due_on: today - 2.days),
      seed_hr_task!(company: company_b, employee: emp_b2, switch: switch_b, due_on: today + 2.days)
    ].map(&:id)

    get "/api/v1/admin/client_inbox/hr_tasks", params: { per_page: 2 }
    expect(response).to have_http_status(:ok)
    page1 = response.parsed_body
    expect(page1.fetch("data").map { |r| r.fetch("id") }).to eq(expected_order[0, 2])
    cursor1 = page1.dig("meta", "next_cursor")
    expect(cursor1).to be_present

    # A task created after the snapshot must not disrupt the current traversal.
    emp_a_new = create(:employee, company: company_a, first_name: "New", last_name: "Hire")
    late_task = seed_hr_task!(company: company_a, employee: emp_a_new, switch: switch_a, due_on: today - 5.days)
    late_task.update_columns(created_at: 2.seconds.from_now)

    get "/api/v1/admin/client_inbox/hr_tasks", params: { per_page: 2, cursor: cursor1 }
    expect(response).to have_http_status(:ok)
    page2 = response.parsed_body
    expect(page2.fetch("data").map { |r| r.fetch("id") }).to eq(expected_order[2, 2])
    cursor2 = page2.dig("meta", "next_cursor")
    expect(cursor2).to be_present

    get "/api/v1/admin/client_inbox/hr_tasks", params: { per_page: 2, cursor: cursor2 }
    expect(response).to have_http_status(:ok)
    page3 = response.parsed_body
    expect(page3.fetch("data").map { |r| r.fetch("id") }).to eq(expected_order[4, 1])
    expect(page3.dig("meta", "next_cursor")).to be_nil

    # Reusing a cursor with changed filters or tampered token fails with 422.
    get "/api/v1/admin/client_inbox/hr_tasks", params: { cursor: cursor1, owner_party: "client" }
    expect(response).to have_http_status(:unprocessable_entity)
    get "/api/v1/admin/client_inbox/hr_tasks", params: { cursor: "not-a-valid-cursor" }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "enforces staff-only authorization, blocks cross-organization headers, and ignores selected-company headers" do
    switch_a = enable_checklists!(company_a)
    emp = create(:employee, company: company_a, first_name: "Elena", last_name: "Santos")
    task = seed_hr_task!(company: company_a, employee: emp, switch: switch_a, due_on: today)

    # Client users are forbidden.
    actor_ref[:user] = client_user
    get "/api/v1/admin/client_inbox/hr_tasks"
    expect(response).to have_http_status(:forbidden)

    # Cross-organization header is forbidden, even for super_admin.
    actor_ref[:user] = admin
    get "/api/v1/admin/client_inbox/hr_tasks", headers: { "X-Organization-Id" => foreign_org.id.to_s }
    expect(response).to have_http_status(:forbidden)

    admin.update!(role: "super_admin")
    get "/api/v1/admin/client_inbox/hr_tasks", headers: { "X-Organization-Id" => foreign_org.id.to_s }
    expect(response).to have_http_status(:forbidden)

    # Stale or inactive X-Company-Id header does not break cross-client access.
    company_b.update!(active: false)
    get "/api/v1/admin/client_inbox/hr_tasks", headers: { "X-Company-Id" => company_b.id.to_s }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").map { |r| r.fetch("id") }).to eq([ task.id ])
  end
end
