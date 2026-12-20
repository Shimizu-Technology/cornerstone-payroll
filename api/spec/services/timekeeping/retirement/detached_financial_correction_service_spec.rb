# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): a historical financial correction of a legacy AIRE payroll
# with the prior timekeeping service detached. Bank non-clearing proof for the
# delivered check, the ordinary whole-payroll void, and a corrective run whose
# corrected-hours link is accepted locally and verified offline, with no
# TimeTracking::Client and no AIRE outbox row for the link.
RSpec.describe Timekeeping::Retirement::DetachedFinancialCorrectionService, :check_write_guard, :detached_check_corrections do
  include_context "detached AIRE correction fixtures"

  let(:snapshot) { verified_snapshot!(company, actor) }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  # Issued while AIRE was connected and acknowledged by it, then AIRE is
  # detached after the native cutover.
  before do
    issue_original_check!
    source.update!(active: false)
    enable_detached_gate!
    allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
  end

  def proof_params(item, **overrides)
    { proof_kind: "bank_stop_payment_confirmed", pending_presentment_disposition: "presentment_blocked_by_stop_payment",
      evidence_reference: "BANK-STOP-WPV-1", confirmed_on: PayrollBusinessClock.today.iso8601,
      stop_payment_expires_on: (PayrollBusinessClock.today + 180).iso8601, external_workforce_snapshot_id: snapshot.id.to_s,
      original_check_number: item.check_number, original_amount_cents: (item.net_pay.to_d * 100).to_i.to_s,
      reason: "Whole payroll correction for the mistaken deduction", idempotency_key: "wpv-#{item.id}" }.merge(overrides)
  end

  def record_proof!(item = original_item, **overrides)
    described_class.new(payroll_item: PayrollItem.find(item.id), actor: actor, params: proof_params(item, **overrides)).record_void_proof!
  end

  def void_original!
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: original_period, actor: actor, reason: "Correct the mistaken deduction")
  end

  def corrective_run!(&adjust)
    correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
      reason: "Correct the mistaken deduction")
    item = correction.payroll_items.find_by!(employee: employee)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    adjust&.call(item)
    correction.update!(status: "calculated")
    lifecycle = PayPeriodLifecycleService.new(pay_period: correction, actor: actor)
    lifecycle.approve!
    lifecycle.commit!
    [ correction.reload, item.reload ]
  end

  it "holds the whole-payroll void until the delivered check has active bank proof" do
    expect { void_original! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /non-clearing proof/)
    expect(original_period.reload).not_to be_voided
  end

  it "corrects the payroll with local evidence, verified offline, and releases the new check" do
    outcome = record_proof!
    expect(outcome.payload).to include("final_disposition" => "original_check_retired_for_whole_payroll_void")
    expect(record_proof!.replayed).to be(true)
    void_original!
    expect(original_item.reload).to be_voided

    outbox = AirePayrollEntryAcknowledgement.count
    correction, item = corrective_run!
    expect(correction).to be_committed
    link = item.time_tracking_financial_correction_links.sole
    proof = CheckNonClearingProof.sole
    void_event = PayPeriodCorrectionEvent.find_by!(action_type: "void_initiated", pay_period_id: original_period.id)
    evidence_id = "detached_void_proof:#{proof.id}:void_event:#{void_event.id}"
    expect(link).to be_accepted
    expect(link.payload.dig("obligation_correction", "predecessor", "payment_voided_event_id")).to eq(evidence_id)
    expect(link.accepted_receipt).to include("mode" => "detached_local_retirement", "contract" => "payroll_obligation_correction_detached_v1",
      "request_digest" => link.request_digest, "snapshot_id" => snapshot.id, "snapshot_bundle_sha256" => snapshot.bundle_sha256,
      "accepted_by_user_id" => actor.id)
    expect(link.accepted_receipt.dig("predecessor_void_evidence", "evidence_id")).to eq(evidence_id)
    expect(AirePayrollEntryAcknowledgement.count).to eq(outbox)
    expect(link.aire_payroll_entry_acknowledgements).to be_empty
    # Frozen work and its original owner are preserved.
    expect(allocation.reload.payroll_item_id).to eq(original_item.id)

    expect(TimeTracking::FinancialCorrectionService.require_payment_ready!(item)).to be(true)
    expect(TimeTracking::FinancialCorrectionService.new(pay_period: correction).preview[:status]).to eq("confirmed")
    item.mark_printed!(user: actor)
    expect(item.reload.check_print_count).to eq(1)
  end

  it "retires a detached corrective payroll's paper check with whole-payroll proof, and voids that payroll" do
    record_proof!
    void_original!
    correction, item = corrective_run!
    item.update_columns(check_number: "9100") if item.check_number.blank?
    item.reload
    expect(item.effective_payment_delivery_method).to eq("paper_check")

    # A reissue never takes a corrected-hours paycheck.
    reissue = Timekeeping::Retirement::DetachedCheckReissueService.new(payroll_item: item, actor: actor,
      params: proof_params(item, idempotency_key: "reissue-corrective"))
    expect { reissue.call }.to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /Corrected-hours/)

    outcome = record_proof!(item, idempotency_key: "wpv-corrective")
    expect(outcome.replayed).to be(false)
    expect(outcome.proof).to have_attributes(payroll_item_id: item.id, operation_kind: CheckNonClearingProof::WHOLE_PAYROLL_VOID)
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: correction, actor: actor, reason: "Correct the corrective payroll")
    expect(correction.reload).to be_voided
    expect(item.reload).to be_voided
  end

  it "refuses whole-payroll proof for a corrective paycheck whose accepted chain no longer verifies" do
    record_proof!
    void_original!
    _correction, item = corrective_run!
    item.update_columns(check_number: "9100") if item.check_number.blank?
    allow(Timekeeping::Retirement::OfflineReceiptVerifier).to receive(:verify!)
      .and_raise(Timekeeping::Retirement::OfflineReceiptVerifier::Error, "tampered")
    expect { record_proof!(item.reload, idempotency_key: "wpv-corrective") }
      .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /chain needs review: tampered/)
    expect(CheckNonClearingProof.where(payroll_item_id: item.id)).to be_empty
  end

  it "voids and corrects a payroll whose check was reissued first, through the original receipt" do
    Timekeeping::Retirement::DetachedCheckReissueService.new(payroll_item: PayrollItem.find(original_item.id), actor: actor,
      params: proof_params(original_item, idempotency_key: "reissue-first")).call
    reissued = original_item.reload
    expect(reissued.check_number).not_to eq(reissued.reprint_of_check_number)

    record_proof!(reissued)
    void_original!
    correction, item = corrective_run!
    expect(correction).to be_committed
    link = item.time_tracking_financial_correction_links.sole
    expect(link.accepted_receipt.dig("predecessor_void_evidence", "original_receipt_event_id"))
      .to eq(AirePayrollEntryAcknowledgement.where(payroll_item_id: original_item.id, payment_reference: reissued.reprint_of_check_number)
        .order(:id).last.event_id)
    expect(TimeTracking::FinancialCorrectionService.require_payment_ready!(item)).to be(true)
  end

  it "never pays the same hours or retires the same check twice" do
    record_proof!
    void_original!
    corrective_run!
    expect do
      PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
        reason: "A second attempt to pay the same hours")
    end.to raise_error(PayPeriodCorrectionService::AlreadySupersededError)
    expect { record_proof!(idempotency_key: "wpv-second") }
      .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /committed, active payroll/)
    expect(TimeTrackingFinancialCorrectionLink.where(original_allocation_id: allocation.id).count).to eq(1)
    expect(CheckNonClearingProof.count).to eq(1)
  end

  it "holds the corrected check once the prior check's stop payment has lapsed" do
    record_proof!(stop_payment_expires_on: PayrollBusinessClock.today.iso8601)
    void_original!
    _correction, item = corrective_run!
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.current + 2)
    expect { TimeTracking::FinancialCorrectionService.require_payment_ready!(item) }
      .to raise_error(TimeTracking::FinancialCorrectionService::Error, /prior payment cannot be replaced|active bank non-clearing proof/)
  end

  it "fails closed on a tampered local receipt" do
    record_proof!
    void_original!
    _correction, item = corrective_run!
    link = item.time_tracking_financial_correction_links.sole
    tampered = link.accepted_receipt.merge("snapshot_bundle_sha256" => "0" * 64)
    allow(link).to receive(:accepted_receipt).and_return(tampered)
    expect { Timekeeping::Retirement::OfflineReceiptVerifier.verify!(link) }
      .to raise_error(Timekeeping::Retirement::OfflineReceiptVerifier::Error)
  end

  # Design Note v4 section 4: any manual provenance, voided or not, fails closed.
  %w[committed voided].each do |status|
    it "refuses proof and correction of direct work mixed with a #{status} manual allocation" do
      insert_manual_allocation!(original_item, source: source, created_by: actor, status: status)
      expect { record_proof! }.to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /Manual or mixed/)
      expect(CheckNonClearingProof.count).to eq(0)
    end

    it "fails closed on direct work mixed with a #{status} manual allocation in the frozen work" do
      record_proof!
      void_original!
      insert_manual_allocation!(original_item, source: source, created_by: actor, status: status)
      expect { corrective_run! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Manual or mixed/)
      expect(TimeTrackingFinancialCorrectionLink.where(original_allocation_id: allocation.id)).to be_empty
    end
  end

  it "fails closed when the corrected paycheck's wage rate changed" do
    record_proof!
    void_original!
    expect { corrective_run! { |item| item.update_columns(pay_rate: item.pay_rate.to_d + 1) } }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Changed wages/)
  end

  [ "committed", "voided" ].each do |manual_status|
    it "fails closed on manual-only work on the retired source (#{manual_status})" do
      worker = create(:employee, company: company, pay_rate: 25)
      manual_only = create(:payroll_item, company: company, employee: worker, pay_period: original_period, net_pay: 0, gross_pay: 0,
        check_number: nil, hours_worked: 0, overtime_hours: 0)
      insert_manual_allocation!(manual_only, source: source, created_by: actor, status: manual_status)
      record_proof!
      void_original!
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
        reason: "Correct the mistaken deduction")
      copy = correction.payroll_items.find_by!(employee: worker)
      expect { TimeTracking::FinancialCorrectionService.new(pay_period: correction, actor: actor).plans(committing: true, item: copy) }
        .to raise_error(TimeTracking::FinancialCorrectionService::Error, /Manual AIRE allocations/)
    end
  end

  it "fails closed when a frozen earning line changed, even with the same amounts" do
    record_proof!
    void_original!
    expect do
      corrective_run! do |item|
        earning = item.payroll_item_earnings.order(:id).first
        earning.update_columns(hours: earning.hours.to_d + 1)
      end
    end.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Changed wages/)
  end

  it "records the locally accepted link when a demo company commits the correction" do
    record_proof!
    void_original!
    allow_any_instance_of(Company).to receive(:demo?).and_return(true)
    _correction, item = corrective_run!
    link = item.time_tracking_financial_correction_links.sole
    expect(link).to be_accepted
    expect(Timekeeping::Retirement::OfflineReceiptVerifier.local?(link.accepted_receipt)).to be(true)
    expect(link.aire_payroll_entry_acknowledgements).to be_empty
  end

  context "with work in two differently priced rate buckets" do
    let!(:night_rate) { create(:employee_wage_rate, employee: employee, rate: 40, label: "Night Hours", is_primary: false) }
    let(:original_wage_rate_hours) do
      [ { "employee_wage_rate_id" => rate.id, "label" => "Flight Hours", "rate" => 25, "regular_hours" => 2, "overtime_hours" => 0 },
        { "employee_wage_rate_id" => night_rate.id, "label" => "Night Hours", "rate" => 40, "regular_hours" => 2, "overtime_hours" => 0 } ]
    end

    it "keeps the same buckets, and fails closed when the same hours move between them" do
      record_proof!
      void_original!
      expect do
        corrective_run! do |item|
          moved = item.wage_rate_hours.map do |bucket|
            bucket.merge("regular_hours" => bucket["label"] == "Flight Hours" ? 3 : 1)
          end
          item.update_columns(custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => moved))
        end
      end.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Changed wages/)
      expect(described_class.wage_buckets(original_item.reload).size).to eq(2)
    end
  end

  describe "succession of the frozen work" do
    let(:step) { described_class::Succession }

    def path(steps, item: 30)
      described_class.succession_path(10, steps, item)
    end

    it "accepts the original owner alone, and a superseded accepted predecessor ending at this paycheck" do
      expect(path([])).to eq([ [ 10 ], nil ])
      steps = [ step.new(predecessor_id: 10, successor_id: 20, accepted: true, superseded: true),
        step.new(predecessor_id: 20, successor_id: 30, accepted: true, superseded: false) ]
      expect(path(steps)).to eq([ [ 10, 20, 30 ], nil ])
    end

    it "refuses an ambiguous, cyclic, pending, competing or disconnected succession" do
      expect(path([ step.new(predecessor_id: 10, successor_id: 20, accepted: true, superseded: true),
        step.new(predecessor_id: 10, successor_id: 21, accepted: true, superseded: true) ]).last).to match(/ambiguous/)
      expect(path([ step.new(predecessor_id: 10, successor_id: 20, accepted: true, superseded: true),
        step.new(predecessor_id: 20, successor_id: 10, accepted: true, superseded: true) ]).last).to match(/cycle/)
      expect(path([ step.new(predecessor_id: 10, successor_id: 20, accepted: false, superseded: true) ]).last).to match(/pending/)
      expect(path([ step.new(predecessor_id: 10, successor_id: 20, accepted: true, superseded: false) ]).last).to match(/already owns/)
      expect(path([ step.new(predecessor_id: 10, successor_id: 20, accepted: true, superseded: true),
        step.new(predecessor_id: 55, successor_id: 56, accepted: true, superseded: true) ]).last).to match(/disconnected/)
    end
  end

  it "stays on the connected-source path with the gate off" do
    enable_detached_gate!("false")
    expect { record_proof! }.to raise_error(Timekeeping::Retirement::DetachedCheckCorrectionGate::Refused)
    expect { void_original! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /issued or clearing evidence/)
  end
end

# p5.04 (#901): a correction AIRE accepted before it was detached keeps working
# afterwards, read offline: its remote void receipt and remote acceptance,
# with no new local proof and no client.
RSpec.describe "A pre-detachment AIRE correction read offline", :detached_check_corrections do
  include_context "detached AIRE correction fixtures"

  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  def accepted_response(link)
    payload = link.payload
    { "entry_processing" => payload.except("obligation_correction").merge("metadata" => payload.fetch("metadata").deep_dup),
      "obligation_correction" => { "binding_id" => link.id.to_s, "request_digest" => link.request_digest,
        "command" => payload.fetch("obligation_correction") },
      "integration" => { "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0", "source_type" => "aire_services",
        "source_instance_id" => instance_id, "capabilities" => source.source_capabilities } }
  end

  it "plans, proves the accepted chain and releases payment after the source is detached" do
    allocation
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: original_period, actor: actor, reason: "Correct the mistaken deduction")
    correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
      reason: "Correct the mistaken deduction")
    item = correction.payroll_items.find_by!(employee: employee)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    correction.update!(status: "calculated")
    lifecycle = PayPeriodLifecycleService.new(pay_period: correction, actor: actor)
    lifecycle.approve!
    lifecycle.commit!
    link = item.reload.time_tracking_financial_correction_links.sole
    link.accept!(accepted_response(link))
    AirePayrollEntryAcknowledgement.where(company_id: company.id).find_each { |receipt| receipt.mark_delivered!(at: Time.current) }

    source.update!(active: false)
    enable_detached_gate!
    allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")

    service = TimeTracking::FinancialCorrectionService.new(pay_period: correction.reload)
    rows = service.plans
    expect(rows.sole[:void_receipt]).to be_a(AirePayrollEntryAcknowledgement)
    expect(service.accepted_chain_proof!(link.reload)).to include(void_event_id: rows.sole[:void_receipt].event_id)
    expect(TimeTracking::FinancialCorrectionService.require_payment_ready!(item.reload)).to be(true)
    expect(CheckNonClearingProof.count).to eq(0)
  end
end

# p5.04 (#901): a payroll voided while AIRE was connected, corrected for the
# first time only after AIRE is detached, needs local bank proof for its
# check. The AIRE void receipt alone never stands in, and the refusal is a
# clean error.
RSpec.describe "A new detached correction after a remote-only void", :detached_check_corrections do
  include_context "detached AIRE correction fixtures"

  it "refuses cleanly instead of taking the remote void as local evidence" do
    allocation
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: original_period,
      actor: actor, reason: "Correct the mistaken deduction")
    AirePayrollEntryAcknowledgement.where(company_id: company.id).find_each { |receipt| receipt.mark_delivered!(at: Time.current) }
    expect(AirePayrollEntryAcknowledgement.where(payroll_item: original_item, status: "payment_voided")).to exist
    source.update!(active: false)
    enable_detached_gate!
    allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")

    correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
      reason: "Correct the mistaken deduction")
    item = correction.payroll_items.find_by!(employee: employee)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    correction.update!(status: "calculated")
    lifecycle = PayPeriodLifecycleService.new(pay_period: correction, actor: actor)
    lifecycle.approve!
    expect { lifecycle.commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /active bank non-clearing proof/)
    expect(TimeTrackingFinancialCorrectionLink.where(payroll_item: item)).to be_empty
  end
end
