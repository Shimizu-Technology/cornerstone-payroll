# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Remittance recording", :check_write_guard, type: :request do
  let(:company) { create(:company, next_check_number: 7000) }
  let(:actor) { create(:user, :admin, company:) }
  let(:authority) { PayrollLiabilityPostingService::GUAM_DRT }
  let(:category) { "guam_income_tax_withheld" }
  let(:endpoint) { "/api/v1/admin/remittance_recording" }
  let(:p1) { payroll(Date.new(2026, 8, 1)) }
  let(:p2) { payroll(Date.new(2026, 8, 16)) }
  let(:p3) { payroll(Date.new(2026, 9, 1)) }

  before do
    [ Api::V1::Admin::RemittanceRecordingsController, Api::V1::Admin::PayPeriodsController,
      Api::V1::Admin::NonEmployeeChecksController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
    end
  end

  def activate
    ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor:, expected_id: nil,
      checks: { "payer" => "Synthetic payer approved" })
  end

  def payroll(start)
    period = create(:pay_period, :committed, company:, start_date: start, end_date: start + 13, pay_date: start + 16)
    employee = create(:employee, company:)
    create(:payroll_item, company:, employee:, pay_period: period,
      withholding_tax: 100, additional_withholding: 0, social_security_tax: 100, employer_social_security_tax: 100)
    PayrollLiabilityPostingService.post!(pay_period: period, actor:)
    period
  end

  def line(period, amount, category_override = category)
    { pay_period_id: period.id, category: category_override, amount: }
  end

  def submit(lines, **changes)
    payload = {
      authority:, payer: "client", payer_name: "Example Payer", amount: lines.sum { |row| BigDecimal(row.fetch(:amount).to_s) }.to_s("F"),
      settled_on: "2026-09-23", method: "ach", reference: "EXAMPLE-123", evidence_kind: "electronic_confirmation",
      idempotency_key: SecureRandom.uuid, intended_allocation: lines
    }.merge(changes)
    post endpoint, params: { settlement: payload }, as: :json
  end

  def record(lines, **changes)
    submit(lines, **changes)
    expect(response).to have_http_status(:created), response.body
    RemittanceSettlement.find(response.parsed_body.fetch("settlement").fetch("id"))
  end

  def withdraw(proof, reason:)
    post "#{endpoint}/withdraw", params: { withdrawal: { settlement_id: proof.id, reason: } }, as: :json
  end

  def fit(period)
    post "/api/v1/admin/pay_periods/#{period.id}/generate_fit_check"
  end

  # Generate FIT saves a draft without a number; the operator then keeps
  # the suggested number, which moves the counter one past it.
  def automatic_check(period = p1)
    fit(period)
    expect(response).to have_http_status(:ok), response.body
    check = NonEmployeeCheck.find(response.parsed_body.fetch("check_id"))
    return check if check.check_number.present?

    suggested = CheckNumberSuggestion.peek(company.reload)
    patch "/api/v1/admin/non_employee_checks/#{check.id}",
      params: { **reviewed_check_params(check), non_employee_check: { check_number: suggested }, suggested_check_number: suggested }, as: :json
    expect(response).to have_http_status(:ok), response.body
    check.reload
  end

  def recorded_payment(settlement)
    settlement.applications.active.sole.non_employee_check
  end

  def void_record(payment, why: "bookkeeping_reallocation")
    post "/api/v1/admin/non_employee_checks/#{payment.id}/void_check", params: {
      expected_check_number: payment.check_number,
      released_reason: why, reason: "Correct the obligation on the receipt"
    }, as: :json
  end

  def allocations(payment)
    payment.payroll_liability_check_allocations.joins(payroll_liability_entry: :payroll_liability_posting)
      .group("payroll_liability_postings.pay_period_id", "payroll_liability_entries.category").sum(:amount)
  end

  def correct(period)
    PayPeriodCorrectionService.void!(
      authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor:,
      reason: "Correct an unpaid payroll"
    )
  end

  it "preserves unlinked payment behavior with recording on or off" do
    check = automatic_check
    create(:information_return_threshold, tax_year: 2026)
    contractor = create(:non_employee_check, company:, check_type: "contractor", payable_to: "Example Vendor",
      payment_date: "2026-08-20", amount: 900, printed_at: Time.current)
    outputs = lambda do
      fit(p1)
      expect(response).to have_http_status(:ok)
      {
        fit: response.parsed_body,
        sequence: company.reload.next_check_number,
        queue: CheckPrintQueueService.new(pay_period: p1).call,
        register: CheckRegisterService.new(company:, from: "2026-08-01", to: "2026-10-01").call,
        reconciliation: [ check, contractor ].map { |payment| CheckReconciliationStatus.for(payment) },
        one_off: YearEnd::OneOffPayees.issued_checks([ company.id ], 2026).map(&:id),
        form_1099: Form1099NecAggregator.new(company, 2026).generate.tap { |report| report[:meta].delete(:generated_at) },
        preflight: PayrollRevisionPaymentPreflight.new(pay_period: p1).call
      }
    end
    guard = -> { PayrollLiabilityPaymentGuard.ensure_clear!(pay_period: p1, error_class: ArgumentError, action: "reversing payroll") }
    expect(&guard).to raise_error(ArgumentError, /Void the linked liability payment/)
    baseline = outputs.call
    activate
    expect(&guard).to raise_error(ArgumentError, /Void the linked liability payment/)
    expect(outputs.call).to eq(baseline)
    expect(RemittanceSettlement.count).to eq(0)

    post "/api/v1/admin/non_employee_checks/#{check.id}/void_check", params: { expected_check_number: check.check_number, reason: "Legacy void" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(check.reload).to be_voided
  end

  it "records a retried phone request once and caps $100 balances at the $40 and $60 proof lines" do
    activate
    key = SecureRandom.uuid
    proof = record([ line(p1, 40), line(p2, 60) ], idempotency_key: key)
    expect(record([ line(p1, 40), line(p2, 60) ], idempotency_key: key)).to eq(proof)

    payment = recorded_payment(proof)
    expect(proof.applications.count).to eq(1)
    expect(allocations(payment)).to eq([ p1.id, category ] => 40, [ p2.id, category ] => 60)
    expect(payment).to have_attributes(check_number: nil, payment_method: "ach", check_type: "tax_deposit")
    expect(payment.paid_at).to be_present
    center = PayrollLiabilityCenterService.new(company:).call
    expect(center[:obligations].select { |row| row[:authority] == authority }.map { |row| row[:status] }).not_to include("paid")
    expect(company.reload.next_check_number).to eq(7000)
  end

  it "marks the exact issued FIT instrument paid without changing its allocation" do
    activate
    check = automatic_check
    check.mark_printed!
    before = allocations(check)
    proof = record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only")
    expect(recorded_payment(proof)).to eq(check)
    expect(proof.instrument_check_id).to eq(check.id)
    expect(allocations(check)).to eq(before)
    expect(check.reload.paid_at).to be_present
    expect(company.reload.next_check_number).to eq(7001)
  end

  it "requires replacement confirmation, records an outside check without numbering and reports the excess" do
    activate
    check = automatic_check
    submit([ line(p1, 110) ], payer: "cornerstone", method: "check", reference: "OUTSIDE-44", evidence_kind: "reference_only")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(check.reload).not_to be_voided
    expect(RemittanceSettlement.count).to eq(0)

    proof = record([ line(p1, 110) ], payer: "cornerstone", method: "check", reference: "OUTSIDE-44",
      evidence_kind: "reference_only", reservation_ids: [ check.id ], replace: true)
    payment = recorded_payment(proof)
    expect(check.reload).to be_voided
    expect(proof.unapplied_amount).to eq(10)
    expect(payment).to have_attributes(payment_method: "other", check_number: nil, amount: 100)
    expect(payment.memo).to include("written outside Payroll")
    expect(payment.paid_at).to be_present
    expect(company.reload.next_check_number).to eq(7001)
  end

  it "limits a combined replacement to the exact receipt credits over three periods" do
    activate
    checks = [ p1, p2, p3 ].map { |period| automatic_check(period) }
    proof = record([ line(p1, 80), line(p2, 60), line(p3, 50) ], payer: "cornerstone",
      reservation_ids: checks.map(&:id), replace: true)
    expect(checks.map { |check| check.reload.voided? }).to all(be(true))
    expect(allocations(recorded_payment(proof))).to eq([ p1.id, category ] => 80, [ p2.id, category ] => 60, [ p3.id, category ] => 50)
  end

  it "refuses to replace an unrelated reservation to the same recipient" do
    activate
    check = automatic_check
    submit([ line(p2, 100) ], payer: "cornerstone", reservation_ids: [ check.id ], replace: true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Only reservations for the receipt")
    expect(check.reload).not_to be_voided
    expect(RemittanceSettlement.count).to eq(0)
  end

  it "replaces an electronic reservation with the same total split differently by category" do
    activate
    employee_line = "social_security_employee"
    employer_line = "social_security_employer"
    recipient = PayrollLiabilityPostingService::US_TREASURY
    entries = p1.payroll_liability_postings.first.entries.where(category: [ employee_line, employer_line ])
    check = create(:non_employee_check, company:, payable_to: recipient, amount: 200, payment_method: "ach",
      confirmation_number: "EXAMPLE-123", check_type: "tax_deposit", check_number: nil)
    # A second reservation leaves a $50 category cap on the replacement.
    hold = create(:non_employee_check, company:, payable_to: recipient, amount: 50, payment_method: "ach", check_number: nil)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: hold, entry_ids: entries.where(category: employer_line).ids)
    hold.mark_paid!(actor:, payment_date: "2026-09-23", confirmation_number: "HOLD-123")
    check.update!(amount: 150)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check, entry_ids: entries.ids)
    proof = record([ line(p1, 70, employee_line), line(p1, 80, employer_line) ], authority: recipient,
      payer: "cornerstone", reservation_ids: [ check.id ], replace: true)
    expect(check.reload).to be_voided
    expect(allocations(recorded_payment(proof))).to eq([ p1.id, employee_line ] => 70, [ p1.id, employer_line ] => 50)
    expect(proof.unapplied_amount).to eq(30)
  end

  it "retains issued paper for both a recipient mismatch and a suspected duplicate" do
    activate
    check = automatic_check
    check.mark_printed!

    mismatch = record([ line(p2, 100) ], method: "check", payer: "cornerstone", reference: check.check_number,
      evidence_kind: "reference_only")
    expect(mismatch).to have_attributes(instrument_check_id: check.id, unapplied_amount: 100)
    expect(response.parsed_body["review_message"]).to include("credited differently")
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /remittance.*unapplied/)
    expect { correct(p2) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /remittance.*unapplied/)

    duplicate = record([ line(p1, 100) ], reservation_ids: [ check.id ], replace: true)
    expect(duplicate.unapplied_amount).to eq(100)
    expect(response.parsed_body["review_message"]).to include("Possible duplicate payment")
    expect(check.reload).not_to be_voided
    expect(check.paid_at).to be_nil

    amended = record([ line(p1, 100) ], method: "check", payer: "cornerstone", reference: check.check_number,
      evidence_kind: "reference_only", supersedes_id: mismatch.id)
    expect(recorded_payment(amended)).to eq(check)
    expect(mismatch.reload.superseded_by_id).to eq(amended.id)
  end

  it "keeps a generated but unprinted check when a client ACH receipt requests replacement" do
    activate
    check = automatic_check
    check.mark_package_prepared!

    get endpoint
    reservation = response.parsed_body.fetch("reservations").find { |row| row.fetch("id") == check.id }
    expect(reservation).to include("prepared_at" => be_present, "printed_at" => nil)

    proof = nil
    expect do
      proof = record([ line(p1, 100) ], reservation_ids: [ check.id ], replace: true)
    end.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(proof).to have_attributes(issued_reservation_id: check.id, unapplied_amount: 100)
    expect(response.parsed_body["review_message"]).to include("Possible duplicate payment", "is issued")
    expect(check.reload).to have_attributes(voided: false, paid_at: nil, printed_at: nil)
  end

  it "returns a validation error if the selected reservation cannot be voided" do
    activate
    check = automatic_check
    record([ line(p2, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only", instrument_check_id: check.id)

    expect do
      submit([ line(p1, 100) ], reservation_ids: [ check.id ], replace: true)
    end.not_to change { [ RemittanceSettlement.count, NonEmployeeCheck.count ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Resolve the remittance proof for this instrument")
    expect(check.reload).not_to be_voided
  end

  it "rolls back the settlement and new payment if marking it paid fails" do
    activate
    allow_any_instance_of(NonEmployeeCheck).to receive(:mark_paid!)
      .and_raise(NonEmployeeCheck::PaymentStateError, "Cannot mark a voided payment as paid")
    entries = p1.payroll_liability_postings.first.entries
    expect do
      submit([ line(p1, 100) ])
    end.not_to change { [ RemittanceSettlement.count, NonEmployeeCheck.count, PayrollLiabilityCheckAllocation.where(payroll_liability_entry: entries).count ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Cannot mark a voided payment as paid")
  end

  it "preserves an otherwise deletable check named by historical proof" do
    activate
    check = create(:non_employee_check, :standalone, :with_check_number, company:, check_type: "tax_deposit",
      payable_to: "Treasurer of Guam", payment_method: "check", printed_at: nil)
    proof = record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only", instrument_check_id: check.id)
    withdraw(proof, reason: "entered_in_error")
    expect(response).to have_http_status(:no_content)

    expect do
      delete "/api/v1/admin/non_employee_checks/#{check.id}"
    end.not_to change(NonEmployeeCheck, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("linked to recorded remittance proof")
  end

  it "requires explicit destruction or non-delivery confirmation before replacing an issued duplicate" do
    activate
    check = automatic_check
    check.mark_printed!
    first_proof = record([ line(p1, 100) ])
    expect(first_proof.unapplied_amount).to eq(100)

    path = "/api/v1/admin/non_employee_checks/#{check.id}/void_check"
    post path, params: { expected_check_number: check.check_number, reason: "Possible duplicate" }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(check.reload).not_to be_voided

    post path, params: { expected_check_number: check.check_number, reason: "Destroyed before mailing", confirmed_destroyed_or_unsent: true }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(check.reload).to be_voided

    proof = record([ line(p1, 100) ], supersedes_id: first_proof.id)
    expect(allocations(recorded_payment(proof))).to eq([ p1.id, category ] => 100)
  end

  it "refuses FIT generation during reallocation, then permits correction only on the original period" do
    activate
    check = automatic_check
    original = record([ line(p1, 100) ], reservation_ids: [ check.id ], replace: true)
    payment = recorded_payment(original)
    expect { payment.void!(reason: "Bypass") }.to raise_error(ArgumentError, /Use Void payment record/)

    void_record(payment)
    expect(response).to have_http_status(:ok), response.body
    expect(payment.reload).to be_voided
    expect(original.applications.sole).to have_attributes(state: "released", released_reason: "bookkeeping_reallocation")
    expect { fit(p1) }.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("proof is unresolved")
    category_entries = p1.payroll_liability_postings.first.entries.where(category:).ids
    expect do
      post "/api/v1/admin/non_employee_checks", params: { non_employee_check: {
        payable_to: "Treasurer of Guam", amount: 100, check_type: "tax_deposit", payment_method: "check",
        liability_entry_ids: category_entries
      } }, as: :json
    end.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body["error"]).to include("proof is unresolved")
    expect(PayrollRevisionPaymentPreflight.new(pay_period: p1).call[:blockers]).to include(a_string_matching(/remittance.*unapplied/))
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /remittance.*unapplied/)

    replacement = record([ line(p2, 100) ], supersedes_id: original.id)
    expect(original.reload.superseded_by_id).to eq(replacement.id)
    expect { fit(p2) }.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["message"]).to include("No check needed")
    expect { correct(p2) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment or clearing evidence/)

    correct(p1)
    expect(p1.reload).to be_voided
    expect(p1.payroll_liability_postings.reversals).to exist
  end

  it "refuses a fresh FIT check after a partial replacement without consuming a number" do
    activate
    check = automatic_check
    record([ line(p1, "99.99") ], reservation_ids: [ check.id ], replace: true)
    expect { fit(p1) }.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Part of this FIT")
  end

  it "rolls back the void and release after an audit failure" do
    activate
    proof = record([ line(p1, 100) ])
    payment = recorded_payment(proof)
    allow(AuditLog).to receive(:record!).and_call_original
    allow(AuditLog).to receive(:record!).with(hash_including(action: "non_employee_checks#void_payment_record"))
      .and_raise(ArgumentError, "Injected audit failure")
    void_record(payment)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(payment.reload).not_to be_voided
    expect(proof.applications.sole.state).to eq("active")
  end

  it "keeps recorded effects when off and allows a payment-return void without re-opening the switch" do
    activation = activate
    proof = record([ line(p1, 100) ])
    payment = recorded_payment(proof)
    ModuleSwitch.turn_off!(company, RemittanceSettlement::SWITCH_KEY, actor:, expected_id: activation.id,
      reason: "Pause recording")

    get endpoint
    expect(response).to have_http_status(:not_found)
    submit([ line(p2, 100) ])
    expect(response).to have_http_status(:not_found)
    post "#{endpoint}/attest", params: { attestation: { pay_period_id: p1.id, delivered_on: "2026-08-20", basis: "signed_receipts" } }, as: :json
    expect(response).to have_http_status(:not_found)
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment or clearing evidence/)

    void_record(payment, why: "payment_returned")
    expect(response).to have_http_status(:ok), response.body
    expect(proof.reload.superseded_by.returned_at).to be_present
    expect(proof.applications.sole.released_reason).to eq("payment_returned")
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment or clearing evidence/)
    expect { fit(p1) }.to change(NonEmployeeCheck, :count).by(1)
    expect(response).to have_http_status(:ok), response.body
  end

  it "does not infer an unsaved electronic instrument identifier from a reference alone" do
    activate
    check = create(:non_employee_check, company:, payable_to: "Treasurer of Guam", amount: 100,
      payment_method: "ach", check_type: "tax_deposit", check_number: nil)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check,
      entry_ids: p1.payroll_liability_postings.first.entries.where(category:).ids)

    submit([ line(p1, 100) ], payer: "cornerstone", instrument_check_id: check.id)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(check.reload.paid_at).to be_nil
    proof = record([ line(p1, 100) ], payer: "cornerstone", instrument_check_id: check.id,
      evidence_kind: "independently_verified", verification_source: "Synthetic bank statement")
    expect(recorded_payment(proof)).to eq(check)
    expect(check.reload.confirmation_number).to eq("EXAMPLE-123")
  end

  it "rejects electronic proof without a confirmation" do
    activate
    submit([ line(p1, 100) ], reference: "")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Confirmation number is required")
    expect(RemittanceSettlement.count).to eq(0)
  end

  it "attaches verified evidence to an explicitly identified paid legacy instrument without another payment" do
    activate
    check = automatic_check
    check.mark_printed!
    check.mark_paid!(actor:, payment_date: "2026-09-23")
    before = check.reload.attributes
    expect do
      proof = record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
        evidence_kind: "independently_verified", verification_source: "Example bank statement", instrument_check_id: check.id)
      expect(recorded_payment(proof)).to eq(check)
    end.not_to change(NonEmployeeCheck, :count)
    expect(check.reload.attributes).to eq(before)
  end

  it "keeps paid legacy voids ineligible for payroll correction" do
    check = automatic_check
    check.mark_printed!
    check.mark_paid!(actor:, payment_date: "2026-09-23")
    check.void!(reason: "Legacy void")
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment or clearing evidence/)

    activate
    expect { correct(p1) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment or clearing evidence/)
  end

  it "retains issued paper when staff request bookkeeping reallocation" do
    activate
    check = automatic_check
    check.mark_printed!
    proof = record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only")
    void_record(recorded_payment(proof))
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("ask them to correct it")
    expect(check.reload).not_to be_voided
    expect(proof.applications.active.sole.non_employee_check).to eq(check)
  end

  it "preserves filing and contractor outputs while changing the final record like mark-paid" do
    activate
    check = automatic_check
    check.mark_printed!
    create(:information_return_threshold, tax_year: 2026)
    create(:non_employee_check, company:, check_type: "contractor", payable_to: "Example Vendor",
      payment_date: "2026-07-20", amount: 900, printed_at: Time.current)
    source = -> { PayrollFilingSourceSnapshot.new(company:, tax_year: 2026, quarter: 3).call.fingerprint }
    contractor_report = -> { Form1099NecAggregator.new(company, 2026).generate.tap { |report| report[:meta].delete(:generated_at) } }
    final_record = -> { PayrollFinalRecordService.new(pay_period: p1).call }
    baseline = final_record.call

    expect do
      record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
        evidence_kind: "reference_only")
    end.not_to change { [ source.call, contractor_report.call ] }

    updated = final_record.call
    expect(updated.except(:generated_at, :liabilities, :completion, :record_fingerprint))
      .to eq(baseline.except(:generated_at, :liabilities, :completion, :record_fingerprint))
    expect(updated[:liabilities]).to include(paid_amount: "100.0")
    expect(updated[:record_fingerprint]).not_to eq(baseline[:record_fingerprint])
  end

  it "keeps unverified dates unverified and supersedes both types of evidence" do
    activate
    proof = record([ line(p1, 100) ], evidence_kind: "reference_only")
    allocation_id = recorded_payment(proof).payroll_liability_check_allocations.sole.id
    reader = Rails.configuration.x.remittance_evidence_reader.constantize.new(company:)
    expect(reader.remittance_dates([ allocation_id ])[allocation_id]).to include(state: "unverified", date: nil)
    revised = record([ line(p1, 100) ], evidence_kind: "independently_verified", verification_source: "Recipient statement",
      supersedes_id: proof.id)
    expect(reader.remittance_dates([ allocation_id ])[allocation_id]).to eq(
      state: "attested", date: Date.new(2026, 9, 23), settlement_id: revised.id
    )
    expect(proof.reload.superseded_by_id).to eq(revised.id)

    %w[2026-08-18 2026-08-19].each do |date|
      post "#{endpoint}/attest", params: { attestation: { pay_period_id: p1.id, delivered_on: date, basis: "signed_receipts" } }, as: :json
      expect(response).to have_http_status(:created), response.body
    end
    expect(WageDeliveryAttestation.where(pay_period_id: p1.id).count).to eq(2)
    expect(WageDeliveryAttestation.current.sole.pay_period_id).to eq(p1.id)
    expect(reader.wage_delivery([ p1.id ])[p1.id]).to eq(state: "attested", date: Date.new(2026, 8, 19), basis: "signed_receipts")
  end

  it "hides a client-paper payment from the print queue and register while preserving unlinked paper" do
    activate
    legacy = create(:non_employee_check, company:, pay_period: p1, check_number: "ABC-123", payment_date: p1.pay_date)
    proof = record([ line(p1, 100) ], method: "client_paper_check", evidence_kind: "reference_only")
    payment = recorded_payment(proof)
    queue = CheckPrintQueueService.new(pay_period: p1).call[:items].select { |row| row[:source_type] == "non_employee_check" }
    register = CheckRegisterService.new(company:, from: "2026-08-01", to: "2026-10-01").call[:rows]
      .select { |row| row[:source_type] == "non_employee_check" }
    expect(queue.pluck(:source_id)).to eq([ legacy.id ])
    expect(register.pluck(:source_id)).to eq([ legacy.id ])
    expect(payment).to have_attributes(payment_method: "other", check_number: nil, check_type: "tax_deposit")
    expect(YearEnd::OneOffPayees.issued_checks([ company.id ], 2026)).to be_empty
  end
  it "reports the named #7002 even when #7001 is issued on the credited period, and lets staff correct a wrong instrument" do
    activate
    company.update!(next_check_number: 7001)
    first = automatic_check(p1)
    second = automatic_check(p2)
    [ first, second ].each(&:mark_printed!)
    options = { payer: "cornerstone", method: "check", evidence_kind: "reference_only" }
    proof = record([ line(p1, 100) ], **options, reference: second.check_number, instrument_check_id: second.id)
    expect(proof).to have_attributes(instrument_check_id: second.id, issued_reservation_id: second.id)
    expect(proof.review_message).to include("7002 was credited differently")
    expect { fit(p2) }.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect { correct(p2) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /remittance.*unapplied/)

    get "/api/v1/admin/non_employee_checks"
    payload = response.parsed_body.fetch("non_employee_checks").find { |row| row["id"] == second.id }
    expect(payload).not_to have_key("confirm_destroyed_or_unsent")
    corrected = record([ line(p1, 100) ], **options, reference: first.check_number, instrument_check_id: first.id,
      supersedes_id: proof.id)
    expect(recorded_payment(corrected)).to eq(first)
    expect(second.reload.paid_at).to be_nil
    expect(second).not_to be_voided
  end

  it "keeps an explicitly named unprinted paper check and refuses an exact match off by one cent" do
    activate
    check = automatic_check
    options = { payer: "cornerstone", method: "check", reference: check.check_number,
      instrument_check_id: check.id, evidence_kind: "reference_only" }
    initial = record([ line(p1, 100) ], **options)
    expect(initial).to have_attributes(instrument_check_id: check.id, unapplied_amount: 100)
    expect(initial.review_message).to include("credited differently")
    check.mark_printed!
    proof = record([ line(p1, "99.99") ], **options, supersedes_id: initial.id)
    expect(proof).to have_attributes(instrument_check_id: check.id, unapplied_amount: BigDecimal("99.99"))
    expect(proof.review_message).to include("credited differently")
    expect(check.reload).not_to be_voided
    expect(check.paid_at).to be_nil
  end

  it "connects a printed legacy automatic check before exact matching" do
    activate
    check = create(:non_employee_check, company:, pay_period: p1, check_number: "7001", amount: 100, payable_to: "Treasurer of Guam",
      check_type: "tax_deposit", auto_generated_type: "fit_deposit", printed_at: Time.current)
    proof = record([ line(p1, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only")
    expect(recorded_payment(proof)).to eq(check)
    expect(allocations(check)).to eq([ p1.id, category ] => 100)
  end

  it "requires confirmation before recording a normalized duplicate and leaves every dollar unapplied" do
    activate
    lines = [ line(p1, 40), line(p2, 60) ]
    original = record(lines, reference: "Example  ACH-123")
    original_payment = recorded_payment(original)
    key = SecureRandom.uuid
    identity = { reference: "  example ACH-123 ", method: "ACH", idempotency_key: key, amount: "100.00" }

    expect { submit(lines, **identity) }.not_to change(RemittanceSettlement, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "duplicate_remittance_receipt", "settlement_id" => original.id,
      "recorded_on" => PayrollBusinessClock.date_for(original.created_at).iso8601, "can_apply_reviewed_duplicate" => false)
    expect { submit(lines, **identity, confirm_duplicate_id: original.id, apply_reviewed_duplicate: true) }
      .not_to change(RemittanceSettlement, :count)
    expect(response).to have_http_status(:unprocessable_content)

    duplicate = nil
    expect { duplicate = record(lines, **identity, confirm_duplicate_id: original.id) }.not_to change(NonEmployeeCheck, :count)
    expect(response.parsed_body["review_message"]).to include("Possible duplicate of settlement ##{original.id}")
    expect(duplicate.unapplied_amount).to eq(100)
    expect(duplicate.applications).to be_empty
    expect(allocations(original_payment)).to eq([ p1.id, category ] => 40, [ p2.id, category ] => 60)
    expect(record(lines, **identity, confirm_duplicate_id: original.id)).to eq(duplicate)

    withdraw(duplicate, reason: "duplicate")
    expect(response).to have_http_status(:no_content)
    withdrawn = duplicate.reload.superseded_by
    expect(withdrawn).to have_attributes(withdrawal_reason: "duplicate", withdrawn_at: be_present)
    expect(AuditLog.find_by!(action: "remittance_settlements#withdrawn", record_id: withdrawn.id).metadata)
      .to include("settlement_id" => duplicate.id, "reason" => "duplicate")
    expect(RemittanceSettlement.current).to contain_exactly(original)

    withdraw(original, reason: "entered_in_error")
    expect(response).to have_http_status(:not_found)
  end

  it "applies a different receipt even when its recipient and reference match" do
    activate
    lines = [ line(p1, 40), line(p2, 60) ]
    original = record(lines)
    distinct = record([ line(p3, 100) ], settled_on: "2026-09-24")

    expect(recorded_payment(distinct).amount).to eq(100)
    expect(recorded_payment(distinct)).not_to eq(recorded_payment(original))
    expect(distinct.unapplied_amount).to eq(0)
  end

  it "applies a held receipt only from a separately confirmed review of that saved proof" do
    activate
    lines = [ line(p1, 40), line(p2, 60) ]
    original = record(lines)
    held = record(lines, confirm_duplicate_id: original.id)

    expect { submit(lines, supersedes_id: held.id) }.not_to change(NonEmployeeCheck, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("can_apply_reviewed_duplicate" => true)
    reviewed = record([ line(p3, 100) ], supersedes_id: held.id, confirm_duplicate_id: original.id, apply_reviewed_duplicate: true)
    expect(recorded_payment(reviewed).amount).to eq(100)
    expect(held.reload.superseded_by).to eq(reviewed)
    expect(AuditLog.find_by!(action: "remittance_settlements#recorded", record_id: reviewed.id).metadata)
      .to include("duplicate_of_id" => original.id, "duplicate_reviewed" => true)
  end

  it "allows withdrawal with recording off and unblocks legacy mark-paid, allocation and correction" do
    activation = activate
    check = automatic_check
    check.mark_printed!
    proof = record([ line(p2, 100), line(p3, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only")
    ModuleSwitch.turn_off!(company, RemittanceSettlement::SWITCH_KEY, actor:, expected_id: activation.id,
      reason: "Pause recording")
    mark_paid = -> do
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_paid", params: { payment_date: "2026-09-23", **reviewed_check_params(check) }, as: :json
    end
    prepare = -> do
      post "/api/v1/admin/non_employee_checks", params: { non_employee_check: {
        payable_to: "Treasurer of Guam", amount: 100, check_type: "tax_deposit", payment_method: "ach",
        liability_entry_ids: p3.payroll_liability_postings.first.entries.where(category:).ids
      } }, as: :json
    end

    mark_paid.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("withdraw", "Liability Center")
    expect(check.reload.paid_at).to be_nil
    prepare.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("withdraw", "Liability Center")
    expect { correct(p2) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /withdraw.*Liability Center/)

    get endpoint
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("withdraw_only" => true, "periods" => [], "reservations" => [], "catch_up_instruments" => [],
      "settlements" => [ a_hash_including("id" => proof.id, "can_withdraw" => true) ])
    withdraw(proof, reason: "not_for_this_period")
    expect(response).to have_http_status(:no_content)
    expect(proof.reload.superseded_by).to have_attributes(module_switch_id: activation.id, withdrawn_at: be_present)

    mark_paid.call
    expect(response).to have_http_status(:ok)
    expect(check.reload.paid_at).to be_present
    expect(&prepare).to change(PayrollLiabilityCheckAllocation, :count).by(1)
    expect(response).to have_http_status(:created)
    correct(p2)
    expect(p2.reload).to be_voided
  end

  it "matches directly named automatic FIT checks only for FIT or whole-period lookups" do
    activate
    check = automatic_check
    check.mark_printed!
    proof = record([ line(p2, 100) ], payer: "cornerstone", method: "check", reference: check.check_number,
      evidence_kind: "reference_only")

    expect(RemittanceSettlement.unresolved_for_period(p1)).to contain_exactly(proof)
    expect(RemittanceSettlement.unresolved_for_period(p1, category:)).to contain_exactly(proof)
    expect(RemittanceSettlement.unresolved_for_period(p1, category: "garnishment")).to be_empty
  end

  it "normalizes retry keys, refuses changed evidence and rejects blank keys" do
    activate
    proof = record([ line(p1, 100) ], idempotency_key: "  example-44 ")
    expect(record([ line(p1, "100.00") ], idempotency_key: "example-44")).to eq(proof)
    submit([ line(p1, 99) ], idempotency_key: "example-44")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("different remittance evidence")
    submit([ line(p1, 100) ], idempotency_key: " ")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Request key is required")
    expect(RemittanceSettlement.count).to eq(1)
  end

  it "keeps applied evidence's payment date and electronic confirmation aligned with the ledger" do
    activate
    proof = record([ line(p1, 100) ])
    [ { settled_on: "2026-09-24" }, { reference: "DIFFERENT" } ].each do |change|
      submit([ line(p1, 100) ], supersedes_id: proof.id, **change)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Void the payment record")
    end
    expect(RemittanceSettlement.current.sole).to eq(proof.reload)
    expect(recorded_payment(proof)).to have_attributes(payment_date: proof.settled_on, confirmation_number: proof.reference)
  end

  it "keeps voided client-paid records out of the print queue" do
    activate
    payment = recorded_payment(record([ line(p1, 100) ]))
    void_record(payment)
    expect(response).to have_http_status(:ok)
    expect(CheckPrintQueueService.new(pay_period: p1).call[:items].pluck(:source_id)).not_to include(payment.id)
  end

  it "reports an electronic confirmation as attested and a different staff verifier as verified" do
    activate
    proof = record([ line(p1, 100) ])
    payment = recorded_payment(proof)
    allocation_id = payment.payroll_liability_check_allocations.sole.id
    reader = RecordedRemittanceEvidenceReader.new(company:)
    expect(reader.remittance_dates([ allocation_id ])[allocation_id]).to include(state: "attested")
    unconfirmed = proof.dup
    unconfirmed.update!(idempotency_key: SecureRandom.uuid, date_attested_by_id: nil)
    application = proof.applications.active.sole
    application.release!(reason: "bookkeeping_reallocation", actor:)
    unconfirmed.applications.create!(company:, non_employee_check: payment, amount: application.amount)
    proof.update!(superseded_by: unconfirmed)
    expect(reader.remittance_dates([ allocation_id ])[allocation_id]).to include(state: "unverified", date: nil)

    verifier = create(:user, company:)
    allow_any_instance_of(Api::V1::Admin::RemittanceRecordingsController).to receive(:current_user).and_return(verifier)
    verified = record([ line(p1, 100) ], evidence_kind: "independently_verified",
      verification_source: "Recipient statement", supersedes_id: unconfirmed.id)
    expect(verified).to have_attributes(recorded_by_id: actor.id, verified_by_id: verifier.id)
    expect(reader.remittance_dates([ allocation_id ])[allocation_id]).to include(state: "verified", date: verified.settled_on)
  end

  it "blocks a second payment for non-FIT categories while proof is unresolved" do
    activate
    ss = "social_security_employee"
    recipient = PayrollLiabilityPostingService::US_TREASURY
    proof = record([ line(p1, 100, ss) ], authority: recipient)
    void_record(recorded_payment(proof))
    expect(response).to have_http_status(:ok)
    entries = p1.payroll_liability_postings.first.entries.where(category: ss).ids
    expect do
      post "/api/v1/admin/non_employee_checks", params: { non_employee_check: {
        payable_to: recipient, amount: 100, check_type: "tax_deposit", payment_method: "check", liability_entry_ids: entries
      } }, as: :json
    end.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("proof is unresolved")
  end

  it "reports when legacy reservations hold the rest of a partially settled FIT balance" do
    activate
    draft = create(:non_employee_check, company:, payable_to: "Treasurer of Guam", amount: 50, payment_method: "ach")
    entries = p1.payroll_liability_postings.first.entries.where(category:).ids
    record([ line(p1, 50) ])
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: draft, entry_ids: entries)
    expect { fit(p1) }.not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("and other payments")
  end

  it "rejects deletions, edits and reactivation of application history at the database boundary" do
    activate
    proof = record([ line(p1, 100) ])
    application = proof.applications.active.sole
    [
      -> { application.update_columns(amount: 99) },
      -> { application.delete }
    ].each do |mutation|
      expect do
        ApplicationRecord.transaction(requires_new: true) { mutation.call }
      end.to raise_error(ActiveRecord::StatementInvalid, /An application can only be released once|applications must be retained/)
    end

    void_record(recorded_payment(proof))
    expect(response).to have_http_status(:ok)
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        application.reload.update_columns(state: "active", released_reason: nil, released_by_id: nil, released_at: nil)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /An application can only be released once/)
  end
end
