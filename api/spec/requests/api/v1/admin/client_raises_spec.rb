# frozen_string_literal: true

require "rails_helper"

# "Raises the client asked for": staff approve or decline each raise on a
# period's payroll files. Importing waits for them (portal_payroll_imports and
# client_raises_import specs).
RSpec.describe "Raises the client asked for", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago, name: "Casey Client") }
  let(:staff) { create(:user, company: company, organization: org, role: "manager", created_at: 1.year.ago, name: "Sam Staff") }
  let(:avery) { hourly("Avery", 15) }
  let(:blake) { hourly("Blake", 16) }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:url) { "/api/v1/admin/payroll_submission_periods/2026-11-02_2026-11-15" }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    [ staff, client ].each { |user| create(:company_assignment, user: user, company: company) }
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client, company)
    as_staff
  end
  after { travel_back }

  def hourly(name, rate)
    create(:employee, company: company, first_name: name, last_name: "Sample", employment_type: "hourly", pay_rate: rate, hire_date: Date.new(2025, 1, 6))
  end

  def as_staff(user = staff, target = company)
    stub_portal_user(Api::V1::Admin::PayrollSubmissionPeriodsController, user, target)
  end

  def raise_row(person, wage, **extra) = { kind: "wage_change", employee_id: person.id, new_wage: wage, wage_unit: "hourly", effective_date: "2026-11-02" }.merge(extra)

  def send_files(*rows, **params)
    post "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15/submissions",
      params: { revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: rows.empty?, changes: rows.to_json }.merge(params)
    expect(response).to have_http_status(:created), response.body
  end

  def data = response.parsed_body.fetch("data")

  def list(**params)
    get "#{url}/raises", params: params
    expect(response).to have_http_status(:ok), response.body
    data
  end

  def row(person, from: list) = from["rows"].find { |entry| entry["employee_id"] == person.id }

  # What the page sends for a raise it shows.
  def choice(entry, **changes)
    { employee_id: entry["employee_id"], key: entry["key"], starts_on: entry["starts_on"], seen_warnings: Array(entry["warnings"]).pluck("key"),
      raise_plan_revision: entry.dig("raise_plan", "revision"),
      raise_job_ids: Array(entry.dig("raise_plan", "jobs")).select { |job| job["moves"] }.pluck("id") }.merge(changes)
  end

  def approve(*choices)
    post "#{url}/approve_raises", params: { raises: choices }, as: :json
    response.parsed_body["data"]
  end

  def decline(entry, reason)
    post "#{url}/decline_raise", params: { employee_id: entry["employee_id"], key: entry["key"], reason: reason }, as: :json
  end

  def pay(person, on: Date.new(2026, 11, 15)) = Employee.find(person.id).default_payroll_rate_on(on).to_d

  def approvals = EmployeeChangeRequest.approved.count

  it "shows each raise now and new, and approves the ones chosen through the ordinary request" do
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    shown = list
    expect(shown).to include("waiting" => 2, "can_decide" => true, "removed" => [])
    expect(row(avery, from: shown)).to include("state" => "waiting", "employee_name" => "Avery Sample", "new_pay" => "18.00", "per" => "hour",
      "starts_on" => "2026-11-02", "lower" => false)
    expect(row(avery, from: shown).dig("raise_plan", "main")).to include("from_cents" => 1500, "to_cents" => 1800)
    expect(row(avery, from: shown)).not_to have_key("refusal")

    result = approve(choice(row(avery, from: shown)))
    expect(result["results"].sole).to include("employee_id" => avery.id, "ok" => true, "message" => "Avery Sample's raise is approved.")
    expect(result["waiting"]).to eq(1)
    expect(pay(avery)).to eq(18)
    expect(pay(avery, on: Date.new(2026, 11, 1))).to eq(15)
    expect(pay(blake)).to eq(16)

    request = EmployeeChangeRequest.sole
    expect(request).to have_attributes(status: "approved", requested_by: client, reviewed_by: staff, applied_effective_on: "2026-11-02")
    submission = PayrollSubmission.sole
    expect(request.original_values["payroll_files"]).to include("period_id" => submission.payroll_submission_period_id, "submission_id" => submission.id, "revision" => 1)
    expect(request.visible_original_values).not_to have_key("payroll_files")
    expect(AuditLog.where(action: "employee_change_requests#approve", record_id: request.id, user: staff).count).to eq(1)
    expect(PortalNotificationEvent.where(event_type: "employee_change_decided", subject: request).count).to eq(1)
    expect(PortalNotificationEvent.where(event_type: "employee_change_submitted")).to be_empty
  end

  it "counts the raises still to decide in the staff list of pay periods, and only there" do
    counts = lambda do
      get "/api/v1/admin/payroll_submission_periods"
      expect(response).to have_http_status(:ok), response.body
      data.filter_map { |entry| entry["raises_waiting"] }
    end
    expect(counts.call).to eq([])
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    expect(counts.call).to eq([ 2 ])
    approve(choice(row(avery)))
    expect(counts.call).to eq([ 1 ])

    get "/api/v1/client/payroll_submission_periods"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("raises_waiting")

    other = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
    create(:company_assignment, user: staff, company: other)
    as_staff(staff, other)
    expect(counts.call).to eq([])

    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    worker = create(:user, company: company, organization: org, role: "employee")
    create(:company_assignment, user: viewer, company: company)
    [ viewer, worker ].each do |user|
      as_staff(user)
      get "/api/v1/admin/payroll_submission_periods"
      expect(response).to have_http_status(:forbidden)
    end

    as_staff
    decline(row(blake), "Not now")
    expect(counts.call).to eq([])
  end

  it "names each person whose raise isn't applied on the payroll itself, until staff decide it" do
    waiting = lambda do |user = staff, target = company|
      stub_portal_user(Api::V1::Admin::PayPeriodsController, user, target)
      get "/api/v1/admin/pay_periods/#{run.id}"
      response.parsed_body.dig("pay_period", "client_raises_waiting")
    end
    expect(waiting.call).to eq([])
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    period_id = PayrollSubmissionPeriod.sole.id
    expect(waiting.call).to contain_exactly({ "employee_id" => avery.id, "period_id" => period_id }, { "employee_id" => blake.id, "period_id" => period_id })
    approve(choice(row(avery)))
    decline(row(blake), "Not now")
    expect(waiting.call).to eq([])
  end

  it "keeps a payroll's waiting raises from clients, employees and other companies" do
    send_files(raise_row(avery, "18.00"))
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    worker = create(:user, company: company, organization: org, role: "employee")
    other = create(:company, organization: org)
    create(:company_assignment, user: viewer, company: company)
    create(:company_assignment, user: staff, company: other)
    [ [ viewer, company ], [ worker, company ], [ staff, other ] ].each do |user, target|
      stub_portal_user(Api::V1::Admin::PayPeriodsController, user, target)
      get "/api/v1/admin/pay_periods/#{run.id}"
      expect(response.status).to be_in([ 403, 404 ])
      expect(response.body).not_to include("client_raises_waiting")
    end
  end

  it "approves eleven raises in one press, and pressing again raises nobody twice" do
    people = Array.new(11) { |index| hourly("Worker#{index}", 15) }
    send_files(*people.map { |person| raise_row(person, "17.50") })
    choices = list["rows"].map { |entry| choice(entry) }
    expect(approve(*choices)["results"].pluck("ok")).to eq([ true ] * 11)
    expect(people.map { |person| pay(person) }).to all(eq(17.5))
    expect { expect(approve(*choices)["results"]).to all(include("ok" => true, "message" => "Sam Staff already approved this raise, starting Nov 2, 2026.")) }
      .not_to change { [ approvals, EmployeeCompensationChange.count, EmployeeWageRateVersion.count ] }
  end

  it "saves the others when one is refused, and says who still needs a look" do
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    shown = list
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 19), end_date: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 6))
    avery.update_columns(status: "terminated")
    results = approve(choice(row(avery, from: shown)), choice(row(blake, from: shown)))["results"]
    expect(results).to match([ a_hash_including("employee_id" => avery.id, "ok" => false, "message" => a_string_including("isn't working here right now")),
      a_hash_including("employee_id" => blake.id, "ok" => true) ])
    expect(pay(blake)).to eq(19)
    expect(EmployeeChangeRequest.where(employee: avery)).to be_empty
    expect(row(avery)).to include("state" => "waiting", "refusal" => a_string_including("isn't working here right now"))
    # Someone who left can still be declined, so the import isn't stuck.
    decline(row(avery), "They left last week")
    expect(response).to have_http_status(:ok), response.body
    expect(list["waiting"]).to eq(0)
  end

  it "refuses an approval that no longer matches what staff saw" do
    kitchen = create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true)
    create(:employee_wage_rate, employee: avery, label: "Counter", rate: 15, is_primary: false)
    send_files(raise_row(avery, "18.00"))
    entry = row(avery)
    expect(entry.dig("raise_plan", "jobs").sole).to include("label" => "Counter", "moves" => true)
    expect(approve(choice(entry, raise_plan_revision: "stale"))["results"].sole).to include("ok" => false, "message" => a_string_including("different now"))
    expect(kitchen.reload.rate).to eq(15)
    # Staff keep the second job where it is.
    expect(approve(choice(entry, raise_job_ids: []))["results"].sole).to include("ok" => true)
    expect(Employee.find(avery.id).wage_rates_on(Date.new(2026, 11, 15)).to_h { |rate| [ rate.label, rate.rate.to_i ] }).to eq("Kitchen" => 18, "Counter" => 15)
    expect(row(avery)["jobs"].sole).to include("label" => "Kitchen", "from_cents" => 1500, "to_cents" => 1800)
  end

  it "lets staff start a raise on another date, and shows what that changes" do
    send_files(raise_row(avery, "18.00"))
    entry = row(avery, from: list(starts_on: { avery.id => "2026-11-16" }))
    expect(entry).to include("starts_on" => "2026-11-16", "requested_on" => "2026-11-02")
    approve(choice(entry))
    expect(pay(avery)).to eq(15)
    expect(pay(avery, on: Date.new(2026, 11, 16))).to eq(18)
    expect(row(avery)).to include("state" => "approved", "starts_on" => "2026-11-16", "decided_by" => "Sam Staff")
  end

  it "declines with a reason the client sees beside what they sent" do
    send_files(raise_row(avery, "18.00"))
    entry = row(avery)
    decline(entry, "  ")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(EmployeeChangeRequest.count).to eq(0)

    2.times { decline(entry, "Please check the amount") }
    expect(response).to have_http_status(:ok), response.body
    expect(EmployeeChangeRequest.sole).to have_attributes(status: "rejected", review_notes: "Please check the amount")
    expect(pay(avery)).to eq(15)
    get "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15"
    expect(data.dig("submissions", 0, "changes", 0, "answer")).to eq("status" => "declined", "reason" => "Please check the amount")
    expect(data).not_to have_key("raises_waiting")
  end

  it "keeps a decision when the client sends the same raise again, and asks again when it is different" do
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    approve(*list["rows"].map { |entry| choice(entry) })
    send_files(raise_row(avery, "18.00"), raise_row(blake, "20.00"), based_on_revision: 1, notes: "Changed one")
    shown = list
    expect(shown["waiting"]).to eq(1)
    expect(row(avery, from: shown)["state"]).to eq("approved")
    expect(row(blake, from: shown)).to include("state" => "waiting", "approved_before" => { "new_pay" => "19.00", "starts_on" => "2026-11-02" })
    # The pay approved before stays until staff decide.
    expect(pay(blake)).to eq(19)
    result = approve(choice(row(blake, from: shown)))["results"].sole
    expect(result).to include("ok" => false, "message" => a_string_including("already has a pay change"))
    expect(pay(blake)).to eq(19)
  end

  it "shows a raise the client took off after approval and never undoes it" do
    send_files(raise_row(avery, "18.00"), raise_row(blake, "19.00"))
    approve(*list["rows"].map { |entry| choice(entry) })
    send_files(raise_row(blake, "19.00"), based_on_revision: 1)
    shown = list
    expect(shown["removed"].sole).to include("employee_id" => avery.id, "employee_name" => "Avery Sample", "new_pay" => "18.00", "starts_on" => "2026-11-02")
    expect(shown["waiting"]).to eq(0)
    expect(pay(avery)).to eq(18)
  end

  it "counts a raise staff already put on the person's page as done" do
    send_files(raise_row(avery, "18.00"))
    EmployeeCompensationChangeService.new(employee: avery, actor: staff, source: "manual", effective_on: Date.new(2026, 11, 2), pay_rate: 18).call!
    expect(list["waiting"]).to eq(0)
    expect(row(avery)["state"]).to eq("already_paid")
  end

  it "holds a raise while another change for that person is waiting" do
    send_files(raise_row(avery, "18.00"))
    entry = row(avery)
    EmployeeChangeRequest.create!(company: company, employee: avery, requested_by: client, request_kind: "update",
      proposed_changes: { "last_name" => "Other" }, original_values: { "last_name" => "Sample" })
    expect(row(avery)["refusal"]).to include("Another change from Casey Client is already waiting")
    expect(approve(choice(entry))["results"].sole).to include("ok" => false)
    expect(pay(avery)).to eq(15)
  end

  it "works out a paycheck already in the draft again with the new pay" do
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    item = create(:payroll_item, pay_period: run, company: company, employee: avery, employment_type: "hourly", pay_rate: 15, hours_worked: 40, overtime_hours: 0)
    item.calculate!
    expect(item.reload.gross_pay).to eq(600)
    send_files(raise_row(avery, "18.00"))
    message = approve(choice(row(avery)))["results"].sole["message"]
    expect(message).to eq("Avery Sample's raise is approved. Their paycheck was worked out again.")
    expect(item.reload).to have_attributes(pay_rate: 18, gross_pay: 720, hours_worked: 40)
    expect(PayrollCompensationImpact.recalculation_required?(item)).to be(false)
  end

  it "saves the raise and says so when the paycheck can't be worked out again" do
    item = create(:payroll_item, pay_period: run, company: company, employee: avery, employment_type: "hourly", pay_rate: 15, hours_worked: 40, overtime_hours: 0)
    send_files(raise_row(avery, "18.00"))
    allow_any_instance_of(PayrollItem).to receive(:calculate!).and_raise(ArgumentError, "No tax setup")
    message = approve(choice(row(avery)))["results"].sole["message"]
    expect(message).to eq("Avery Sample's raise is approved. Their paycheck still has the old pay. Calculate payroll again to update it.")
    expect(pay(avery)).to eq(18)
    expect(item.reload.pay_rate).to eq(15)
    expect(PayrollCompensationImpact.recalculation_required?(item)).to be(true)
  end

  it "lets staff who can't change pay see the list but not decide" do
    accountant = create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago)
    create(:company_assignment, user: accountant, company: company)
    send_files(raise_row(avery, "18.00"))
    entry = row(avery)
    as_staff(accountant)
    expect(list).to include("can_decide" => false, "waiting" => 1)
    approve(choice(entry))
    expect(response).to have_http_status(:forbidden)
    decline(entry, "No")
    expect(response).to have_http_status(:forbidden)
    expect(EmployeeChangeRequest.count).to eq(0)
  end

  describe "naming who can decide" do
    let(:accountant) { create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago, name: "Ari Accountant") }

    before do
      create(:company_assignment, user: accountant, company: company)
      send_files(raise_row(avery, "18.00"))
      as_staff(accountant)
    end

    it "gives up to three people who can change pay for this client, those assigned to it first" do
      expect(list["deciders"]).to eq("names" => [ "Sam Staff" ], "more" => false)
      %w[Bea Cam Dee].each { |name| create(:user, company: company, organization: org, role: "admin", name: "#{name} Admin") }
      expect(list["deciders"]).to eq("names" => [ "Sam Staff", "Bea Admin", "Cam Admin" ], "more" => true)
    end

    it "leaves out people who can't do it, at this firm or another" do
      elsewhere = create(:company, organization: org)
      other_manager = create(:user, company: elsewhere, organization: org, role: "manager", name: "Other Client")
      create(:company_assignment, user: other_manager, company: elsewhere)
      create(:user, company: company, organization: org, role: "admin", name: "Gone Admin", active: false)
      create(:user, company: company, organization: org, role: "admin", name: "someone@example.test")
      expired = create(:user, company: company, organization: org, role: "manager", name: "Past Manager")
      create(:company_assignment, user: expired, company: company, expires_at: 1.day.ago)
      other_firm = create(:organization)
      create(:user, company: create(:company, organization: other_firm), organization: other_firm, role: "admin", name: "Rival Admin")
      expect(list["deciders"]).to eq("names" => [ "Sam Staff" ], "more" => false)
    end

    it "includes an accountant given Client management for this client" do
      helper = create(:user, company: company, organization: org, role: "accountant", name: "Hal Helper")
      create(:company_assignment, user: helper, company: company, client_management: true, granted_by: create(:user, company: company, organization: org, role: "admin", name: "Zed Admin"))
      expect(list["deciders"]).to eq("names" => [ "Hal Helper", "Sam Staff", "Zed Admin" ], "more" => false)
    end

    it "follows a test workspace's own access, for the names and for the buttons" do
      company.update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox", migration_rehearsal_status: "ready",
        migration_source_company_id: create(:company, organization: org).id)
      CompanyAssignment.where(user_id: [ staff.id, accountant.id ]).update_all(workspace_access_level: "operator")
      create(:user, company: company, organization: org, role: "admin", name: "Bea Admin")
      lead = create(:user, company: create(:company, organization: org), organization: org, role: "manager", name: "Wes Lead")
      CompanyAssignment.new(user: lead, company: company, workspace_access_level: "workspace_admin").save!
      expect(list).to include("can_decide" => false, "deciders" => { "names" => [ "Wes Lead", "Bea Admin" ], "more" => false })

      as_staff(staff.reload)
      expect(list).to include("can_decide" => false, "deciders" => { "names" => [ "Wes Lead", "Bea Admin" ], "more" => false })
      approve(choice(row(avery)))
      expect(response).to have_http_status(:forbidden)
      as_staff(lead)
      expect(list).to include("can_decide" => true)
    end

    it "takes no more lookups for a bigger firm" do
      lookups = lambda do
        count = 0
        counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { PayrollSubmissions::RaiseDeciders.for(Company.find(company.id)) }
        count
      end
      few = lookups.call
      elsewhere = create(:company, organization: org)
      6.times do |i|
        other = create(:user, company: elsewhere, organization: org, role: "manager", name: "Al Manager #{i}")
        create(:company_assignment, user: other, company: elsewhere)
        plain = create(:user, company: elsewhere, organization: org, role: "accountant", name: "Al Accountant #{i}")
        create(:company_assignment, user: plain, company: company)
        create(:user, company: company, organization: org, role: "admin", name: "Al Admin #{i}")
      end
      expect(lookups.call).to eq(few)
      expect(list["deciders"]).to eq("names" => [ "Sam Staff", "Al Admin 0", "Al Admin 1" ], "more" => true)
    end

    it "says nothing once decided, or to someone who can decide" do
      as_staff
      entry = row(avery)
      expect(list).not_to have_key("deciders")
      decline(entry, "Not yet")
      as_staff(accountant)
      after = list
      expect(after["waiting"]).to eq(0)
      expect(after).not_to have_key("deciders")
    end

    it "never reaches a client, a view-only client, an employee or another firm" do
      other_org = create(:organization)
      outsider = create(:user, company: create(:company, organization: other_org), organization: other_org, role: "admin")
      viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
      worker = create(:user, company: company, organization: org, role: "employee")
      create(:company_assignment, user: viewer, company: company)
      [ client, viewer, worker ].each do |user|
        as_staff(user)
        get "#{url}/raises"
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("Sam Staff")
      end
      as_staff(outsider, outsider.company)
      get "/api/v1/admin/payroll_submission_periods/#{PayrollSubmissionPeriod.sole.id}/raises"
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Sam Staff")
      [ client, viewer ].each do |user|
        stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, user, company)
        get "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15"
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("deciders")
      end
    end
  end

  it "keeps the list from clients, employees and other companies" do
    send_files(raise_row(avery, "18.00"))
    entry = row(avery)
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    worker_login = create(:user, company: company, organization: org, role: "employee")
    [ client, viewer, worker_login ].each do |user|
      as_staff(user)
      get "#{url}/raises"
      expect(response).to have_http_status(:forbidden)
      approve(choice(entry))
      expect(response).to have_http_status(:forbidden)
      decline(entry, "No")
      expect(response).to have_http_status(:forbidden)
    end
    other = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
    create(:company_assignment, user: staff, company: other)
    as_staff(staff, other)
    saved = "/api/v1/admin/payroll_submission_periods/#{PayrollSubmissionPeriod.sole.id}"
    get "#{saved}/raises"
    expect(response).to have_http_status(:not_found)
    post "#{saved}/approve_raises", params: { raises: [ choice(entry) ] }, as: :json
    expect(response).to have_http_status(:not_found)
    post "#{saved}/decline_raise", params: { employee_id: avery.id, key: entry["key"], reason: "No" }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(pay(avery)).to eq(15)
  end
end
