# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee HR checklist access", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_hr_staff") }
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_hr_manager") }
  let(:viewer) do
    create(:user, :with_client_assignment, company: company, role: "client",
      client_access_level: "viewer", clerk_id: "user_hr_viewer")
  end
  let(:worker) { create(:employee, company: company) }
  let(:activation) { ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil) }

  def headers(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def path(audience, employee = worker)
    "/api/v1/#{audience}/employees/#{employee.id}/hr_tasks"
  end

  def client_view!
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil, checks: { "staff_script" => "Passed" })
  end

  def seed(owner: nil)
    HrTaskWriter.seed!(employee: worker, task_key: "onboarding_paperwork", module_switch_id: activation.id,
      source_type: "employee_created", source_id: worker.id, source_version: owner ? 2 : nil, owner_party: owner)
  end

  def update_task(audience, user, task, **attributes)
    patch "#{path(audience)}/#{task.id}", headers: headers(user), as: :json, params: {
      status: "done", lock_version: task.lock_version, **attributes
    }
  end

  it "preserves the off state and retains staff history through off and on" do
    get path("admin"), headers: headers(staff)
    expect(response).to have_http_status(:no_content)
    task = seed
    ModuleSwitch.turn_off!(company, activation.key, actor: staff, expected_id: activation.id, reason: "Pause")

    get path("admin"), headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("turned_off_at" => be_present)
    expect(response.parsed_body.fetch("tasks")).to contain_exactly(include("id" => task.id, "writable" => false))
    expect { update_task("admin", staff, task, note: "Demo paperwork reviewed") }.not_to change(EmployeeHrTaskEvent, :count)
    expect(response).to have_http_status(:not_found)

    ModuleSwitch.turn_on!(company, activation.key, actor: staff, expected_id: activation.id)
    update_task("admin", staff, task, note: "Demo paperwork reviewed")
    expect(response).to have_http_status(:not_found)
    expect(task.reload).to be_open
  end

  it "rolls out staff first, then lets a manager complete only client-owned tasks" do
    own = seed
    other = seed(owner: "cornerstone")
    get path("client"), headers: headers(manager)
    expect(response).to have_http_status(:no_content)
    update_task("client", manager, own)
    expect(response).to have_http_status(:not_found)

    update_task("admin", staff, other, note: "Internal demo note")
    expect(response).to have_http_status(:ok)
    client_view!
    get path("client"), headers: headers(manager)
    expect(response).to have_http_status(:ok)
    rows = response.parsed_body.fetch("tasks").index_by { |row| row.fetch("id") }
    expect(rows.fetch(own.id)).to include("writable" => true)
    expect(rows.fetch(other.id)).to include("writable" => false, "status" => "done")
    expect(rows.fetch(other.id)).not_to have_key("note")
    update_task("client", manager, other)
    expect(response).to have_http_status(:forbidden)
    update_task("client", manager, own, status: "waived")
    expect(response).to have_http_status(:forbidden)
    update_task("client", manager, own)
    expect(response).to have_http_status(:ok)
    expect(own.reload).to have_attributes(status: "done", completed_by: manager)
  end

  it "allows a viewer to read and leaves the task untouched on writes" do
    task = seed
    client_view!
    get path("client"), headers: headers(viewer)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("tasks").sole).to include("writable" => false)
    update_task("client", viewer, task)
    expect(response).to have_http_status(:forbidden)
    expect(task.reload).to be_open
  end

  it "enforces a staff note and rejects stale completions" do
    task = seed
    update_task("admin", staff, task)
    expect(response).to have_http_status(:unprocessable_content)
    update_task("admin", staff, task, lock_version: 99, note: "Fixture note")
    expect(response).to have_http_status(:conflict)
    update_task("admin", staff, task, status: "waived", note: "Fixture note")
    expect(response).to have_http_status(:ok)
    expect(task.reload.events.order(:id).pluck(:status, :actor_id)).to eq([ [ "open", nil ], [ "waived", staff.id ] ])
  end

  it "denies wrong-company and wrong-employee IDs and employee-only logins" do
    task = seed
    client_view!
    other = create(:employee)
    get path("client", other), headers: headers(manager)
    expect(response).to have_http_status(:not_found)
    get path("client", other), headers: headers(manager, company_id: other.company_id)
    expect(response).to have_http_status(:forbidden)
    peer = create(:employee, company: company)
    patch "#{path("client", peer)}/#{task.id}", headers: headers(manager), as: :json,
      params: { status: "done", lock_version: 0 }
    expect(response).to have_http_status(:not_found)

    employee_user = create(:user, role: "employee", company: company, clerk_id: "user_hr_employee")
    get path("client"), headers: headers(employee_user)
    expect(response).to have_http_status(:forbidden)
  end

  it "serves status in view-as without offering or accepting writes" do
    task = seed
    client_view!
    post "/api/v1/auth/view_as", headers: headers(staff), as: :json,
      params: { target_type: "client", target_id: manager.id, reason: "Review the example worker checklist" }
    expect(response).to have_http_status(:created)
    view = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    get path("client"), headers: view
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("tasks").sole).to include("writable" => false)
    patch "#{path("client")}/#{task.id}", headers: view, as: :json, params: { status: "done", lock_version: 0 }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_read_only")
    expect(task.reload).to be_open
  end

  it "previews eligible catch-up employees and source counts without writing" do
    worker
    switch_path = "/api/v1/admin/companies/#{company.id}/module_switches"
    expect do
      get switch_path, headers: headers(staff), params: { catch_up_from: PayrollBusinessClock.today.iso8601 }
    end.not_to change(EmployeeHrTask, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("employees" => 1, "sources" => 1)
    get switch_path, headers: headers(staff), params: { catch_up_from: (PayrollBusinessClock.today - 61).iso8601 }
    expect(response).to have_http_status(:unprocessable_content)
  end
end
