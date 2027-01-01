# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Overrides report and deposit schedule reviews", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Synthetic North") }
  let(:other_company) { create(:company, name: "Synthetic South") }
  let(:super_admin) { create(:user, company: company, role: "super_admin", clerk_id: "user_overrides_super", view_as_allowed: true) }
  let(:manager) { create(:user, company: company, role: "manager", clerk_id: "user_overrides_manager") }
  let(:accountant) { create(:user, company: company, role: "accountant", clerk_id: "user_overrides_accountant") }
  let(:client) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_overrides_client") }
  let(:report_url) { "/api/v1/admin/reports/overrides" }
  let(:determination_url) { "/api/v1/admin/reports/federal_deposit_schedule_determination" }
  let(:reason) { "Confirmed from the synthetic tax binder" }

  def headers(user, company_id: nil, **claims)
    token = bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
    company_id ? token.merge("X-Company-Id" => company_id.to_s) : token
  end

  def change_review(action, user, version, **fields)
    post "#{determination_url}/#{action}", headers: headers(user, company_id: company.id),
      params: { year: 2026, lock_version: version, **fields }, as: :json
  end

  def wage_review!(owner, at:, code: "late_payday", reason: "Reviewed the synthetic wage warning")
    period = create(:pay_period, company: owner.company)
    travel_to(at) do
      AuditLog.record!(user: owner, company_id: owner.company_id, action: PayrollWageWarnings::REVIEW_ACTION,
        record_type: "pay_periods", record_id: period.id, metadata: { warning_code: code, reason: reason })
    end
  end

  it "requires a super-admin reason and appends a separate second look without changing filing evidence" do
    record = create(:federal_deposit_schedule_determination, company: company, last_edited_by: super_admin)
    other = create(:user, company: other_company, role: "manager", clerk_id: "user_overrides_other")
    change_review("confirm", other, record.lock_version, override_reason: reason)
    expect(response).to have_http_status(:forbidden)

    [ nil, "  too short  ", "x" * 1001 ].each do |text|
      change_review("confirm", super_admin, record.lock_version, override_reason: text)
      expect(response).to have_http_status(:unprocessable_content), response.body
    end
    expect(record.reload.confirmation_history).to be_empty

    change_review("confirm", super_admin, record.lock_version, override_reason: "  #{reason}  ",
      single_person_override: false, reviewed_by_id: manager.id, reviewed_at: "2000-01-01")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("determination")).to include(
      "confirmed" => true, "needs_second_review" => true, "can_record_second_review" => false
    )
    snapshot = record.reload.confirmation_history.fetch(0)
    expect(snapshot).to include("single_person_override" => true, "override_reason" => reason, "reviewed_by_id" => super_admin.id)
    expect(Time.iso8601(snapshot.fetch("reviewed_at"))).to be_within(2.seconds).of(Time.current)

    year = record.tax_year
    resolver = ->(determination) do
      FederalDepositScheduleResolver.new(determination: determination, previous_determination: nil,
        quarter_range: Date.new(year, 4, 1)..Date.new(year, 6, 30), liabilities: { Date.new(year, 4, 15) => 5_000.to_d },
        previous_liabilities: {}, line12: 5_000).call
    end
    original_result = resolver.call(record)
    expect(original_result).to include(confirmed: true, line16_box: 2, schedule_b_required: false)
    comparison = create(:federal_deposit_schedule_determination, :reviewed, company: other_company)
    expect(original_result).to eq(resolver.call(comparison))

    change_review("second_review", super_admin, record.lock_version)
    expect(response).to have_http_status(:unprocessable_content)
    change_review("second_review", accountant, record.lock_version)
    expect(response).to have_http_status(:forbidden)
    change_review("second_review", manager, record.lock_version - 1)
    expect(response).to have_http_status(:unprocessable_content)
    version = record.lock_version
    change_review("second_review", manager, version)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("determination")).to include("confirmed" => true, "needs_second_review" => false)
    expect(record.reload.confirmation_history).to eq([ snapshot ])
    expect(record.lock_version).to eq(version)
    expect(record.second_reviews.sole).to have_attributes(confirmation_index: 0, reviewer_id: manager.id)
    expect(resolver.call(record)).to eq(original_result)
    change_review("second_review", manager, record.lock_version)
    expect(response).to have_http_status(:unprocessable_content)
    expect(record.reload.second_reviews.count).to eq(1)
    expect(record.update(confirmation_history: [])).to be(false)

    get report_url, headers: headers(manager), params: { type: "deposit_schedule" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("rows")).to match([
      include("status" => "reviewed", "second_reviewer" => manager.name, "reason" => reason)
    ])
  end

  it "keeps non-super-admins from confirming their own saved determination" do
    record = create(:federal_deposit_schedule_determination, company: company, last_edited_by: manager)
    change_review("confirm", manager, record.lock_version, override_reason: reason)
    expect(response).to have_http_status(:unprocessable_content)
    expect(record.reload.confirmation_history).to be_empty
  end

  it "filters and exports the same tenant-scoped rows, using ChST dates" do
    today = PayrollBusinessClock.today
    midnight = ActiveSupport::TimeZone["Guam"].local(today.year, today.month, today.day)
    past = wage_review!(manager, at: midnight - 1.second, code: "minimum_wage", reason: "=1+1 987-65-4320")
    newest = wage_review!(manager, at: midnight)
    foreign_actor = create(:user, company: other_company, role: "manager")
    foreign = wage_review!(foreign_actor, at: midnight + 1.second)
    record = create(:federal_deposit_schedule_determination, company: company, last_edited_by: super_admin)
    change_review("confirm", super_admin, record.lock_version, override_reason: reason)
    expect(response).to have_http_status(:ok), response.body

    RlsSpecContext.strict do
      get report_url, headers: headers(manager), params: { type: "wage_warning" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows").pluck("id")).to eq([ "wage_warning:#{newest.id}", "wage_warning:#{past.id}" ])
      expect(response.parsed_body.fetch("clients").pluck("id")).to eq([ company.id ])

      get report_url, headers: headers(manager), params: { company_id: other_company.id }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows")).to be_empty

      get report_url, headers: headers(manager), params: { status: "needs_review" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows")).to match([ include("type" => "deposit_schedule", "reason" => reason) ])

      get "#{report_url}.csv", headers: headers(manager),
        params: { company_id: company.id, type: "wage_warning", from: today.yesterday.iso8601, through: today.yesterday.iso8601, page: 2 }
      expect(response).to have_http_status(:ok), response.body
      expect(response.media_type).to eq("text/csv")
      expect(CSV.parse(response.body, headers: true).map(&:to_h)).to match([
        include("Client" => company.name, "What changed" => "Minimum wage", "Reason" => "'=1+1 [redacted]")
      ])

      audit = TenantScope.as_system(reason: "Verify organization export log") do
        AuditLog.find_by!(action: "overrides_report#export", user: manager)
      end
      expect(audit.metadata).to include("row_count" => 1, "filters" => include("from" => today.yesterday.iso8601,
        "through" => today.yesterday.iso8601, "type" => "wage_warning", "include_test_workspaces" => false))

      get report_url, headers: headers(super_admin), params: { company_id: other_company.id }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows").pluck("id")).to eq([ "wage_warning:#{foreign.id}" ])
    end
  end

  it "shows payday exceptions, readiness grants, waivers, and audited inputs from the original records" do
    travel_to(Time.iso8601("2026-11-30T12:00:00Z")) do
      schedule = company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "manual",
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 9, effective_on: Date.new(2026, 10, 1),
        payday_exception_ends_on: Date.new(2026, 11, 15), payday_exception_reason: "Synthetic late funding",
        source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: super_admin, confirmed_at: Time.current,
        timezone: "Pacific/Guam", notes: "Synthetic schedule")
      worker = create(:employee, company: company)
      admin_record = AdminOverride.create!(company: company, actor: super_admin, subject: worker,
        action: "employee_readiness_override#grant", reason: "Synthetic missing W-4 approval",
        before_snapshot: {}, after_snapshot: {}, preflight_result: {})
      readiness = EmployeeReadinessOverride.create!(company: company, employee: worker, admin_override: admin_record,
        granted_by: super_admin, granted_at: Time.current, expires_on: Date.new(2026, 12, 1),
        default_w4_acknowledged: true, reason: admin_record.reason)
      requirement = EmployeeDocumentRequirement.create!(company: company, employee: worker,
        requirement_type: "withholding_election", label: "Signed withholding election", status: "waived", reviewed_by: manager,
        reviewed_at: Time.current, review_note: "Synthetic waiver")
      waiver = requirement.events.create!(company: company, employee: worker, actor: manager,
        event_type: "status_changed", from_status: "missing", to_status: "waived", note: "Synthetic waiver")
      period = create(:pay_period, company: company)
      input = AuditLog.record!(user: manager, company_id: company.id, action: "payroll_items#update",
        record_type: "payroll_items", record_id: 1, metadata: { changed_fields: [ "salary_override" ], pay_period_id: period.id })

      get report_url, headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows")).to contain_exactly(
        include("id" => "payday:#{schedule.id}", "status" => "expired", "expires_on" => "2026-11-15"),
        include("id" => "readiness:#{readiness.id}", "status" => "active", "reason" => "Restricted — ask an admin"),
        include("id" => "document_waiver:#{waiver.id}", "status" => "active", "reason" => "Synthetic waiver"),
        include("id" => "payroll_input:#{input.id}", "description" => "Salary for this pay run")
      )
      get report_url, headers: headers(super_admin), params: { type: "readiness" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("rows")).to match([ include("reason" => admin_record.reason) ])

      get report_url, headers: headers(manager), params: { status: "expired" }
      expect(response.parsed_body.fetch("rows").pluck("id")).to eq([ "payday:#{schedule.id}" ])
      get report_url, headers: headers(manager), params: { status: "active" }
      expect(response.parsed_body.fetch("rows").pluck("id")).to contain_exactly("readiness:#{readiness.id}", "document_waiver:#{waiver.id}")
    end
  end

  it "paginates newest first and exports all matching rows" do
    period = create(:pay_period, company: company)
    logs = Array.new(26) do |index|
      AuditLog.record!(user: manager, company_id: company.id, action: PayrollWageWarnings::REVIEW_ACTION,
        record_type: "pay_periods", record_id: period.id, metadata: { reason: "Synthetic reason #{index}" })
    end
    get report_url, headers: headers(manager)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("total" => 26, "per_page" => 25)
    expect(response.parsed_body.fetch("rows").pluck("id")).to eq(logs.reverse.take(25).map { |log| "wage_warning:#{log.id}" })
    get report_url, headers: headers(manager), params: { page: 2 }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("rows").pluck("id")).to eq([ "wage_warning:#{logs.first.id}" ])
    get "#{report_url}.csv", headers: headers(manager)
    expect(CSV.parse(response.body, headers: true).size).to eq(26)
  end

  it "allows a delegated accountant to record the second look on the assigned client" do
    record = create(:federal_deposit_schedule_determination, company: company, last_edited_by: super_admin)
    record.confirm!(reviewer: super_admin, version: record.lock_version, override_reason: reason)
    accountant.company_assignments.find_or_create_by!(company: company).update!(client_management: true, granted_by: super_admin)

    get determination_url, headers: headers(accountant, company_id: company.id), params: { year: 2026 }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("determination")).to include("can_record_second_review" => true)
    change_review("second_review", accountant, record.lock_version)
    expect(response).to have_http_status(:ok), response.body
    expect(record.second_reviews.sole.reviewer).to eq(accountant)

    get report_url, headers: headers(accountant, company_id: company.id)
    expect(response).to have_http_status(:forbidden)
  end

  it "restricts break-glass reasons and audit links, masks SSNs, and only includes test workspaces on request" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    admin_record = AdminOverride.create!(company: company, actor: super_admin, subject: company,
      action: "employee_app_switch", reason: "Synthetic 123456789 and 987-65-4320", before_snapshot: {}, after_snapshot: {}, preflight_result: {})
    practice_log = AuditLog.record!(user: super_admin, company_id: practice.id, action: PayrollWageWarnings::REVIEW_ACTION,
      record_type: "pay_periods", record_id: 1, metadata: { reason: "Synthetic test workspace review" })

    get report_url, headers: headers(manager), params: { type: "admin" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("rows")).to match([
      include("id" => "admin:#{admin_record.id}", "reason" => "Restricted — ask an admin", "path" => nil)
    ])
    get "#{report_url}.csv", headers: headers(manager), params: { type: "admin" }
    expect(CSV.parse(response.body, headers: true).map(&:to_h)).to match([
      include("Reason" => "Restricted — ask an admin", "Record" => nil)
    ])
    get report_url, headers: headers(super_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("rows")).to match([
      include("reason" => "Synthetic [redacted] and [redacted]", "path" => a_string_including("/audit-logs"))
    ])
    expect(response.parsed_body.fetch("clients").pluck("id")).not_to include(practice.id)

    get report_url, headers: headers(super_admin), params: { include_test_workspaces: "true" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("rows").pluck("id")).to include("wage_warning:#{practice_log.id}")
    expect(response.parsed_body.fetch("clients").pluck("id")).to include(practice.id)
  end

  it "names the person and what staff set on an imported payroll row, and only for the manager's own client" do
    session = create(:payroll_intake_session, company: company, applied_by: manager)
    row = ->(name, overrides, **fields) do
      create(:payroll_intake_row, payroll_intake_session: session, employee: nil, source_employee_name: name, staff_overrides: overrides, **fields)
    end
    row.call("Ana Reyes", { "regular_hours" => "38", "bonus" => "100.5", "tips_paid_out" => "1200", "row_id" => 7 })
    row.call("Ben Cruz", { "acknowledge_warnings" => true }, position: 1, disposition: "excluded", disposition_reason: "Left before this pay period",
      dispositioned_at: Time.current, dispositioned_by: manager)
    row.call("Cora Diaz", { "disposition" => "included" }, position: 2)
    other_session = create(:payroll_intake_session, company: other_company)
    create(:payroll_intake_row, payroll_intake_session: other_session, employee: nil, source_employee_name: "Other Person", staff_overrides: { "bonus" => "5" })

    get report_url, headers: headers(manager), params: { type: "payroll_intake" }
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body.fetch("rows")
    expect(rows.map { |entry| entry["description"] }).to contain_exactly(
      "Ana Reyes · imported payroll, set regular hours to 38, tips already paid to $1,200.00, and bonus to $100.50",
      "Ben Cruz · imported payroll, warnings accepted",
      "Cora Diaz · imported payroll, changed by staff"
    )
    expect(rows.find { |entry| entry["description"].start_with?("Ben Cruz") }["reason"]).to eq("Left before this pay period")
  end

  it "returns controlled errors for invalid or overlong date ranges" do
    [
      [ { company_id: "invalid" }, "Choose a valid client." ],
      [ { from: "2026-02-31" }, "Enter valid dates." ],
      [ { from: "2023-01-01", through: "2026-11-30" }, "Choose a date range of at most two years." ]
    ].each do |filters, message|
      get report_url, headers: headers(manager), params: filters
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("error" => message)
    end
  end

  it "requires direct payroll staff access for both listing and CSV" do
    employee = create(:user, company: company, role: "employee", clerk_id: "user_overrides_employee")
    post "/api/v1/auth/view_as", headers: headers(super_admin, company_id: company.id), params: {
      target_type: "client", target_id: client.id, reason: "Review the synthetic client experience."
    }, as: :json
    expect(response).to have_http_status(:created), response.body
    support = headers(super_admin).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    expect(ViewAsGrant.last).to be_open

    [ report_url, "#{report_url}.csv" ].each do |url|
      get url
      expect(response).to have_http_status(:unauthorized)
      get url, headers: headers(accountant)
      expect(response).to have_http_status(:forbidden)
      get url, headers: headers(client)
      expect(response).to have_http_status(:forbidden)
      get url, headers: headers(employee)
      expect(response).to have_http_status(:forbidden)
      get url, headers: headers(manager, company_id: other_company.id)
      expect(response).to have_http_status(:forbidden)
      get url, headers: support
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("view_as_unavailable")
      get url, headers: headers(super_admin, act: { sub: "user_someone_else" })
      expect(response).to have_http_status(:forbidden)
    end
  end
end
