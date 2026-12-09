# frozen_string_literal: true

require "rails_helper"

RSpec.describe "C-03 Payroll Run Board committed-run fulfillment rows", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:path) { "/api/v1/admin/client_inbox/run_board" }
  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, name: "Alpha Reef Bakery") }
  let(:admin) { create(:user, company: company, organization: org, role: "org_admin", platform_owner: false, created_at: 1.year.ago) }
  let(:preparer) { create(:user, company: company, organization: org, role: "accountant", name: "Morgan Preparer") }
  let(:actor_ref) { { user: admin } }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  before do
    ref = actor_ref
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(ref[:user].id) }
  end

  def board
    get path, headers: { "X-Company-Id" => "999999" }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def firm_ops_on!(target)
    CompanyModuleSwitch.create!(company: target, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  # A committed run with a paper paycheck, its four steps, and optional
  # custom checklist items.
  def committed_run!(target, pay_date: Date.new(2026, 12, 4), items: 0)
    period = create(:pay_period, :committed, company: target, start_date: pay_date - 19, end_date: pay_date - 6, pay_date: pay_date)
    create(:payroll_item, company: target, pay_period: period, employee: create(:employee, company: target), net_pay: 400)
    activations = { ModuleSwitch::FIRM_OPS_KEY => true }
    FulfillmentSteps::Generator.generate!(pay_period: period, company: target, activations: activations, actor: admin)
    items.times do |index|
      PayPeriodCustomChecklistItem.create!(company: target, pay_period: period, item_key: "company_item_#{index}",
        label: "Close-out item #{index + 1}", category: "other", position: index, due_on: pay_date + 3)
    end
    period
  end

  def steps(period)
    PayPeriodFulfillmentStep.where(pay_period_id: period.id).index_by(&:step_key)
  end

  def row_for(body, period)
    body.fetch("data").find { |row| row["pay_period_id"] == period.id }
  end

  it "lists a committed run with open steps, combined progress, the active step owner and an overdue step blocker" do
    firm_ops_on!(company)
    period = committed_run!(company, items: 2)
    run_steps = steps(period)
    run_steps["prep_tax_checks"].update_columns(status: "done", completed_at: Time.current)
    run_steps["drop_tax_checks"].update_columns(status: "done", completed_at: Time.current)
    run_steps["prep_payroll_checks"].update_columns(assigned_to_id: preparer.id)
    PayPeriodCustomChecklistItem.find_by!(pay_period_id: period.id, item_key: "company_item_0")
      .update_columns(status: "completed", completed_at: Time.current, completed_by_id: admin.id, completed_by_name: "Sample Admin")

    row = row_for(board, period)

    expect(row).to include("source" => "committed", "stage" => "payroll_checks_pending", "next_owner" => "cornerstone",
      "key" => "pay_period:#{period.id}", "pay_date" => "2026-12-04", "overdue" => true)
    expect(row.dig("fulfillment", "progress")).to include("done" => 3, "applicable" => 6, "label" => "3 of 6",
      "complete" => false, "open_step_count" => 2, "open_item_count" => 1)
    expect(row.dig("fulfillment", "active_step")).to include("step_key" => "prep_payroll_checks",
      "assigned_to" => { "id" => preparer.id, "name" => "Morgan Preparer" }, "due_on" => "2026-12-04")
    expect(row.dig("fulfillment", "earliest_due_on")).to eq("2026-12-04")
    expect(row["blockers"]).to include(a_hash_including("kind" => "overdue_fulfillment_step", "count" => 2, "overdue" => true,
      "due_on" => "2026-12-04"))
    expect(row.dig("links", "primary")).to eq("/companies/#{company.id}/pay-runs/#{period.id}/checks")
  end

  it "counts not-applicable steps out of the denominator and reports blocked steps" do
    firm_ops_on!(company)
    period = committed_run!(company, pay_date: Date.new(2026, 12, 11), items: 2)
    run_steps = steps(period)
    run_steps["prep_tax_checks"].update_columns(status: "not_applicable")
    run_steps["drop_tax_checks"].update_columns(status: "not_applicable")
    run_steps["prep_payroll_checks"].update_columns(status: "blocked", blocker_reason: "Check stock is out")

    body = board
    row = row_for(body, period)

    expect(row.dig("fulfillment", "progress")).to include("done" => 0, "applicable" => 4, "label" => "0 of 4")
    expect(row["blockers"]).to contain_exactly(a_hash_including("kind" => "blocked_fulfillment_step",
      "label" => "Blocked: Prepare payroll checks", "severity" => "warning"))
    expect(row["overdue"]).to be(false)
    expect(row.dig("fulfillment", "active_step", "assigned_to")).to be_nil
    expect(body["summary"]).to include("fulfillment_count" => 1, "fulfillment_overdue_count" => 0, "unassigned_count" => 1)
    expect(body.dig("meta", "stages")).to include("tax_checks_pending", "payroll_checks_pending", "delivery_pending", "checklist_pending")
  end

  it "keeps a run with only custom items open and clears it once every applicable step and item is done" do
    firm_ops_on!(company)
    period = committed_run!(company, items: 1)
    steps(period).each_value { |step| step.update_columns(status: "done", completed_at: Time.current) }

    body = board
    row = row_for(body, period)
    expect(row).to include("stage" => "checklist_pending")
    expect(body["summary"]).to include("fulfillment_count" => 1, "unassigned_count" => 0)
    expect(row.dig("fulfillment", "progress")).to include("label" => "4 of 5")
    expect(row.dig("fulfillment", "active_step")).to be_nil

    PayPeriodCustomChecklistItem.where(pay_period_id: period.id)
      .update_all(status: "completed", completed_at: Time.current, completed_by_id: admin.id, completed_by_name: "Sample Admin")
    expect(row_for(board, period)).to be_nil
  end

  it "leaves out voided, older and step-less committed runs, and keeps demo runs out of the counters" do
    firm_ops_on!(company)
    voided = committed_run!(company)
    voided.update_columns(correction_status: "voided", voided_at: Time.current)
    old = committed_run!(company, pay_date: Date.new(2026, 9, 18))
    old.update_columns(committed_at: Time.zone.local(2026, 9, 17, 12))
    stepless = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14),
      pay_date: Date.new(2026, 11, 20))
    demo = create(:company, organization: org, name: "Demo Harbor Finch", demo: true)
    create(:company_assignment, user: admin, company: demo)
    firm_ops_on!(demo)
    demo_run = committed_run!(demo)

    body = board

    ids = body.fetch("data").pluck("pay_period_id")
    expect(ids).not_to include(voided.id, old.id, stepless.id)
    expect(row_for(body, demo_run)).to include("is_demo" => true, "overdue" => true)
    expect(body["summary"]).to include("fulfillment_count" => 0, "fulfillment_overdue_count" => 0, "overdue_count" => 0)
  end

  it "keeps company-wide statutory deposit blockers on the uncommitted row only, so blocked_count counts the company once" do
    firm_ops_on!(company)
    draft = create(:pay_period, company: company, status: "draft", start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
      pay_date: Date.new(2026, 12, 18))
    committed = committed_run!(company, pay_date: Date.new(2026, 12, 11))
    overdue = { active: true, status: "overdue", overdue_count: 2, open_count: 2, undated_count: 0, next_due_on: nil }
    allow_any_instance_of(FirmPayrollRunBoard::TaxDepositStatus).to receive(:by_company).and_return(company.id => overdue)

    body = board

    expect(row_for(body, draft)["blockers"].pluck("kind")).to include("tax_deposit_overdue")
    committed_row = row_for(body, committed)
    expect(committed_row["blockers"]).to eq([])
    expect(committed_row.dig("tax_deposits", "status")).to eq("overdue")
    expect(body["summary"]).to include("blocked_count" => 1, "fulfillment_count" => 1)

    steps(committed)["prep_tax_checks"].update_columns(status: "blocked", blocker_reason: "Waiting on signer")
    body = board
    expect(row_for(body, committed)["blockers"].pluck("kind")).to eq([ "blocked_fulfillment_step" ])
    expect(body["summary"]["blocked_count"]).to eq(2)
  end

  it "never names a step owner from outside the company's current organization" do
    firm_ops_on!(company)
    period = committed_run!(company)
    steps(period)["prep_tax_checks"].update_columns(assigned_to_id: preparer.id)
    new_org = create(:organization)
    company.update_columns(organization_id: new_org.id)
    new_admin = create(:user, organization: new_org, company: company, role: "org_admin", platform_owner: false)
    actor_ref[:user] = new_admin

    body = board
    row = row_for(body, period)

    expect(row.dig("fulfillment", "active_step", "assigned_to")).to eq("id" => preparer.id, "name" => nil)
    expect(response.body).not_to include("Morgan Preparer")
  end

  it "uses the same number of queries for one company's committed runs as for several" do
    counter_for = lambda do
      count = 0
      counter = lambda do |*, payload|
        count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) ||
          payload[:sql].match?(/\A\s*(SAVEPOINT|RELEASE|ROLLBACK|BEGIN|COMMIT|SET)/i)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { board }
      count
    end
    busy = lambda do |name|
      target = create(:company, organization: org, name: name)
      firm_ops_on!(target)
      period = committed_run!(target, items: 1)
      steps(period)["prep_tax_checks"].update_columns(assigned_to_id: admin.id)
      committed_run!(target, pay_date: Date.new(2026, 11, 20))
    end

    busy.call("Query One Foods")
    board
    one = counter_for.call
    busy.call("Query Two Foods")
    busy.call("Query Three Foods")
    payload = board
    three = counter_for.call

    expect(payload.dig("summary", "fulfillment_count")).to eq(6)
    expect(three).to eq(one)
  end
end
