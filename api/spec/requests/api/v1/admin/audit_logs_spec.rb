require "rails_helper"
require "csv"

RSpec.describe "Api::V1::Admin::AuditLogs", type: :request do
  let!(:organization) { create(:organization, name: "Audit Firm") }
  let!(:company) { create(:company, organization: organization, name: "Audit Client") }
  let!(:admin) { create(:user, organization: organization, company: company, role: :admin, name: "Audit Admin") }
  let!(:foreign_organization) { create(:organization, name: "Other Firm") }
  let!(:foreign_company) { create(:company, organization: foreign_organization) }
  let!(:foreign_admin) { create(:user, organization: foreign_organization, company: foreign_company, role: :admin) }

  before do
    with_audit_log_owner_escape_hatch { AuditLog.delete_all }
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(admin.id)
  end

  it "returns complete paginated organization history without leaking other organizations" do
    second_company = create(:company, organization: organization, name: "Second Audit Client")
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: second_company.id).delete_all }
    3.times do |index|
      AuditLog.record!(
        user: admin,
        organization_id: organization.id,
        company_id: index.zero? ? second_company.id : company.id,
        action: "users#updated",
        record_type: "users",
        record_id: index + 1
      )
    end
    AuditLog.record!(user: foreign_admin, organization_id: foreign_organization.id, action: "users#updated", record_type: "users")

    get "/api/v1/admin/audit_logs", params: { page: 2, per_page: 2, sort_direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").length).to eq(1)
    expect(response.parsed_body.fetch("meta")).to include("current_page" => 2, "per_page" => 2, "total_count" => 3, "total_pages" => 2)
    expect(response.parsed_body.fetch("data").pluck("organization_id")).to all(eq(organization.id))

    get "/api/v1/admin/audit_logs", headers: { "X-Company-Id" => company.id.to_s }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("company_id")).to include(company.id, second_company.id)
  end

  it "returns plain-English activity and affected-record labels" do
    log = AuditLog.record!(
      user: admin,
      organization_id: organization.id,
      company_id: company.id,
      action: "employees#destroy",
      record_type: "employees",
      record_id: 106,
      subject_name: "Ada Payroll"
    )

    get "/api/v1/admin/audit_logs", params: { record_id: log.record_id, record_type: "employees" }

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch("data").first
    expect(payload).to include("actor_type" => "staff_user", "actor_id" => admin.id.to_s, "user_id" => admin.id,
      "user_name" => "Audit Admin", "actor_role" => "admin", "actor_email" => admin.email)
    expect(payload).to include(
      "display_action" => "Audit Admin terminated Ada Payroll",
      "display_subject" => "Ada Payroll",
      "summary" => "Audit Admin terminated Ada Payroll · Audit Client"
    )
  end

  it "includes non-user actors in JSON and exports them through the existing CSV columns" do
    source = create(:time_tracking_source, company: company, source_type: "aire_services")
    actors = [
      AuditActor.source_system(source: source),
      AuditActor.source_worker(id: "worker-1"),
      AuditActor.operator("Release operator"),
      AuditActor.system_job(ExpirePracticePortalAccessJob.new)
    ]
    actors.each do |actor|
      AuditLog.record!(actor: actor, company_id: company.id, action: "test#actor_export", record_type: "test")
    end
    filters = { event_action: "test#actor_export" }

    get "/api/v1/admin/audit_logs", params: filters

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("actor_type", "actor_id", "user_id", "user_name", "actor_role"))
      .to match_array(actors.map { |actor| [ actor.type, actor.id, nil, actor.name, actor.role ] })

    get "/api/v1/admin/audit_logs/export", params: filters

    expect(response).to have_http_status(:ok)
    exported = CSV.parse(response.body, headers: true)
    expect(exported.headers).to eq([
      "Time", "Person", "Activity", "Actor email", "Role", "Category", "Affected record", "Technical action",
      "Record type", "Record ID", "Organization", "Client", "Before", "After", "IP address", "Written from", "Request ID", "Advanced details"
    ])
    expect(exported.map { |row| [ row["Person"], row["Role"], row["Actor email"] ] })
      .to match_array(actors.map { |actor| [ actor.name, actor.role, nil ] })
  end

  it "presents legacy pay-period and report activity without mechanical fallback labels" do
    pay_period = create(
      :pay_period,
      company: company,
      start_date: Date.new(2026, 9, 1),
      end_date: Date.new(2026, 9, 15),
      pay_date: Date.new(2026, 9, 18)
    )
    payroll_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "pay_periods#commit",
      record_type: "pay_periods",
      record_id: pay_period.id,
      subject_name: nil
    )
    report_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "reports#payroll_register_pdf",
      event_category: "export",
      record_type: "reports",
      subject_name: nil
    )

    expect(AuditLogPresenter.new(payroll_log).headline).to eq(
      "Audit Admin processed payroll for Sep 1, 2026 – Sep 15, 2026"
    )
    expect(AuditLogPresenter.new(report_log).headline).to eq(
      "Audit Admin downloaded the payroll register"
    )
    expect(AuditLogPresenter.new(report_log).subject).to eq("Payroll Register")
  end

  it "preloads legacy pay-period subjects for a page in one query" do
    pay_periods = 2.times.map do |index|
      create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 8, 1) + index.weeks,
        end_date: Date.new(2026, 8, 7) + index.weeks,
        pay_date: Date.new(2026, 8, 10) + index.weeks
      )
    end
    pay_periods.each do |pay_period|
      create(
        :audit_log,
        user: admin,
        organization: organization,
        company: company,
        action: "pay_periods#commit",
        record_type: "pay_periods",
        record_id: pay_period.id,
        subject_name: nil
      )
    end

    expect(PayPeriod).to receive(:where).once.and_call_original

    get "/api/v1/admin/audit_logs", params: { action_filter: "pay_periods#commit" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("display_subject")).to match_array(
      pay_periods.map { |pay_period| AuditRecordSnapshot.subject_name(pay_period) }
    )
  end

  it "preloads legacy pay-period subjects once per CSV batch" do
    pay_periods = 2.times.map do |index|
      create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 7, 1) + index.weeks,
        end_date: Date.new(2026, 7, 7) + index.weeks,
        pay_date: Date.new(2026, 7, 10) + index.weeks
      )
    end
    pay_periods.each do |pay_period|
      create(
        :audit_log,
        user: admin,
        organization: organization,
        company: company,
        action: "pay_periods#commit",
        record_type: "pay_periods",
        record_id: pay_period.id,
        subject_name: nil
      )
    end

    expect(PayPeriod).to receive(:where).once.and_call_original

    get "/api/v1/admin/audit_logs/export", params: { action_filter: "pay_periods#commit" }

    expect(response).to have_http_status(:ok)
    affected_records = CSV.parse(response.body, headers: true).map { |row| row.fetch("Affected record") }
    expect(affected_records).to match_array(
      pay_periods.map { |pay_period| AuditRecordSnapshot.subject_name(pay_period) }
    )
  end

  it "does not describe report workflow mutations as document access" do
    workflow_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "reports#update_quarterly_compliance_packet_task",
      event_category: "activity",
      record_type: "reports",
      record_id: 123
    )

    presenter = AuditLogPresenter.new(workflow_log)
    expect(presenter.headline).to eq("Audit Admin updated the quarterly compliance packet task")
    expect(presenter.headline).not_to include("accessed")
  end

  it "writes the deposit schedule and W-2 steps as plain sentences, with a readable fallback" do
    log = build(:audit_log, user: admin, company:, organization:, event_category: "activity",
      action: "reports#update_federal_deposit_schedule_determination", record_type: "reports", record_id: nil)
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin saved how often this client deposits federal taxes")

    {
      "reports#confirm_federal_deposit_schedule_determination" => "Audit Admin confirmed how often this client deposits federal taxes",
      "reports#start_quarterly_compliance_packet_workflow" => "Audit Admin started the quarterly compliance packet checklist",
      "reports#w2_gu_preflight" => "Audit Admin checked the W-2s before filing",
      "reports#w2_gu_mark_ready" => "Audit Admin marked the W-2s ready to file"
    }.each do |action, headline|
      log.action = action
      expect(AuditLogPresenter.new(log).headline).to eq(headline)
    end

    # An action nobody has worded yet still reads as a sentence, without "for report".
    log.action = "reports#update_future_deposit_plan"
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin updated future deposit plan")
    log.action = "reports#recheck_future_deposit_plan"
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin recorded “recheck future deposit plan”")
  end

  it "says who did what to whom for an action nobody worded, from the verb in its name" do
    worker = create(:employee, company:, first_name: "Robin", middle_name: nil, last_name: "Sample")
    say = lambda do |action, record_type, metadata = {}, subject_name = nil|
      log = create(:audit_log, user: admin, company:, organization:, action:, record_type:, record_id: 7, metadata:, subject_name:)
      AuditLogPresenter.new(log, employee_names: AuditLogPresenter.preload_employee_names([ log ])).headline
    end
    of_robin = { "record_changes" => [ { "record_type" => "EmployeeWageRate", "record_id" => 7, "employee_id" => worker.id } ] }

    expect(say.call("employee_wage_rates#update", "employee_wage_rates", of_robin)).to eq("Audit Admin updated the pay rate for Robin Sample")
    expect(say.call("employee_wage_rates#create", "employee_wage_rates", of_robin)).to eq("Audit Admin added a pay rate for Robin Sample")
    expect(say.call("timekeeping_worker_assignment#assign", "TimekeepingWorkerAssignment", { "employee_id" => worker.id }))
      .to eq("Audit Admin assigned the schedule and site setup for Robin Sample")
    expect(say.call("timekeeping_kiosk#settings_updated", "TimekeepingKioskSetting", {}, "Front counter")).to eq("Audit Admin updated the settings for Front counter")
    expect(say.call("timekeeping_shift#staff_assisted_clock_in", "TimekeepingShift", {}, "Robin Sample")).to eq("Audit Admin clocked in Robin Sample")
    expect(say.call("timekeeping_shift_review#correct", "TimekeepingShift")).to eq("Audit Admin corrected the time")
    # A name that isn't a deed keeps its own words.
    expect(say.call("migration_rehearsal#dispatch_failed", "Company", {}, "Sample Cafe")).to eq("Audit Admin recorded “dispatch failed” for Sample Cafe")

    # Two people touched at once have no single name.
    both = { "record_changes" => [ { "employee_id" => worker.id }, { "employee_id" => create(:employee, company:).id } ] }
    expect(say.call("employee_wage_rates#update", "employee_wage_rates", both)).to eq("Audit Admin updated the pay rate")
  end

  it "never names a worker on another client's entry" do
    stranger = create(:employee, company: create(:company), first_name: "Casey", last_name: "Elsewhere")
    log = create(:audit_log, user: admin, company:, organization:, action: "employee_wage_rates#update", record_type: "employee_wage_rates", record_id: 7,
      metadata: { "employee_id" => stranger.id })
    headline = AuditLogPresenter.new(log, employee_names: AuditLogPresenter.preload_employee_names([ log ])).headline
    expect(headline).to eq("Audit Admin updated the pay rate")
  end

  it "searches by a name or by plain words, inside the client asked for" do
    other = create(:company, organization:)
    create(:audit_log, user: admin, company:, organization:, action: "pay_periods#approve", record_type: "PayPeriod", record_id: 1, subject_name: "Robin Sample")
    create(:audit_log, user: admin, company:, organization:, action: "employees#update", record_type: "employees", record_id: 2, subject_name: "Ada Example")
    create(:audit_log, user: admin, company: other, organization:, action: "employees#update", record_type: "employees", record_id: 3, subject_name: "Ada Elsewhere")
    found = lambda do |text|
      get "/api/v1/admin/audit_logs", params: { company_id: company.id, action_filter: text }
      response.parsed_body.fetch("data").pluck("subject_name")
    end

    expect(found.call("pay periods")).to eq([ "Robin Sample" ])
    expect(found.call("ada")).to eq([ "Ada Example" ])
    expect(found.call("100%")).to be_empty
  end

  it "writes settings changes as short sentences in activity history" do
    log = build(:audit_log, user: admin, company:, organization:, action: "update_company_workweek",
      record_type: "CompanyWorkweek", record_id: 1)
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin changed the workweek")

    log.action = "module_switch#turned_on"
    log.record_type = "CompanyModuleSwitch"
    log.metadata = { "key" => RemittanceEstimateReadiness::KEY }
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin turned on Remittance estimates")

    log.action = "settings#recheck_example"
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin recorded “recheck example” for the feature switch")
  end

  it "names organization switches and falls back to the recorded subject for unknown keys" do
    log = build(:audit_log, user: admin, organization:, action: "organization_module_switch#turned_off",
      record_type: "OrganizationModuleSwitch", record_id: 1, subject_name: "Firm payroll settings",
      metadata: { "switch_key" => OrganizationModuleSwitch::FIRM_OPS_KEY })
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin turned off Firm Operations")

    log.metadata = { "switch_key" => "future.switch" }
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin turned off Firm payroll settings")

    log.subject_name = nil
    expect(AuditLogPresenter.new(log).headline).to eq("Audit Admin turned off a feature")
  end

  it "filters a user's successful sign-ins by exact security event" do
    signed_in = create(
      :audit_log,
      user: admin,
      organization: organization,
      action: "authentication#signed_in",
      event_category: "security",
      record_type: "users",
      record_id: admin.id,
      ip_address: "192.0.2.15",
      user_agent: "Mozilla/5.0 Test Browser"
    )
    create(
      :audit_log,
      user: admin,
      organization: organization,
      action: "authentication#signed_in_from_link",
      event_category: "security",
      record_type: "users",
      record_id: admin.id
    )
    create(:audit_log, user: admin, organization: organization, action: "users#updated", record_type: "users")
    create(
      :audit_log,
      user: foreign_admin,
      organization: foreign_organization,
      action: "authentication#signed_in",
      event_category: "security",
      record_type: "users",
      record_id: foreign_admin.id
    )

    get "/api/v1/admin/audit_logs", params: {
      user_id: admin.id,
      event_action: "authentication#signed_in",
      event_category: "security"
    }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to eq([ signed_in.id ])
    expect(response.parsed_body.fetch("data").first).to include(
      "ip_address" => "192.0.2.15",
      "user_agent" => "Mozilla/5.0 Test Browser",
      "event_category" => "security"
    )

    get "/api/v1/admin/audit_logs/export", params: {
      user_id: admin.id,
      event_action: "authentication#signed_in",
      event_category: "security"
    }

    expect(response).to have_http_status(:ok)
    exported_rows = CSV.parse(response.body, headers: true)
    expect(exported_rows.length).to eq(1)
    expect(exported_rows.first.to_h).to include(
      "Technical action" => "authentication#signed_in",
      "Category" => "security",
      "IP address" => "192.0.2.15"
    )
  end

  it "filters listing and export by a query-only client selector" do
    second_company = create(:company, organization: organization, name: "Selected Audit Client")
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: second_company.id).delete_all }
    selected_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: second_company,
      action: "employees#updated",
      record_type: "employees",
      subject_name: "Selected employee"
    )
    create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "employees#updated",
      record_type: "employees",
      subject_name: "Excluded employee"
    )

    get "/api/v1/admin/audit_logs", params: { company_id: second_company.id }

    expect(response).to have_http_status(:ok)
    json = JSON.parse(response.body)
    expect(json.fetch("data").pluck("id")).to eq([ selected_log.id ])

    get "/api/v1/admin/audit_logs/export", params: { company_id: second_company.id }

    expect(response).to have_http_status(:ok)
    exported_subjects = CSV.parse(response.body, headers: true).map { |row| row.fetch("Affected record") }
    expect(exported_subjects).to include("Selected employee")
    expect(exported_subjects).not_to include("Excluded employee")
  end

  it "can separate document access from higher-signal activity without deleting evidence" do
    activity = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "employees#updated",
      event_category: "activity",
      record_type: "employees"
    )
    document_access = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "reports#payroll_register_pdf",
      event_category: "export",
      record_type: "reports"
    )
    check_print_generation = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "check_print_runs#generated",
      event_category: "export",
      record_type: "check_print_runs"
    )

    get "/api/v1/admin/audit_logs", params: { exclude_event_category: "document_access" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to include(activity.id)
    expect(response.parsed_body.fetch("data").pluck("id")).to include(check_print_generation.id)
    expect(response.parsed_body.fetch("data").pluck("id")).not_to include(document_access.id)

    get "/api/v1/admin/audit_logs", params: { event_category: "document_access" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to include(document_access.id)
    expect(response.parsed_body.fetch("data").pluck("id")).not_to include(activity.id)
    expect(response.parsed_body.fetch("data").pluck("id")).not_to include(check_print_generation.id)
  end

  it "gives accountants history for only the selected client" do
    accountant = create(:user, organization: organization, company: company, role: :accountant)
    second_company = create(:company, organization: organization, name: "Second Audit Client")
    second_actor = create(:user, organization: organization, company: second_company, role: :manager, name: "Second actor")
    unassigned_company = create(:company, organization: organization, name: "Unassigned Audit Client")
    create(:company_assignment, user: accountant, company: company)
    create(:company_assignment, user: accountant, company: second_company)
    selected_log = create(:audit_log, user: admin, organization: organization, company: company, action: "employees#updated", record_type: "employees", subject_name: "Selected client employee")
    create(:audit_log, user: admin, organization: organization, company: second_company, action: "employees#updated", record_type: "employees", subject_name: "Other client employee")
    create(:audit_log, user: second_actor, organization: organization, company: second_company, action: "employees#updated", record_type: "employees", subject_name: "Second actor employee")
    create(:audit_log, user: admin, organization: organization, company: unassigned_company, action: "employees#updated", record_type: "employees", subject_name: "Unassigned client employee")
    create(:audit_log, user: admin, organization: organization, company: nil, action: "users#updated", record_type: "users", subject_name: "Organization user")
    create(:audit_log, user: foreign_admin, organization: foreign_organization, company: foreign_company, action: "users#updated", record_type: "users", subject_name: "Foreign user")
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(accountant)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(accountant.id)

    get "/api/v1/admin/audit_logs", params: { company_id: second_company.id, user_id: admin.id }

    expect(response).to have_http_status(:ok)
    json = JSON.parse(response.body)
    returned_logs = json.fetch("data")
    expect(returned_logs.pluck("id")).not_to include(selected_log.id)
    expect(returned_logs.pluck("company_id")).to all(eq(second_company.id))
    expect(returned_logs.pluck("subject_name")).to include("Other client employee", "Second actor employee")

    get "/api/v1/admin/audit_logs/export", params: { company_id: second_company.id, user_id: admin.id }

    expect(response).to have_http_status(:ok)
    exported_subjects = CSV.parse(response.body, headers: true).map { |row| row.fetch("Affected record") }
    expect(exported_subjects).to include("Other client employee", "Second actor employee")
    expect(exported_subjects).not_to include("Selected client employee", "Unassigned client employee", "Organization user", "Foreign user")

    get "/api/v1/admin/audit_logs", headers: { "X-Company-Id" => second_company.id.to_s }

    expect(response).to have_http_status(:ok)
    json = JSON.parse(response.body)
    expect(json.fetch("data").pluck("company_id")).to all(eq(second_company.id))
    expect(json.fetch("data").pluck("subject_name")).to include("Other client employee", "Second actor employee")
    expect(json.fetch("data").pluck("subject_name")).not_to include(
      "Selected client employee",
      "Unassigned client employee",
      "Organization user",
      "Foreign user"
    )

    get "/api/v1/admin/audit_logs/export", headers: { "X-Company-Id" => second_company.id.to_s }

    expect(response).to have_http_status(:ok)
    header_exported_subjects = CSV.parse(response.body, headers: true).map { |row| row.fetch("Affected record") }
    expect(header_exported_subjects).to include("Other client employee", "Second actor employee")
    expect(header_exported_subjects).not_to include(
      "Selected client employee",
      "Unassigned client employee",
      "Organization user",
      "Foreign user"
    )

    get "/api/v1/admin/audit_logs", headers: { "X-Company-Id" => unassigned_company.id.to_s }

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("company_context_unavailable")
    expect(response.parsed_body).not_to have_key("data")

    get "/api/v1/admin/audit_logs/export", headers: { "X-Company-Id" => unassigned_company.id.to_s }

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("company_context_unavailable")
    expect(response.body).not_to include("Selected client employee")

    get "/api/v1/admin/audit_logs", params: { company_id: second_company.id }, headers: { "X-Company-Id" => company.id.to_s }

    expect(response).to have_http_status(:forbidden)
    json = JSON.parse(response.body)
    expect(json.fetch("error")).to eq("Not authorized")
    expect(json.fetch("details")).to eq("authorization" => [ "Not authorized" ])
  end

  it "keeps security history and its technical telemetry restricted to organization admins" do
    accountant = create(:user, organization: organization, company: company, role: :accountant)
    create(:company_assignment, user: accountant, company: company)
    security_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "authentication#signed_in",
      event_category: "security",
      record_type: "users",
      record_id: admin.id,
      ip_address: "192.0.2.15",
      user_agent: "Sensitive browser signature"
    )
    ordinary_log = create(
      :audit_log,
      user: admin,
      organization: organization,
      company: company,
      action: "employees#updated",
      event_category: "data_change",
      record_type: "employees",
      subject_name: "Visible employee update"
    )
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(accountant)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(accountant.id)

    get "/api/v1/admin/audit_logs", params: { company_id: company.id }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").pluck("id")).to include(ordinary_log.id)
    expect(response.parsed_body.fetch("data").pluck("id")).not_to include(security_log.id)

    get "/api/v1/admin/audit_logs", params: { company_id: company.id, action_filter: "authentication#" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to be_empty

    get "/api/v1/admin/audit_logs/export", params: { company_id: company.id }

    expect(response).to have_http_status(:ok)
    unfiltered_export = CSV.parse(response.body, headers: true)
    expect(unfiltered_export.map { |row| row.fetch("Technical action") }).to include("employees#updated")
    expect(unfiltered_export.map { |row| row.fetch("Technical action") }).not_to include("authentication#signed_in")
    expect(unfiltered_export.map { |row| row.fetch("IP address") }).not_to include("192.0.2.15")

    get "/api/v1/admin/audit_logs/export", params: { company_id: company.id, action_filter: "authentication#" }

    expect(response).to have_http_status(:ok)
    expect(CSV.parse(response.body, headers: true)).to be_empty

    security_params = {
      user_id: admin.id,
      event_action: "authentication#signed_in",
      event_category: "security"
    }

    get "/api/v1/admin/audit_logs", params: security_params

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq(
      "error" => "Organization admin access required for security history",
      "details" => { "authorization" => [ "Organization admin access required for security history" ] }
    )

    get "/api/v1/admin/audit_logs/export", params: security_params

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("error")).to eq("Organization admin access required for security history")
  end

  it "keeps activity history unavailable to managers" do
    manager = create(:user, organization: organization, company: company, role: :manager)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(manager)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(manager.id)

    get "/api/v1/admin/audit_logs"

    expect(response).to have_http_status(:forbidden)
    json = JSON.parse(response.body)
    expect(json.fetch("error")).to eq("Admin or accountant access required")
  end

  it "exports filtered history as CSV and records the export" do
    AuditLog.record!(user: admin, organization_id: organization.id, action: "users#updated", record_type: "users", record_id: admin.id)

    # One populated batch plus one empty sentinel batch. If Auditable reads
    # response.body, the streaming Enumerator is consumed twice (four calls).
    expect_any_instance_of(Api::V1::Admin::AuditLogsController)
      .to receive(:export_batch).twice.and_call_original

    expect {
      get "/api/v1/admin/audit_logs/export", params: { record_type: "users", record_id: admin.id }
    }.to change { AuditLog.where(action: "audit_logs#export").count }.by(1)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.body).to include("Audit Admin", "users#updated")
  end

  it "exports in the requested timestamp order and neutralizes spreadsheet formulas" do
    AuditLog.create!(
      user: admin,
      organization: organization,
      action: "users#created",
      record_type: "users",
      created_at: 1.day.ago
    )
    AuditLog.create!(
      user: admin,
      organization: organization,
      action: "users#updated",
      record_type: "users",
      subject_name: "=HYPERLINK(\"https://example.test\",\"open\")",
      created_at: 2.days.ago
    )

    get "/api/v1/admin/audit_logs/export", params: { sort_direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(response.body.index("users#updated")).to be < response.body.index("users#created")
    expect(response.body).to include("'=HYPERLINK")
    expect(response.body).not_to include(",=HYPERLINK")
  end
  it "marks the staging streamed export and filename while retaining lazy batches" do
    old = ENV["DEPLOYMENT_ENV"]
    ENV["DEPLOYMENT_ENV"] = "staging"
    get "/api/v1/admin/audit_logs/export"
    expect(response).to have_http_status(:ok)
    expect(response.body.lines.first.chomp.b).to eq(StagingOutboundPolicy::LABEL.b)
    expect(response.body.lines.second).to start_with("Time,Person,Activity")
    expect(response.headers["Content-Disposition"]).to include("STAGING_audit-history-")

    controller = Api::V1::Admin::AuditLogsController.new
    expect(controller).not_to receive(:export_batch)
    stream = controller.send(:audit_csv_stream, AuditLog.none)
    expect(stream).to be_a(Enumerator)
    expect(stream.next.chomp).to eq(StagingOutboundPolicy::LABEL)
  ensure
    old ? ENV["DEPLOYMENT_ENV"] = old : ENV.delete("DEPLOYMENT_ENV")
  end

  it "never shows an accountant an unkeyed file hash for a year-end filing download" do
    accountant = create(:user, organization: organization, company: company, role: :accountant)
    create(:company_assignment, user: accountant, company: company)
    raw = Digest::SHA256.hexdigest("synthetic filing file")
    keyed = FilingFileDigest.call("synthetic filing file")
    FilingFileDigest::AUDIT_ACTIONS.each do |action|
      # An older row shape that still carries a raw sha256 beside the keyed digest.
      create(:audit_log, user: admin, organization: organization, company: company, action: action, record_type: "Company",
        record_id: company.id, metadata: { "year" => 2026, "sha256" => raw, "file_digest" => keyed, "digest_alg" => FilingFileDigest::ALGORITHM })
    end
    check_run_hash = Digest::SHA256.hexdigest("check print run")
    create(:audit_log, user: admin, organization: organization, company: company, action: "check_print_runs#create",
      record_type: "CheckPrintRun", metadata: { "sha256" => check_run_hash })
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(accountant)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(accountant.id)

    get "/api/v1/admin/audit_logs", headers: { "X-Company-Id" => company.id.to_s }, params: { per_page: 50 }

    expect(response).to have_http_status(:ok)
    rows = response.parsed_body.fetch("data")
    filing_rows = rows.select { |row| FilingFileDigest::AUDIT_ACTIONS.include?(row["action"]) }
    expect(filing_rows.pluck("action")).to match_array(FilingFileDigest::AUDIT_ACTIONS)
    filing_rows.each do |row|
      expect(row["metadata"]).not_to have_key("sha256")
      expect(row["metadata"]).to include("file_digest" => keyed, "digest_alg" => "hmac-sha256-v1")
    end
    expect(filing_rows.to_json).not_to include(raw)
    # Unrelated file hashes (check print runs, import sources) are left as they were.
    expect(rows.find { |row| row["action"] == "check_print_runs#create" }["metadata"]).to eq("sha256" => check_run_hash)

    get "/api/v1/admin/audit_logs/export", headers: { "X-Company-Id" => company.id.to_s }

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(raw)
    exported = CSV.parse(response.body, headers: true)
    filing_details = exported.select { |row| FilingFileDigest::AUDIT_ACTIONS.include?(row["Technical action"]) }
    expect(filing_details.length).to eq(FilingFileDigest::AUDIT_ACTIONS.length)
    filing_details.each { |row| expect(JSON.parse(row["Advanced details"])).to include("file_digest" => keyed).and(satisfy { |m| !m.key?("sha256") }) }
    expect(exported.find { |row| row["Technical action"] == "check_print_runs#create" }["Advanced details"]).to include(check_run_hash)
  end
end
