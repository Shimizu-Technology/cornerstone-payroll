# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee HR compliance tracking", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_compliance_staff") }
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_compliance_manager") }
  let(:viewer) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer", clerk_id: "user_compliance_viewer") }
  let(:portal_employee) { create(:user, company: company, role: "portal_employee", clerk_id: "user_compliance_employee") }
  let(:hire_day) { Date.new(2025, 12, 31) }
  let(:worker) { create(:employee, company: company, hire_date: hire_day) }
  let(:parent) { activate("hr.checklists") }
  let(:i9_switch) { activate("hr.i9_dates") }
  let(:csed_switch) { activate("hr.new_hire_report", "submitter" => "Client") }

  def activate(key, checks = {})
    parent unless key == "hr.checklists"
    ModuleSwitch.turn_on!(company, key, actor: staff, expected_id: nil, checks: checks)
  end

  def client_view!
    activate("hr.checklists.client_view", "staff_script" => "Walkthrough complete")
  end

  def seed(employee = worker, source: nil, switches: [ i9_switch, csed_switch ])
    ids = switches.to_h { |activation| [ activation.key, activation.id ] }
    HrTaskSources.seed(company.id, parent.id, source ? "status_event" : "employee_created", source&.id || employee.id, ids)
  end

  def headers(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def path(audience, employee = worker)
    "/api/v1/#{audience}/employees/#{employee.id}/hr_tasks"
  end

  def task(key, employee: worker, event: nil)
    EmployeeHrTask.find_by!(employee: employee, task_key: key, source_type: event ? "status_event" : "employee_created", source_id: event&.id || employee.id)
  end

  def save(task, user: staff, audience: "admin", employee: task.employee, extra_headers: {}, **attributes)
    patch "#{path(audience, employee)}/#{task.id}", headers: headers(user).merge(extra_headers), as: :json,
      params: { lock_version: task.reload.lock_version, status: "done", compliance: attributes }
  end

  def lifecycle_event(kind, from:, to:, on:)
    EmployeeStatusEvent.create!(company: company, employee: worker, event_type: kind, source: "operator",
      previous_status: from, resulting_status: to, effective_date: on)
  end

  def hire_dates
    { first_work_day: "2026-01-02", first_compensated_on: "2025-12-31" }
  end

  def submission_data
    hire_dates.merge(action: "submit", channel: "mail", submitted_on: "2026-01-05",
      submitted_by_name: "Sample Reporter", reference: "Sample postmark evidence")
  end

  around { |example| travel_to(Time.utc(2026, 11, 1, 3)) { example.run } }

  before do
    # Load all switches before the employee to meet the timestamp cutoff.
    i9_switch
    csed_switch
  end

  it "records paper dates and a short-employment internal target with the proper owners" do
    seed
    client_view!
    first = task("i9_section_1")
    second = task("i9_section_2")
    expect(first.owner_party).to eq("employee")
    expect(second.owner_party).to eq("client")

    save(first, user: manager, audience: "client", completed_on: "2025-12-31", completed_by_name: "Sample Worker")
    expect(response).to have_http_status(:forbidden)
    save(first, completed_on: "2025-12-31", completed_by_name: "Sample Worker")
    expect(response).to have_http_status(:ok)

    save(second, user: manager, audience: "client", first_work_day: "2025-12-31", expected_short_employment: true,
      completed_on: "2025-12-31", completed_by_name: "Sample Reviewer", paper_location: "HR cabinet",
      reverification_due_on: "2026-06-01")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("compliance")).to include("target_on" => "2025-12-31")
    expect(EmployeeI9Record.find_by!(employee: worker)).to have_attributes(section1_completed_by_name: "Sample Worker",
      section2_completed_by_name: "Sample Reviewer", expected_short_employment: true)
    expect(task("i9_reverification").due_on).to eq(Date.new(2026, 6, 1))
    save(task("i9_reverification"), reverified_on: "2026-05-31")
    expect(response).to have_http_status(:ok)
    expect(task("i9_reverification")).to have_attributes(status: "done")

    get path("client"), headers: headers(manager)
    first_row = response.parsed_body.fetch("tasks").find { |row| row["id"] == first.id }
    expect(first_row).to include("status" => "done", "writable" => false)
    expect(first_row).not_to have_key("compliance")
  end

  it "uses calendar-day targets, links each rehire and retains the original form across covered spans" do
    seed
    second = task("i9_section_2")
    save(second, first_work_day: "2025-12-29")
    expect(response.parsed_body.fetch("compliance")).to include("target_on" => "2026-01-01")
    save(second, first_work_day: "2026-01-03")
    expect(response.parsed_body.fetch("compliance")).to include("target_on" => "2026-01-06")
    expect(EmployeeHrTask.where(task_key: "i9_reverification")).not_to exist

    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 3, 1))
    rehire = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2026, 5, 1))
    seed(worker, source: rehire)
    save(task("i9_section_2", event: rehire), form_choice: "supplement_b", first_work_day: "2026-05-01",
      completed_on: "2026-05-01")
    expect(response).to have_http_status(:ok)
    expect(task("i9_section_1", event: rehire)).to have_attributes(status: "not_applicable")
    expect(EmployeeI9Record.find_by!(employment_event_id: rehire.id).prior_i9_record).to eq(EmployeeI9Record.find_by!(employment_event_id: nil))
    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2029, 6, 1))
    expect(EmployeeI9Record.find_by!(employment_event_id: nil).retain_until).to eq(Date.new(2030, 6, 1))

    later = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2029, 9, 1))
    seed(worker, source: later)
    save(task("i9_section_2", event: later), form_choice: "new_form", first_work_day: "2029-09-01")
    expect(response).to have_http_status(:ok)
    expect(EmployeeI9Record.find_by!(employment_event_id: later.id).retain_until).to eq(Date.new(2032, 9, 1))
    expect(task("i9_section_1", event: later)).to be_open
  end

  it "uses the earlier day, files only selected employees and keeps rejected and replacement evidence" do
    seed
    client_view!
    other_task, excluded = 2.times.map do
      employee = create(:employee, company: company)
      seed(employee)
      task("csed_new_hire_report", employee: employee).tap do |record|
        save(record, action: "dates", **hire_dates)
        expect(response).to have_http_status(:ok)
      end
    end
    report = task("csed_new_hire_report")
    save(report, action: "dates", **hire_dates)
    expect(response.parsed_body).to include("due_on" => "2026-01-20", "compliance" => include("hire_on" => "2025-12-31"))

    get path("client"), headers: headers(manager), params: { report_roster_for: report.id }
    expect(response.parsed_body.fetch("roster").pluck("id")).to match_array([ other_task.id, excluded.id ])
    save(report, user: manager, audience: "client", **submission_data,
      additional_tasks: [ { id: other_task.id, lock_version: other_task.reload.lock_version } ])
    expect(response).to have_http_status(:ok)
    first = NewHireReportSubmission.sole
    expect(first).to have_attributes(channel: "mail", submitted_on: Date.new(2026, 1, 5), recorded_by: manager)
    expect(NewHireReportSubmissionItem.where(new_hire_report_submission: first).pluck(:employee_hr_task_id)).to match_array([ report.id, other_task.id ])
    expect([ report.reload.status, other_task.reload.status, excluded.reload.status ]).to eq(%w[done done open])

    save(report, action: "outcome", result: "rejected")
    expect(response).to have_http_status(:ok)
    expect(report.reload).to be_open
    expect(report.events.order(:id).pluck(:status)).to eq(%w[open done open])
    save(report, **submission_data.merge(channel: "fax", submitted_on: "2026-01-06", reference: "Sample fax confirmation"))
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("compliance", "attempts").pluck("result")).to eq(%w[submitted rejected])
    expect(other_task.reload).to have_attributes(status: "done")
  end

  it "requires a genuine return from separation and a staff decision on a short separation" do
    seed
    inactive = lifecycle_event("reactivated", from: "inactive", to: "active", on: Date.new(2026, 1, 10))
    seed(worker, source: inactive)
    expect(EmployeeHrTask.where(source_type: "status_event")).not_to exist

    missing_history = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2026, 2, 1))
    seed(worker, source: missing_history)
    expect(EmployeeHrTask.where(source_type: "status_event", task_key: "csed_new_hire_report")).not_to exist

    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 2, 15))
    rehire = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2026, 3, 1))
    seed(worker, source: rehire)
    report = task("csed_new_hire_report", event: rehire)
    data = submission_data.merge(first_work_day: "2026-03-01", first_compensated_on: "2026-03-01", submitted_on: "2026-03-03")
    expect { save(report, **data) }.not_to change(NewHireReportSubmissionItem, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    save(report, action: "not_reportable", reason: "Sample agency determination")
    expect(response).to have_http_status(:ok)
    expect(report.reload).to have_attributes(status: "not_applicable", note: "Sample agency determination")
  end

  it "tracks a covered rehire separately and gives the configured Cornerstone owner write access" do
    seed
    ModuleSwitch.turn_off!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, reason: "Update submitter")
    later_switch = ModuleSwitch.turn_on!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id,
      checks: { "submitter" => "Cornerstone" })
    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 1, 1))
    rehire = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2026, 3, 3))
    seed(worker, source: rehire, switches: [ later_switch ])
    client_view!
    report = task("csed_new_hire_report", event: rehire)
    details = submission_data.merge(channel: "electronic", first_work_day: "2026-03-03",
      first_compensated_on: "2026-03-03", submitted_on: "2026-03-05")
    save(report, user: manager, audience: "client", **details)
    expect(response).to have_http_status(:forbidden)
    get path("client"), headers: headers(manager)
    row = response.parsed_body.fetch("tasks").find { |entry| entry["id"] == report.id }
    expect(row).to include("owner_party" => "cornerstone", "writable" => false)
    expect(row).not_to have_key("compliance")
    save(report, **details)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("compliance")).to include("days_separated" => 60)
    expect(NewHireReportSubmissionItem.sole.employment_event_id).to eq(rehire.id)
    expect(task("csed_new_hire_report")).to be_open
  end

  it "rejects SSNs and forged roster selections without persisting a partial submission" do
    seed
    report = task("csed_new_hire_report")
    expect { save(report, **submission_data.merge(reference: "000-00-0000")) }.not_to change(NewHireReportSubmissionItem, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).not_to include("000-00-0000")
    expect { save(report, **submission_data, additional_tasks: [ { id: 99_999_999, lock_version: 0 } ]) }
      .not_to change(NewHireReportSubmissionItem, :count)
    expect(response).to have_http_status(:conflict)
    expect(report.reload).to be_open
    expect(NewHireReportSubmission.count).to eq(0)
  end

  it "blocks viewers, employees, view-as writes, and wrong-company requests" do
    seed
    client_view!
    report = task("csed_new_hire_report")

    get path("client"), headers: headers(viewer)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("tasks").find { |row| row["id"] == report.id }).to include("writable" => false)
    get path("client"), headers: headers(viewer), params: { report_roster_for: report.id }
    expect(response).to have_http_status(:forbidden)
    save(report, audience: "client", user: viewer, **submission_data)
    expect(response).to have_http_status(:forbidden)

    %w[admin client].each do |audience|
      get path(audience), headers: headers(portal_employee)
      expect(response).to have_http_status(:forbidden)
      save(report, audience: audience, user: portal_employee, **submission_data)
      expect(response).to have_http_status(:forbidden)
    end

    other = create(:employee)
    get path("client", other), headers: headers(manager)
    expect(response).to have_http_status(:not_found)
    save(report, audience: "client", user: manager, employee: other, **submission_data)
    expect(response).to have_http_status(:not_found)

    post "/api/v1/auth/view_as", headers: headers(staff), as: :json,
      params: { target_type: "client", target_id: manager.id, reason: "Review sample onboarding" }
    token = response.parsed_body.fetch("token")
    view = { ViewAsGrant::HEADER => token }
    get path("client"), headers: headers(staff).merge(view)
    expect(response.parsed_body.fetch("tasks").find { |row| row["id"] == report.id }).to include("writable" => false)
    save(report, audience: "client", extra_headers: view, **submission_data)
    expect(response).to have_http_status(:forbidden)
    expect(NewHireReportSubmission.count).to eq(0)
  end

  it "keeps evidence read-only for staff and removes family rows from the client when switched off" do
    seed
    client_view!
    report = task("csed_new_hire_report")
    save(report, **submission_data)
    expect(response).to have_http_status(:ok)
    ModuleSwitch.turn_off!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, reason: "Pause tracking")
    ModuleSwitch.turn_off!(company, i9_switch.key, actor: staff, expected_id: i9_switch.id, reason: "Pause tracking")

    get path("admin"), headers: headers(staff)
    expect(response.parsed_body.fetch("tasks")).to include(include("id" => report.id, "writable" => false,
      "activation_ended_on" => be_present, "compliance" => include("attempts" => [ include("channel" => "mail") ])))
    get path("client"), headers: headers(manager)
    expect(response.parsed_body.fetch("tasks").pluck("task_key")).to eq([ "onboarding_paperwork" ])
    get path("admin"), headers: headers(staff), params: { report_roster_for: report.id }
    expect(response).to have_http_status(:not_found)
    expect { save(report, action: "outcome", result: "rejected") }.not_to change { NewHireReportSubmissionItem.sole.result }
    expect(response).to have_http_status(:not_found)
    expect { save(task("i9_section_2"), first_work_day: "2026-01-02") }.not_to change { EmployeeI9Record.sole.first_work_day }
    expect(response).to have_http_status(:not_found)
  end
end
