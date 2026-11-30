# frozen_string_literal: true

require "rails_helper"

RSpec.describe RemittanceEstimateProjection do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: "2026-12-01",
      end_date: "2026-12-15", pay_date: "2026-12-20")
  end
  let(:worker) { create(:employee, company: company) }
  let(:item) do
    create(:payroll_item, company: company, pay_period: period, employee: worker, gross_pay: 1_000,
      net_pay: 900, retirement_payment: 100, employer_retirement_match: 50, payment_delivery_method: "direct_deposit")
  end
  let(:authority) { PayrollLiabilityPostingService::RETIREMENT_ADMINISTRATOR }
  let(:terms) { { authority => "no_earlier_term" } }
  let(:reader) { nil }
  let(:delivery) { {} }
  let(:payments) { {} }
  let(:reader_double) do
    instance_double(RemittanceEvidenceReader, wage_delivery: delivery, remittance_dates: payments)
  end
  let(:estimate) { Date.new(2026, 12, 25) }

  around { |example| travel_to(Time.utc(2026, 12, 30, 2)) { example.run } }

  before do
    CompanyPaySchedule.create!(company: company, effective_on: "2026-01-01", frequency: "semimonthly",
      period_rule: "semimonthly", pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor,
      confirmed_at: Time.current, notes: "Synthetic confirmation")
    item
    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
  end

  def projection
    center = PayrollLiabilityCenterService.new(company: company).call
    described_class.new(company: company, center: center, recipient_reviews: terms, reader: reader).call
  end

  def row
    projection.fetch(:rows).find { |entry| entry[:authority] == authority }
  end

  def allocate(amount:, paid: true, category: "retirement_employee")
    check = create(:non_employee_check, company: company, amount: amount, payment_date: "2026-12-29",
      payment_method: "ach", confirmation_number: "EXAMPLE-REF", paid_at: (Time.current if paid), paid_by: (actor if paid))
    PayrollLiabilityCheckAllocation.create!(company: company, amount: amount, non_employee_check: check,
      payroll_liability_entry: company.payroll_liability_entries.find_by!(category: category))
  end

  def record_delivery(date = "2026-12-20")
    DirectDepositPaymentConfirmation.create!(payroll_item: item, user: actor, settled_on: date, bank_reference: "EXAMPLE-BANK")
  end

  def dated(date, state: "verified")
    { state: state, date: Date.iso8601(date) }
  end

  it "matches the shared contract with a confirmed schedule, separate employer dollars and default reader" do
    record_delivery
    type = company.deduction_types.create!(name: "Example union dues", category: "post_tax", sub_category: "other")
    item.payroll_item_deductions.create!(deduction_type: type, label: type.name, amount: 15, category: type.category)
    contract = JSON.parse(Rails.root.join("../docs/contracts/fixtures/remittance_estimate.v1.json").read)
      .fetch("remittance_estimates")
    actual = JSON.parse(projection.to_json)
    contract.fetch("rows").first.merge!("pay_period_id" => period.id, "authority" => authority)

    expect(actual).to eq(contract)
  end

  it "uses the capped wage-due basis for a Dec 24 payday" do
    company.company_pay_schedules.sole.update!(pay_date_offset_days: 9)
    expect(row).to include(scheduled_payday: Date.new(2026, 12, 24), wage_due_on: Date.new(2026, 12, 22),
      estimated_latest_on: Date.new(2026, 12, 27), basis_label: "Estimated from the latest lawful payday")
    expect(RemittanceEstimateReadiness.new(company: company).status).to include(statutory_cap_warning: true)
  end

  it "notes a pay date after the schedule without moving the estimate" do
    period.update_columns(pay_date: Date.new(2026, 12, 26))
    expect(row).to include(estimated_latest_on: estimate)
    expect(row.fetch(:flags)).to include("pay_date_after_scheduled_payday")
  end

  %w[needs_confirmation manual missing].each do |kind|
    it "requires review for a #{kind} schedule" do
      schedule = company.company_pay_schedules.sole
      case kind
      when "manual" then schedule.update!(pay_date_rule: "manual")
      when "missing" then schedule.update!(effective_on: "2027-01-01")
      else schedule.update!(confirmation_status: kind)
      end
      expect(row).to include(estimated_latest_on: nil, review_reasons: [ "schedule_unconfirmed" ])
    end
  end

  %w[final correction bonus commission off_cycle_tips adjustment].each do |purpose|
    it "does not project a date for a #{purpose} run" do
      period.update_columns(run_purpose: purpose, includes_base_salary: purpose != "off_cycle_tips")
      expect(row).to include(estimated_latest_on: nil, review_reasons: [ "non_regular_run" ])
    end
  end

  it "does not project a date for a supplemental cycle" do
    period.update_columns(cycle: "supplemental")
    expect(row).to include(estimated_latest_on: nil, review_reasons: [ "non_regular_run" ])
  end

  it "holds earlier and unreviewed recipient terms for review" do
    terms[authority] = "earlier_term_applies"
    expect(row).to include(estimated_latest_on: nil, review_reasons: [ "earlier_term_applies" ])
    terms.clear
    expect(row).to include(estimated_latest_on: nil, review_reasons: [ "recipient_terms_unreviewed" ])
  end

  it "detects a termination event even if the employee has returned" do
    EmployeeStatusEvent.create!(company: company, employee: worker, event_type: "terminated", source: "operator",
      previous_status: "active", resulting_status: "terminated", effective_date: "2026-12-19")
    expect(row).to include(estimated_latest_on: nil, review_reasons: [ "possible_final_wages" ])
  end

  it "detects a legacy separation without a status event or termination date" do
    worker.update_columns(status: "inactive")
    expect(row).to include(estimated_latest_on: nil, review_reasons: [ "possible_final_wages" ])
  end

  it "flags a typed date while preserving it and its legacy status" do
    date = Date.new(2026, 12, 29)
    record = PayrollLiabilityObligationDueDate.create!(company: company, pay_period: period,
      authority: authority, due_date: date, updated_by: actor)
    before = PayrollLiabilityCenterService.new(company: company).call.to_json
    expect(row).to include(typed_due_on: date)
    expect(row.fetch(:flags)).to include("typed_date_later", "estimate_passed_no_record")
    expect(record.reload.due_date).to eq(date)
    expect(PayrollLiabilityCenterService.new(company: company).call.to_json).to eq(before)
  end

  it "treats legacy mark-paid as recorded with an unverified date" do
    record_delivery
    allocate(amount: 100)
    expect(row.fetch(:flags)).to eq([ "payment_date_unverified" ])
    expect(row.fetch(:remittance)).to eq(state: "unverified", date: nil)
  end

  it "counts covered, reversed-only, no liability expected and missing periods separately" do
    create(:pay_period, :committed, company: company)
    missing = create(:pay_period, :committed, company: company, start_date: "2024-02-01",
      end_date: "2024-02-14", pay_date: "2024-02-19")
    create(:payroll_item, company: company, employee: worker, pay_period: missing, withholding_tax: 25)
    reversed = create(:pay_period, :committed, company: company, start_date: "2024-03-01",
      end_date: "2024-03-14", pay_date: "2024-03-19")
    attrs = { company: company, pay_period: reversed, liability_date: reversed.pay_date, posted_at: Time.current }
    source = PayrollLiabilityPosting.create!(**attrs, posting_type: "commit", idempotency_key: "synthetic-source")
    PayrollLiabilityPosting.create!(**attrs, posting_type: "reversal", idempotency_key: "synthetic-reversal", source_posting: source)

    expect(projection.fetch(:coverage)).to eq(total: 4, covered: 1, reversed_only: 1, no_liability_expected: 1, missing: 1)
  end

  context "with evidence supplied through C2" do
    let(:reader) { reader_double }

    it "keeps Dec 25 for wages attested Dec 26 and shows late remittance only with both dates" do
      allocation = allocate(amount: 100)
      delivery[period.id] = dated("2026-12-26", state: "attested").merge(basis: "client_confirmation")
      payments[allocation.id] = dated("2026-12-29")

      expect(row).to include(estimated_latest_on: estimate, scheduled_payday: Date.new(2026, 12, 20),
        pay_date: Date.new(2026, 12, 20))
      expect(row.fetch(:flags)).to eq(%w[wage_delivery_after_scheduled_payday paid_after_estimate])
      delivery.clear
      expect(row).to include(estimated_latest_on: estimate)
      expect(row.fetch(:flags)).to eq([ "delivery_date_unverified" ])
    end

    it "keeps a reference-only date unverified until the reader supplies verified evidence" do
      allocation = allocate(amount: 100)
      delivery[period.id] = dated("2026-12-20")
      payments[allocation.id] = { state: "unverified", date: nil, settlement_id: nil }
      expect(row.fetch(:flags)).to eq([ "payment_date_unverified" ])
      payments[allocation.id] = dated("2026-12-29").merge(settlement_id: 2)
      expect(row.fetch(:flags)).to eq([ "paid_after_estimate" ])
    end

    it "does not use the date of a reserved or employer-only allocation" do
      allocation = allocate(amount: 100, paid: false)
      allocate(amount: 50, category: "retirement_employer")
      delivery[period.id] = dated("2026-12-20")
      payments[allocation.id] = dated("2026-12-29")
      expect(reader).to receive(:remittance_dates).with([ allocation.id ]).and_return(payments)
      expect(row.fetch(:flags)).to eq(%w[payment_date_unverified no_payment_recorded estimate_passed_no_record])
    end

    it "takes the date when the final verified installment covered the withheld amount" do
      first = allocate(amount: 40)
      second = allocate(amount: 60)
      delivery[period.id] = dated("2026-12-20")
      payments[second.id] = dated("2026-12-29", state: "attested")
      payments[first.id] = dated("2026-12-23")
      expect(row.fetch(:remittance)).to eq(state: "attested", date: Date.new(2026, 12, 29))
      expect(row.fetch(:flags)).to eq([ "paid_after_estimate" ])
      payments[second.id] = dated("2026-12-24")
      expect(row.fetch(:flags)).to eq([ "paid_by_estimate" ])
    end

    it "does not infer wage delivery from paper-check events even with verified remittance" do
      item.update_columns(payment_delivery_method: "paper_check", check_number: "8801")
      item.check_events.create!(user: actor, event_type: "delivered", check_number: "8801", effective_on: "2026-12-20")
      allocation = allocate(amount: 100)
      expect(reader).to receive(:wage_delivery).with([ period.id ])
        .and_return(RemittanceEvidenceReader.new(company: company).wage_delivery([ period.id ]))
      payments[allocation.id] = dated("2026-12-29")
      expect(row.fetch(:flags)).to eq([ "delivery_date_unverified" ])
    end
  end
end
