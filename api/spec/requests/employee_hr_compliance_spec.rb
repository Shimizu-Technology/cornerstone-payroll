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

  def deliver_lifecycle_job(event)
    family_ids = { i9_switch.key => i9_switch.id, csed_switch.key => csed_switch.id }
    SeedHrTasksJob.perform_now(company.id, parent.id, "status_event", event.id, family_ids)
  end

  def hire_dates
    { first_work_day: "2026-01-02", first_compensated_on: "2025-12-31" }
  end

  def submission_data
    hire_dates.merge(action: "submit", channel: "mail", submitted_on: "2026-01-05",
      submitted_by_name: "Sample Reporter", reference: "Sample postmark evidence")
  end

  around do |example|
    travel_to(Time.utc(2026, 1, 2, 3))
    example.run
  ensure
    travel_back
  end

  before do
    i9_switch
    csed_switch
    worker
    travel_to(Time.utc(2026, 11, 1, 3))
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
    expect(response.parsed_body.fetch("compliance")).to include("target_on" => "2025-12-31",
      "keep_while_employed" => true, "retain_until" => nil)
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
    [ "/api/v1/admin/client_inbox", "/api/v1/admin/client_inbox/hr_tasks" ].each do |url|
      get url, headers: headers(staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(include(
        "id" => second.id, "due_on" => "2026-01-01", "due_basis" => PaperI9Tracking::TAG,
        "due_date_label" => "Section 2 internal target"
      ))
    end
    save(second, first_work_day: "2026-01-03", completed_on: "2026-01-06", completed_by_name: "Sample Reviewer")
    expect(response.parsed_body.fetch("compliance")).to include("target_on" => "2026-01-06")
    expect(EmployeeHrTask.where(task_key: "i9_reverification")).not_to exist

    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 3, 1))
    rehire = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2026, 5, 1))
    seed(worker, source: rehire)
    save(task("i9_section_2", event: rehire), form_choice: "supplement_b", first_work_day: "2026-05-01",
      completed_on: "2026-05-01")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("compliance")).to include("keep_while_employed" => true, "retain_until" => nil)
    expect(task("i9_section_1", event: rehire)).to have_attributes(status: "not_applicable")
    original = EmployeeI9Record.find_by!(employment_event_id: nil)
    supplement = EmployeeI9Record.find_by!(employment_event_id: rehire.id)
    expect(supplement.prior_i9_record).to eq(original)
    expect(original.retain_until).to be_nil

    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 6, 1))
    expect([ original.retain_until, supplement.retain_until ]).to all(eq(Date.new(2029, 1, 6)))
    travel_to(Time.utc(2027, 5, 1))
    later = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2027, 5, 1))
    seed(worker, source: later)
    save(task("i9_section_2", event: later), form_choice: "supplement_b", first_work_day: "2027-05-01",
      completed_on: "2027-05-01")
    expect(response).to have_http_status(:ok)
    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2029, 6, 1))
    expect(original.retain_until).to be_nil
    travel_to(Time.utc(2029, 6, 2))
    expect([ original.retain_until, supplement.retain_until ]).to all(eq(Date.new(2030, 6, 1)))
  end

  it "uses the entered hire date on a terminated form with no Supplement B" do
    seed
    save(task("i9_section_2"), first_work_day: "2026-01-03", completed_on: "2026-01-06",
      completed_by_name: "Sample Reviewer")
    expect(response).to have_http_status(:ok)
    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 3, 1))
    expect(EmployeeI9Record.sole.retain_until).to eq(Date.new(2029, 1, 3))
  end

  it "keeps the original I-9 and calculates its retention when an employee is terminated" do
    seed
    original = EmployeeI9Record.find_by!(employee: worker, employment_event_id: nil)
    expect(original.retention_details).to eq(keep_while_employed: true, retain_until: nil)

    termination = EmployeeStatusTransitionService.terminate!(employee: worker, actor: staff,
      attributes: { effective_date: "2026-10-01" })
    expect do
      # An already queued job can still carry both family switches.
      deliver_lifecycle_job(termination)
      HrComplianceTasks.seed(worker, "status_event", termination, { i9_switch.key => i9_switch.id, csed_switch.key => csed_switch.id })
    end.not_to change(EmployeeI9Record, :count)

    expect(EmployeeHrTask.where(employee: worker, source_type: "status_event", source_id: termination.id,
      task_key: HrComplianceTasks::TASK_KEYS)).to be_empty
    expect(original.reload.retention_details).to eq(keep_while_employed: false, retain_until: hire_day.advance(years: 3))
  end

  it "creates exactly one compliance path for a real rehire and ignores a legacy termination card" do
    seed
    save(task("i9_section_2"), first_work_day: hire_day.iso8601, completed_on: hire_day.iso8601,
      completed_by_name: "Sample Paper Reviewer")
    expect(response).to have_http_status(:ok)
    original = EmployeeI9Record.find_by!(employee: worker, employment_event_id: nil)
    termination = EmployeeStatusTransitionService.terminate!(employee: worker, actor: staff,
      attributes: { effective_date: "2026-03-01" })
    deliver_lifecycle_job(termination)
    legacy_record = EmployeeI9Record.create!(company: company, employee: worker, employment_event: termination,
      employment_span_start: termination.effective_date, first_work_day: termination.effective_date,
      form_choice: "supplement_b", prior_i9_record: original, supplement_b_completed_on: termination.effective_date)
    legacy_task = HrTaskWriter.seed!(employee: worker, task_key: "i9_section_2", module_switch_id: i9_switch.id,
      source_type: "status_event", source_id: termination.id)

    get path("admin"), headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("tasks").pluck("id")).not_to include(legacy_task.id)
    expect(original.reload.retention_details).to eq(keep_while_employed: false, retain_until: hire_day.advance(years: 3))
    save(legacy_task, first_work_day: "2026-03-02", form_choice: "supplement_b", completed_on: "2026-03-02")
    expect(response).to have_http_status(:not_found)
    expect(legacy_record.reload.supplement_b_completed_on).to eq(termination.effective_date)

    rehire = EmployeeStatusTransitionService.reactivate!(employee: worker, actor: staff,
      attributes: { effective_date: "2026-09-01" })
    2.times { deliver_lifecycle_job(rehire) }
    expect(EmployeeI9Record.where(employee: worker).where.not(id: legacy_record.id).pluck(:employment_event_id))
      .to contain_exactly(nil, rehire.id)
    expect(EmployeeHrTask.where(employee: worker, source_type: "status_event", source_id: rehire.id,
      task_key: HrComplianceTasks::TASK_KEYS).pluck(:task_key)).to contain_exactly("i9_section_1", "i9_section_2", "csed_new_hire_report")

    save(task("i9_section_2", event: rehire), first_work_day: "2026-09-01", form_choice: "supplement_b", completed_on: "2026-09-01")
    expect(response).to have_http_status(:ok)
    expect(EmployeeI9Record.find_by!(employment_event_id: rehire.id)).to have_attributes(prior_i9_record: original,
      supplement_b_completed_on: Date.new(2026, 9, 1))
  end

  it "requires prior Section 2 completion and limits Supplement B to three years from it" do
    seed
    lifecycle_event("terminated", from: "active", to: "terminated", on: Date.new(2026, 3, 1))
    rehire = lifecycle_event("reactivated", from: "terminated", to: "active", on: Date.new(2029, 1, 6))
    seed(worker, source: rehire)
    second = task("i9_section_2", event: rehire)
    save(second, form_choice: "supplement_b", first_work_day: "2029-01-07")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("with Section 2 completed", "Use a new form")
    save(task("i9_section_2"), first_work_day: "2026-01-03", completed_on: "2026-01-06",
      completed_by_name: "Sample Reviewer")
    expect(response).to have_http_status(:ok)
    save(second, form_choice: "supplement_b", first_work_day: "2029-01-07")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("more than three years", "Use a new form")
    save(second, form_choice: "supplement_b", first_work_day: "2029-01-06")
    expect(response).to have_http_status(:ok)
  end

  it "keeps two consecutive reverifications on separate checklist tasks" do
    seed
    second = task("i9_section_2")
    details = { first_work_day: "2025-12-31", completed_on: "2026-01-02", completed_by_name: "Sample Reviewer" }
    save(second, **details, reverification_due_on: "2026-06-01")
    expect(response).to have_http_status(:ok)
    first_renewal = task("i9_reverification")
    save(first_renewal, reverified_on: "2026-05-31")
    expect(response).to have_http_status(:ok)
    save(second, **details, reverification_due_on: "2027-06-01")
    expect(response).to have_http_status(:ok)
    next_renewal = EmployeeHrTask.where(employee: worker, task_key: "i9_reverification").order(:id).last
    expect(next_renewal).to have_attributes(status: "open", due_on: Date.new(2027, 6, 1))
    travel_to(Time.utc(2027, 6, 1))
    save(next_renewal, reverified_on: "2027-05-30")
    expect(response).to have_http_status(:ok)

    get path("admin"), headers: headers(staff)
    renewals = response.parsed_body.fetch("tasks").select { |row| row["task_key"] == "i9_reverification" }
    expect(renewals).to match_array([
      include("id" => first_renewal.id, "writable" => false, "due_on" => "2026-06-01", "compliance" => include("reverified_on" => "2026-05-31")),
      include("id" => next_renewal.id, "writable" => false, "due_on" => "2027-06-01", "compliance" => include("reverified_on" => "2027-05-30"))
    ])
  end

  it "rejects SSNs and document numbers in paper I-9 names, notes, and locations" do
    seed
    record = EmployeeI9Record.sole
    expect { save(task("i9_section_1"), completed_on: "2026-01-02", completed_by_name: "000-00-0000") }
      .not_to change { record.reload.section1_completed_on }
    expect(response).to have_http_status(:unprocessable_entity)
    %i[paper_location note completed_by_name].each do |field|
      details = { first_work_day: "2026-01-02", completed_on: "2026-01-02", completed_by_name: "Sample Reviewer" }
      expect { save(task("i9_section_2"), **details.merge(field => "Passport number AB000001")) }
        .not_to change { record.reload.section2_completed_on }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).not_to include("AB000001")
    end
  end

  it "uses the earlier day, files only selected employees and keeps rejected and replacement evidence" do
    seed
    client_view!
    other_task, excluded = 2.times.map do
      employee = create(:employee, company: company, hire_date: PayrollBusinessClock.today)
      seed(employee)
      task("csed_new_hire_report", employee: employee).tap do |record|
        save(record, action: "dates", **hire_dates)
        expect(response).to have_http_status(:ok)
      end
    end
    report = task("csed_new_hire_report")
    excluded.reload.update!(owner_party: "cornerstone")
    save(report, action: "dates", **hire_dates)
    expect(response.parsed_body).to include("due_on" => "2026-01-20", "compliance" => include("hire_on" => "2025-12-31"))

    get path("client"), headers: headers(manager), params: { report_roster_for: report.id }
    expect(response.parsed_body.fetch("roster").pluck("id")).to eq([ other_task.id ])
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
    expect(report).to have_attributes(owner_party: "cornerstone", due_on: nil, due_basis: NewHireReportTracking::STAFF_REVIEW)
    get path("admin"), headers: headers(staff)
    row = response.parsed_body.fetch("tasks").find { |entry| entry["id"] == report.id }
    expect(row.fetch("compliance")).to include("days_separated" => 13, "separation_estimated" => true)
    data = submission_data.merge(first_work_day: "2026-03-01", first_compensated_on: "2026-03-01", submitted_on: "2026-03-03")
    expect { save(report, **data) }.not_to change(NewHireReportSubmissionItem, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    save(report, action: "not_reportable", reason: "Sample agency determination")
    expect(response).to have_http_status(:ok)
    expect(report.reload).to have_attributes(status: "not_applicable", note: "Sample agency determination")
  end

  it "sends overdue earlier hires entered in-window to Cornerstone for review" do
    earlier = create(:employee, company: company, hire_date: PayrollBusinessClock.today - 45)
    seed(earlier)
    client_view!
    compliance_tasks = EmployeeHrTask.where(employee: earlier, task_key: %w[i9_section_1 i9_section_2 csed_new_hire_report])
    expect(compliance_tasks.count).to eq(3)
    expect(compliance_tasks).to all(have_attributes(owner_party: "cornerstone", due_on: nil, due_basis: /earlier hire/))
    get path("client", earlier), headers: headers(manager)
    expect(response.parsed_body.fetch("tasks").select { |row| row["owner_party"] == "cornerstone" })
      .to all(include("writable" => false))
  end

  it "resumes an earlier CSED attempt after same-day reactivation" do
    seed
    client_view!
    report = task("csed_new_hire_report")
    save(report, user: manager, audience: "client", **submission_data)
    expect(response).to have_http_status(:ok)
    ModuleSwitch.turn_off!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, reason: "Pause reporting")
    ModuleSwitch.turn_on!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, checks: { "submitter" => "Client" })
    get path("admin"), headers: headers(staff)
    expect(response.parsed_body.fetch("tasks")).to include(include("id" => report.id, "writable" => true,
      "compliance" => include("can_record_outcome" => true)))
    save(report, action: "outcome", result: "resubmit")
    expect(response).to have_http_status(:ok)
    get path("client"), headers: headers(manager), params: { report_roster_for: report.id }
    expect(response).to have_http_status(:ok)
    save(report, user: manager, audience: "client", **submission_data.merge(submitted_on: "2026-01-06"))
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("compliance", "attempts").pluck("result")).to eq(%w[submitted resubmit])
    expect(report.reload.module_switch_id).to eq(csed_switch.id)
  end

  it "shows a reopened CSED attempt in both staff queues only while the parent and current reporting switches are open" do
    seed
    report = task("csed_new_hire_report")
    save(report, **submission_data)
    expect(response).to have_http_status(:ok)
    save(report, action: "outcome", result: "resubmit")
    expect(response).to have_http_status(:ok)
    expect(report.reload).to be_open
    other_worker = create(:employee, company: company, hire_date: hire_day)
    seed(other_worker)
    draft = task("csed_new_hire_report", employee: other_worker)
    save(draft, **hire_dates.merge(action: "dates"))
    expect(response).to have_http_status(:ok)

    ModuleSwitch.turn_off!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, reason: "Pause reporting")
    inbox = "/api/v1/admin/client_inbox"
    views = [ [ inbox, { kind: "hr_task", status: "all" } ], [ "#{inbox}/hr_tasks", {} ] ]
    views.each do |url, params|
      get url, params: params, headers: headers(staff)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").pluck("id")).not_to include(report.id)
    end

    ModuleSwitch.turn_on!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, checks: { "submitter" => "Client" })
    get path("admin"), headers: headers(staff)
    expect(response.parsed_body.fetch("tasks")).to include(include("id" => report.id, "status" => "open", "writable" => true))
    aggregate_failures do
      views.each do |url, params|
        get url, params: params, headers: headers(staff)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("data").pluck("id")).to include(report.id)
        expect(response.parsed_body.fetch("data").pluck("id")).not_to include(draft.id)
      end
    end

    ModuleSwitch.turn_off!(company, parent.key, actor: staff, expected_id: parent.id, reason: "Pause checklists")
    get "#{inbox}/hr_tasks", headers: headers(staff)
    expect(response.parsed_body.fetch("data")).to be_empty
    get inbox, headers: headers(staff)
    expect(response.parsed_body.fetch("data").pluck("kind")).not_to include("hr_task")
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

  it "redacts compliance inputs while leaving unrelated compliance keys in logs" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    expect(filter.filter("compliance" => { "note" => "paper location" }, "quarterly_compliance_task" => "due"))
      .to eq("compliance" => "[FILTERED]", "quarterly_compliance_task" => "due")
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

  it "explains a stale reporting editor's refusal and leaves its dates unchanged" do
    seed
    report = task("csed_new_hire_report")
    ModuleSwitch.turn_off!(company, csed_switch.key, actor: staff, expected_id: csed_switch.id, reason: "Pause tracking")

    expect { save(report, action: "dates", **hire_dates) }.not_to change(NewHireReportSubmissionItem, :count)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("code" => "hr_checklist_off",
      "error" => "This checklist was turned off for this client while you were editing. Your change wasn't saved. Reload to see the current state.")
    expect(report.reload).to have_attributes(status: "open", due_on: nil, lock_version: 0)
  end
end
