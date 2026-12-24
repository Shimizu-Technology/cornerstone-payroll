# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff page reads", type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company:, organization: company.organization, role: "admin") }
  let(:employee) { create(:employee, company:) }
  let(:queries) { [] }

  before do
    [ Api::V1::Admin::PayrollHistoryController, Api::V1::Admin::PayPeriodsController, Api::V1::Admin::EmployeesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
      allow_any_instance_of(controller).to receive(:current_user_id).and_return(actor.id)
    end
  end

  def read(path)
    record = lambda do |*, payload|
      queries << payload[:sql] unless payload[:cached] || payload[:name].in?(%w[SCHEMA TRANSACTION])
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { get "/api/v1/admin/#{path}" }
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def period_at(index, *traits)
    start = Date.new(2026, 1, 1) + index * 14
    create(:pay_period, *traits, company:, start_date: start, end_date: start + 13, pay_date: start + 18)
  end

  def flagged_item(period, worker: employee, **attrs)
    create(:payroll_item, company:, pay_period: period, employee: worker, gross_pay: BigDecimal("123.45"), net_pay: BigDecimal("98.76"),
      tax_rule_snapshot: { annual_fica_context: { history_review_open: true, note: "Check the opening balance" } }, **attrs)
  end

  it "batches history warnings while preserving each run's own deductions, FICA notes and workweek" do
    periods = 6.times.map { |i| period_at(i, :committed) } + [ period_at(6, :voided), period_at(7), period_at(8) ]
    periods.each do |period|
      flagged_item(period, worker: create(:employee, company:), custom_columns_data: { requested_loan_deduction: 5 })
    end
    # Some runs have no saved workweek. One uses a saved week outside its range.
    week = CompanyWorkweek.create!(company:, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", effective_on: periods[3].start_date,
      confirmed_by: actor, confirmed_at: Time.current, notes: "Confirmed for history")
    periods.first.update_column(:company_workweek_id, week.id)
    expected = periods.to_h { |period| [ period.id, period.reload.compliance_warnings ] }
    create(:pay_period, :committed, company: create(:company))

    data = read("payroll_history?per_page=50").fetch("data")

    expect(data.to_h { |row| [ row.fetch("id"), row.fetch("compliance_warnings") ] }).to eq(expected)
    expect(data.first).to include("total_gross" => 123.45, "total_net" => 98.76, "employee_count" => 1)
    expect(data.first.fetch("compliance_warnings").join).to include("Loan requested", "Check the opening balance")
    expect(data.find { |row| row["id"] == periods[6].id }).to include("employee_count" => 0, "compliance_warnings" => [])
    expect(queries.grep(/FROM "company_workweeks"/).size).to be <= 2
    expect(queries.grep(/FROM "payroll_items"/).size).to be <= 2
    expect(queries.grep(/FROM "payroll_review_packages"/).join).not_to include("calculation_snapshot", "source_manifest", ".*")
    expect(queries.size).to be <= 23
  end

  it "loads checks once and groups earlier checks by employee for the same statement YTD" do
    workers = [ employee, create(:employee, company:) ]
    4.times do |i|
      period = period_at(i, :committed)
      workers.each_with_index do |worker, j|
        flagged_item(period, worker:, gross_pay: BigDecimal("101.23") + j, net_pay: BigDecimal("89.12") + i)
      end
    end
    current = period_at(4, :committed)
    items = workers.map { |worker| flagged_item(current, worker:) }
    expected = items.to_h { |item| [ item.id, PayrollStatementYtdSources.new(item).totals ] }

    run = read("pay_periods/#{current.id}").fetch("pay_period")

    expect(run.fetch("annual_fica_review")).to eq(current.annual_fica_review.as_json)
    expect(run.fetch("payroll_items").pluck("id")).to match_array(expected.keys)
    run.fetch("payroll_items").each do |row|
      totals = expected.fetch(row["id"])
      expect(row.fetch("ytd_gross").to_d).to eq(totals.fetch(:gross))
      expect(row.fetch("ytd_net").to_d).to eq(totals.fetch(:net))
    end
    expect(queries.grep(/SELECT "payroll_items"\.\* FROM "payroll_items"/).size).to eq(1)
    expect(queries.grep(/SUM\("payroll_items"\."gross_pay"\).*GROUP BY "payroll_items"\."employee_id"/).size).to eq(1)
    expect(queries.grep(/FROM "payroll_bridge_overlap_decisions"/)).to be_empty
  end

  it "names a W-4 the worker sent that staff haven't applied, so the overview doesn't look stale" do
    expect(read("employees/#{employee.id}").fetch("data")["pending_w4_review"]).to be_nil

    request = EmployeeChangeRequest.new(company:, employee:, requested_by: actor, request_kind: "w4",
      proposed_changes: { "filing_status" => "married", "received_on" => "2026-12-20" }, original_values: {})
    request.save!(validate: false)

    data = read("employees/#{employee.id}").fetch("data")
    expect(data["pending_w4_review"]).to eq("id" => request.id, "received_on" => "2026-12-20")
    expect(data.fetch("filing_status")).not_to eq("married")

    request.update_columns(status: EmployeeChangeRequest.statuses.fetch("approved"))
    expect(read("employees/#{employee.id}").fetch("data")["pending_w4_review"]).to be_nil
  end

  it "dates a pending W-4 with no received date by its Guam day, even early in the morning" do
    # 08:30 ChST on Dec 21 is still Dec 20 in UTC.
    early = Time.find_zone("Pacific/Guam").local(2026, 12, 21, 8, 30)
    request = EmployeeChangeRequest.new(company:, employee:, requested_by: actor, request_kind: "w4",
      proposed_changes: { "filing_status" => "married" }, original_values: {}, created_at: early)
    request.save!(validate: false)
    expect(early.utc.to_date).to eq(Date.new(2026, 12, 20))

    expect(read("employees/#{employee.id}").fetch("data")["pending_w4_review"]).to eq("id" => request.id, "received_on" => "2026-12-21")
  end

  it "announces the upcoming W-4 payroll will use when a same-date correction supersedes the scheduled one" do
    today = PayrollBusinessClock.today
    base = EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
    change = lambda do |reason, attributes|
      EmployeeW4ElectionChangeService.new(employee:, actor:, source: "staff", reason:, attributes: base.merge(attributes)).call!
    end
    change.call("Initial W-4", filing_status: "single", w4_effective_on: Date.new(2024, 1, 1))
    change.call("New W-4", filing_status: "married", w4_effective_on: today + 10)
    change.call("Correct filing status", filing_status: "head_of_household", w4_effective_on: today + 10)
    employee.reload
    scheduled = employee.employee_w4_elections.find_by!(effective_on: today + 10, filing_status: "married")
    expect(employee.employee_w4_elections.where(effective_on: today + 10).count).to eq(2)
    expect(employee.w4_election_on(today + 10).filing_status).to eq("head_of_household")

    upcoming = read("employees/#{employee.id}").fetch("data").fetch("upcoming_w4_election")

    expect(upcoming).to include("filing_status" => "head_of_household", "effective_on" => (today + 10).iso8601)
    expect(upcoming["id"]).not_to eq(scheduled.id)
  end

  it "loads status authors together and reuses the histories for current and upcoming elections" do
    events = 6.times.map do |i|
      author = create(:user, company:, organization: company.organization, role: "admin", name: "Operator #{i}")
      active = i.odd?
      employee.employee_status_events.create!(company:, actor: author, source: "operator", effective_date: Date.new(2025, 1, 1) + i,
        event_type: active ? "reactivated" : "deactivated", previous_status: active ? "inactive" : "active",
        resulting_status: active ? "active" : "inactive")
    end
    today = PayrollBusinessClock.today
    EmployeeW4ElectionChangeService.new(employee:, actor:, source: "employee_creation", reason: "Initial W-4",
      attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
        .merge(w4_effective_on: Date.new(2024, 1, 1))).call!
    elections = [ today - 30, today + 15 ].map do |date|
      employee.employee_retirement_elections.create!(company:, created_by: actor, effective_on: date, participating: true,
        traditional_rate: 0.05, source: "staff", reason: "Signed election")
    end

    data = read("employees/#{employee.id}").fetch("data")

    expect(data.fetch("status_history").pluck("actor_name")).to eq(events.reverse.map { |event| event.actor.name })
    expect(data.dig("current_w4_election", "id")).to eq(employee.reload.w4_election_on(today).id)
    expect(data.dig("current_w4_election", "created_by_name")).to eq(actor.name)
    expect(data.fetch("retirement_elections").pluck("id")).to eq(elections.reverse.map(&:id))
    expect(data.dig("current_retirement_election", "id")).to eq(elections.first.id)
    expect(data.dig("upcoming_retirement_election", "id")).to eq(elections.last.id)
    expect(queries.grep(/FROM "users"/).size).to be <= 3
    expect(queries.grep(/FROM "employee_w4_elections"/).size).to eq(1)
    expect(queries.grep(/FROM "employee_retirement_elections"/).size).to eq(1)
  end
end
