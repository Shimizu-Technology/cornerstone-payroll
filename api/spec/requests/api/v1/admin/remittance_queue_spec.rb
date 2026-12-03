# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff remittance queue", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company:, role: "accountant", platform_owner: false) }
  let(:operator) { create(:user, company:, role: "org_admin") }
  let(:path) { "/api/v1/admin/remittance_queue" }
  let(:authority) { PayrollLiabilityPostingService::RETIREMENT_ADMINISTRATOR }
  let(:drt) { PayrollLiabilityPostingService::GUAM_DRT }

  around { |example| travel_to(Time.utc(2026, 12, 30, 2)) { example.run } }

  before do
    staff = actor
    allow_any_instance_of(Api::V1::Admin::RemittanceQueueController).to receive(:current_user) { User.find(staff.id) }
    create(:company_assignment, user: actor, company: company)
  end

  def activate(target, queue: true, recording: false)
    create(:company_pay_schedule, company: target, confirmed_by: operator)
    CompanyModuleSwitch.create!(company: target, key: RemittanceEstimateReadiness::KEY, turned_on_at: Time.current,
      turned_on_by: operator, checks: [ { "key" => "earlier_terms", "recipients" => { authority => "no_earlier_term" } } ])
    if recording
      CompanyModuleSwitch.create!(company: target, key: RemittanceSettlement::SWITCH_KEY,
        turned_on_at: Time.current, turned_on_by: operator)
    end
    CompanyModuleSwitch.create!(company: target, key: RemittanceQueueQuery::SWITCH_KEY,
      turned_on_at: Time.current, turned_on_by: operator) if queue
  end

  def post_run(target = company, date: "2026-12-20", post: true, **amounts)
    payday = Date.iso8601(date)
    period = create(:pay_period, :committed, company: target, start_date: payday - 19,
      end_date: payday - 5, pay_date: payday)
    create(:payroll_item, company: target, pay_period: period, employee: create(:employee, company: target),
      gross_pay: 1_000, net_pay: 850, **amounts)
    PayrollLiabilityPostingService.post!(pay_period: period, actor: operator) if post
    period
  end

  def get_queue(params = {})
    get path, params: params, headers: { "X-Company-Id" => "999999" }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def pay(period, category, amount, proof: false)
    target = period.company
    entry = period.payroll_liability_postings.source_postings.sole.entries.find_by!(category:)
    check = create(:non_employee_check, company: target, payable_to: entry.authority, check_type: "other",
      amount:, payment_method: "ach", confirmation_number: "QA-ACH", paid_at: Time.current, paid_by: operator)
    PayrollLiabilityCheckAllocation.create!(company: target, payroll_liability_entry: entry, non_employee_check: check, amount:)
    return unless proof

    settlement = record_settlement(period, entry, amount)
    RemittanceSettlementApplication.create!(company: target, settlement:, non_employee_check: check, amount:, state: "active")
    WageDeliveryAttestation.create!(company: target, pay_period: period, delivered_on: period.pay_date,
      basis: "client_confirmation", attested_by: operator, module_switch: settlement.module_switch)
  end

  def record_settlement(period, entry, amount)
    target = period.company
    RemittanceSettlement.create!(company: target, authority: entry.authority, amount:, payer: "client", payer_name: "Example Client",
      method: "ach", evidence_kind: "electronic_confirmation", date_attested_by: operator, recorded_by: operator,
      settled_on: Time.current.to_date, reference: "QA-REF", idempotency_key: SecureRandom.uuid,
      intended_allocation: [ { pay_period_id: period.id, category: entry.category, amount: } ],
      module_switch: CompanyModuleSwitch.open.find_by!(company: target, key: RemittanceSettlement::SWITCH_KEY))
  end

  it "restricts rows, coverage and counts to accessible live companies with the switch open" do
    activation = activate(company)
    off = create(:company, organization: company.organization)
    inaccessible = create(:company, organization: company.organization)
    demo = create(:company, organization: company.organization, demo: true)
    create(:company_assignment, user: actor, company: off)
    create(:company_assignment, user: actor, company: demo)
    activate(off, queue: false)
    activate(inaccessible, recording: true)
    activate(demo, recording: true)
    [ company, off, inaccessible, demo ].each do |target|
      post_run(target, retirement_payment: 100)
      post_run(target, date: "2026-12-05", post: false, retirement_payment: 50)
    end

    body = get_queue
    expect(body.fetch("data").sole).to include("company_id" => company.id, "status" => "unpaid")
    expect(body.fetch("coverage").sole).to include("company_id" => company.id, "total" => 2, "missing" => 1)
    expect(body.fetch("counts")).to eq("confirmed_overdue" => 0, "paid_after_estimate" => 0,
      "estimate_passed_no_record" => 1, "delivery_date_unverified" => 1, "payment_date_unverified" => 1, "posting_missing" => 1)

    ModuleSwitch.turn_off!(company, RemittanceQueueQuery::SWITCH_KEY, actor: operator, expected_id: activation.id, reason: "Synthetic pause")
    get path
    expect(response).to have_http_status(:not_found)
    get "#{path}/availability"
    expect(response.parsed_body).to eq("available" => false)
  end

  it "counts confirmed overdue, paid after estimate and dates without evidence separately" do
    activate(company, recording: true)
    overdue = post_run(date: "2026-12-05", retirement_payment: 100)
    PayrollLiabilityObligationDueDate.create!(pay_period: overdue, company:, authority:, due_date: "2026-12-17", updated_by: operator)
    paid = post_run(date: "2026-12-20", retirement_payment: 100)
    pay(paid, "retirement_employee", 100, proof: true)
    legacy = post_run(date: "2026-11-20", retirement_payment: 100)
    pay(legacy, "retirement_employee", 100)
    record_settlement(overdue, overdue.payroll_liability_postings.source_postings.sole.entries.sole, 25)

    recording_off = create(:company, organization: company.organization)
    create(:company_assignment, user: actor, company: recording_off)
    activate(recording_off, recording: true)
    retained = post_run(recording_off, retirement_payment: 100)
    record_settlement(retained, retained.payroll_liability_postings.source_postings.sole.entries.sole, 50)
    pay(retained, "retirement_employee", 30)
    activation = CompanyModuleSwitch.open.find_by!(company: recording_off, key: RemittanceSettlement::SWITCH_KEY)
    close_actor = create(:user, company: recording_off, role: "org_admin")
    ModuleSwitch.turn_off!(recording_off, RemittanceSettlement::SWITCH_KEY, actor: close_actor, expected_id: activation.id, reason: "Synthetic pause")

    body = get_queue
    expect(body.fetch("counts")).to eq("confirmed_overdue" => 1, "paid_after_estimate" => 1,
      "estimate_passed_no_record" => 2, "delivery_date_unverified" => 3, "payment_date_unverified" => 3,
      "posting_missing" => 0, "unapplied_settlements" => 1, "payer_unknown" => 1)
    expect(body.fetch("data").select { |row| row["status"] == "overdue" }.pluck("pay_period_id")).to eq([ overdue.id ])
    expect(body.fetch("data").find { |row| row["pay_period_id"] == paid.id }).to include(
      "wage_delivery" => hash_including("state" => "attested"), "remittance" => hash_including("state" => "attested"))
  end

  it "includes old open obligations and recent paid obligations with a signed cursor and no duplicates" do
    activate(company)
    open = post_run(date: "2026-08-20", retirement_payment: 100)
    old_paid = post_run(date: "2026-09-30", retirement_payment: 100)
    recent_paid = post_run(date: "2026-10-01", retirement_payment: 100)
    pay(old_paid, "retirement_employee", 100)
    pay(recent_paid, "retirement_employee", 100)

    first = get_queue(per_page: 1)
    expect(first.fetch("data").sole.fetch("pay_period_id")).to eq(recent_paid.id)
    cursor = first.dig("meta", "next_cursor")
    expect(cursor).to be_present
    second = get_queue(cursor:, per_page: 1)
    expect(second.fetch("data").sole.fetch("pay_period_id")).to eq(open.id)
    expect(second.dig("meta", "next_cursor")).to be_nil
    expect(second.fetch("counts")).to eq(first.fetch("counts"))
    get path, params: { cursor: "tampered-#{cursor}" }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "compares recorded Form 500 and Payroll payments on the DRT row in both directions without writing either record" do
    activate(company)
    form_higher = post_run(date: "2026-12-20", withholding_tax: 100, retirement_payment: 50)
    payroll_higher = post_run(date: "2026-12-05", withholding_tax: 100)
    filings = [ [ form_higher, 90 ], [ payroll_higher, 40 ] ].map do |period, amount|
      Form500Filing.create!(company:, pay_period: period, status: "paid", payment_amount: amount, fields: { notes: "Synthetic" })
    end
    pay(form_higher, "guam_income_tax_withheld", 60)
    pay(payroll_higher, "guam_income_tax_withheld", 90)
    before = [ filings.map(&:attributes), NonEmployeeCheck.order(:id).map(&:attributes) ]

    rows = get_queue.fetch("data")
    comparisons = rows.select { |row| row["authority"] == drt }.index_by { |row| row["pay_period_id"] }
    expect(comparisons.fetch(form_higher.id).fetch("form_500_comparison")).to include(
      "state" => "form_500_higher", "form_500_paid_amount" => 90, "payroll_paid_amount" => 60)
    expect(comparisons.fetch(payroll_higher.id).fetch("form_500_comparison")).to include(
      "state" => "payroll_higher", "form_500_paid_amount" => 40, "payroll_paid_amount" => 90)
    expect(rows.find { |row| row["authority"] == authority }).not_to have_key("form_500_comparison")
    expect([ filings.map { |filing| filing.reload.attributes }, NonEmployeeCheck.order(:id).map(&:attributes) ]).to eq(before)
  end

  it "returns a retryable 503 when the firm-wide pass runs past its time budget" do
    activate(company)
    post_run(retirement_payment: 100)
    stub_const("RemittanceQueueQuery::TIME_BUDGET_SECONDS", -1)

    get path, headers: { "X-Company-Id" => "999999" }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => "The remittance queue took too long to load. Try again.")
  end
end
