# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): an authorized void and reissue of a legacy AIRE paper check
# while the prior timekeeping service is detached, only with positive bank
# non-clearing proof, for exactly the same pay, idempotently, under the check
# write lock, and dark unless the gate is on.
RSpec.describe Timekeeping::Retirement::DetachedCheckReissueService, :check_write_guard, :detached_check_corrections do
  let!(:check) { build_legacy_check! }
  let(:item) { check.item }

  before { enable_detached_gate! }

  def money(record)
    record.reload.attributes.slice("gross_pay", "net_pay", "withholding_tax", "social_security_tax", "medicare_tax",
      "total_deductions", "hours_worked", "overtime_hours", "voided")
  end

  it "retires the original with proof and issues the replacement for exactly the same pay, with no AIRE receipt sent" do
    before_money = money(item)
    receipts = AirePayrollEntryAcknowledgement.count
    allocation = check.allocation.attributes

    outcome = nil
    writes = CheckWriteGuard.watch { outcome = reissue!(check) }

    expect(CheckWriteGuard.unlocked(writes)).to be_empty
    expect(outcome.replayed).to be(false)
    proof = CheckNonClearingProof.sole
    expect(proof).to have_attributes(operation_kind: "detached_check_reissue", original_check_number: "9000",
      normalized_check_number: "9000", original_amount_cents: 51_234, replacement_check_number: "9001")
    expect(proof.result_payload).to include("final_disposition" => "original_check_retired_replacement_issued",
      "original_check_number" => "9000", "replacement_check_number" => "9001", "actor_user_id" => check.admin.id)
    expect(item.reload).to have_attributes(check_number: "9001", reprint_of_check_number: "9000", check_printed_at: nil,
      check_prepared_at: nil, voided: false)
    expect(money(item)).to eq(before_money)
    void_event = CheckEvent.find(proof.result_payload.fetch("void_check_event_id"))
    expect(void_event).to have_attributes(event_type: "voided", check_number: "9000")
    expect(void_event.details).to include("payroll_obligation_retained" => true, "payment_delivery_change" => false)
    expect(CheckEvent.find(proof.result_payload.fetch("reprint_check_event_id"))).to have_attributes(event_type: "reprinted", check_number: "9001")
    expect(AuditLog.find(proof.result_payload.fetch("audit_log_id")).action).to eq("detached_check_reissue")
    # Obligation and reserved hours stay with this paycheck; nothing goes to AIRE.
    expect(AirePayrollEntryAcknowledgement.count).to eq(receipts)
    expect(check.allocation.reload.attributes).to eq(allocation)
  end

  it "replays a retry with the same key and request verbatim: no second number, event or audit" do
    params = stop_payment_params(check)
    first = described_class.new(payroll_item: item, actor: check.admin, params: params).call
    counts = [ CheckEvent.count, AuditLog.count, CheckNonClearingProof.count, check.company.reload.next_check_number ]

    again = described_class.new(payroll_item: PayrollItem.find(item.id), actor: check.admin, params: params).call

    expect(again.replayed).to be(true)
    expect(again.payload).to eq(first.payload)
    expect([ CheckEvent.count, AuditLog.count, CheckNonClearingProof.count, check.company.reload.next_check_number ]).to eq(counts)
    expect(item.reload.check_number).to eq("9001")
  end

  it "refuses a different request under a used key, and a second retirement of the retired check" do
    params = stop_payment_params(check)
    described_class.new(payroll_item: item, actor: check.admin, params: params).call

    expect { described_class.new(payroll_item: item, actor: check.admin, params: params.merge(reason: "A different reason entirely")).call }
      .to raise_error(Timekeeping::Retirement::DetachedProofWrite::IdempotencyConflict)
    expect { reissue!(check, original_check_number: "9000", original_amount_cents: "51234") }
      .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /number changed/)
    expect(CheckNonClearingProof.count).to eq(1)
    expect(item.reload.check_number).to eq("9001")
  end

  it "is dark with the gate off and refuses an actor without whole-payroll authority, before any replay is read" do
    params = stop_payment_params(check)
    described_class.new(payroll_item: item, actor: check.admin, params: params).call
    enable_detached_gate!("false")
    expect { described_class.new(payroll_item: item, actor: check.admin, params: params).call }
      .to raise_error(Timekeeping::Retirement::DetachedCheckCorrectionGate::Refused)

    enable_detached_gate!
    accountant = create(:user, company: check.company, organization: check.company.organization, role: "accountant")
    expect { described_class.new(payroll_item: item, actor: accountant, params: params).call }
      .to raise_error(Timekeeping::Retirement::DetachedCheckCorrectionGate::Refused, /authority/)
  end

  describe "positive non-clearing proof" do
    def refused(pattern, error = Timekeeping::Retirement::NonClearingProofRequest::Invalid, **params)
      expect { reissue!(check, **params) }.to raise_error(error, pattern)
      expect(CheckNonClearingProof.count).to eq(0)
      expect(item.reload.check_number).to eq("9000")
    end

    it "never accepts a bare recovered check: only the bank's proof kinds" do
      refused(/proof kind/, proof_kind: "check_recovered_by_payer")
    end

    it "requires the payer's destruction attestation, recorded on its own, for a Positive Pay void" do
      refused(/destruction attestation/, proof_kind: "payer_destroyed_and_bank_positive_pay_voided",
        pending_presentment_disposition: "presentment_blocked_by_positive_pay_void", stop_payment_expires_on: nil)
    end

    it "refuses a Positive Pay destruction for a delivered check" do
      refused(/delivered check cannot be proven destroyed/, Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal,
        proof_kind: "payer_destroyed_and_bank_positive_pay_voided", pending_presentment_disposition: "presentment_blocked_by_positive_pay_void",
        stop_payment_expires_on: nil, destruction_attestation_reference: "PAYER-SHRED-1")
    end

    it "refuses an unresolved pending presentment disposition for the kind" do
      refused(/pending presentment/, proof_kind: "bank_dishonored_and_stop_placed", pending_presentment_disposition: "none_confirmed_by_bank")
    end

    it "refuses an expired stop payment and a future confirmation (Guam business date)" do
      refused(/expired/, confirmed_on: (PayrollBusinessClock.today - 10).iso8601, stop_payment_expires_on: (PayrollBusinessClock.today - 1).iso8601)
      refused(/future/, confirmed_on: (PayrollBusinessClock.today + 1).iso8601)
    end

    it "refuses fractional or mismatched cents and a mismatched check number" do
      refused(/whole cents/, original_amount_cents: "512.34")
      refused(/whole cents/, original_amount_cents: 512.34)
      refused(/exact net pay/, Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, original_amount_cents: "51233")
      refused(/number changed/, Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, original_check_number: "9100")
    end

    it "takes a padded copy of the number as the same check, and keeps the paycheck's own spelling" do
      check.item.update_columns(check_number: "009000")
      AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).update_all(payment_reference: "009000")
      receipts = AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).order(:id).map(&:attributes)
      reissue!(check, original_check_number: "9000")
      proof = CheckNonClearingProof.sole
      expect(proof).to have_attributes(original_check_number: "009000", normalized_check_number: "9000")
      expect(proof.result_payload).to include("original_check_number" => "009000", "normalized_check_number" => "9000")
      expect(item.reload.reprint_of_check_number).to eq("009000")
      # The original AIRE receipts are never touched, their check reference included.
      expect(AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).order(:id).map(&:attributes)).to eq(receipts)
      expect(receipts.map { |row| row["payment_reference"] }.uniq).to eq([ "009000" ])
    end

    it "refuses a cleared check" do
      reconcile!(item, "cleared")
      refused(/already cleared/, Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal)
    end

    it "accepts the check again after the clearing is reversed" do
      reconcile!(item, "cleared")
      reconcile!(item, "clearing_reversed")
      expect(reissue!(check).replayed).to be(false)
    end
  end

  describe "detached eligibility (fails closed)" do
    def refused(pattern)
      expect { reissue!(check) }.to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, pattern)
      expect(CheckNonClearingProof.count).to eq(0)
      expect(item.reload.check_number).to eq("9000")
    end

    it "requires the AIRE source retired" do
      check.source.update!(active: true)
      refused(/retired/)
    end

    it "requires a verified AIRE snapshot of this company" do
      other = create(:company)
      foreign = verified_snapshot!(other, create(:user, company: other, organization: other.organization, role: "admin"))
      expect { reissue!(check, external_workforce_snapshot_id: foreign.id.to_s) }
        .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /verified retained AIRE snapshot/)
    end

    context "without a native cutover after the payroll" do
      let!(:check) { build_legacy_check!(fence: false) }

      it "refuses" do
        refused(/before the native timekeeping cutover/)
      end
    end

    it "refuses partial or changed hours" do
      item.update_columns(hours_worked: 7)
      refused(/Partial or changed/)
    end

    it "refuses manual allocations" do
      allow(TimeTrackingManualAllocation).to receive(:where).and_call_original
      allow(TimeTrackingManualAllocation).to receive(:where).with(payroll_item_id: item.id)
        .and_return(double(where: double(not: double(exists?: true))))
      refused(/Manual or mixed/)
    end

    it "refuses an unverified employee identity" do
      TimeTrackingEntryAllocation.where(id: check.allocation.id).update_all(source_user_uuid: nil)
      refused(/employee identity/)
    end

    it "refuses an original receipt from another installation" do
      check.import.update_columns(raw_payload: check.import.raw_payload.deep_merge("integration" => { "source_instance_id" => SecureRandom.uuid }))
      refused(/receipt is missing or changed/)
    end

    it "refuses an undelivered outbox receipt with no snapshot corroboration" do
      AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).update_all(delivered_at: nil)
      refused(/never confirmed/)
    end

    it "accepts an undelivered receipt the verified snapshot corroborates" do
      AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).update_all(delivered_at: nil)
      receipt = AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).order(:id).last
      snapshot = verified_snapshot!(check.company, check.admin, records: [ snapshot_event(receipt, item) ])
      expect(reissue!(check, external_workforce_snapshot_id: snapshot.id.to_s).replayed).to be(false)
    end

    {
      "event_id" => "not-the-receipt-event", "status" => "payment_cancelled", "external_payroll_item_id" => "0", "source_time_entry_id" => "999",
      "source_line_key" => "flight:999", "source_user_uuid" => "00000000-0000-0000-0000-000000000000",
      "regular_hours" => "4.00", "overtime_hours" => "2.00", "total_hours" => "7.00", "source_kind" => "carryover",
      "payment_method" => "direct_deposit", "payment_reference" => "9999"
    }.each do |field, wrong|
      it "refuses snapshot corroboration with a mismatched #{field}, and with #{field} missing" do
        AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).update_all(delivered_at: nil)
        receipt = AirePayrollEntryAcknowledgement.where(id: check.receipts.map(&:id)).order(:id).last
        [ snapshot_event(receipt, item).merge(field => wrong), snapshot_event(receipt, item).except(field) ].each do |event|
          snapshot = verified_snapshot!(check.company, check.admin, records: [ event ])
          expect { reissue!(check, external_workforce_snapshot_id: snapshot.id.to_s) }
            .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /never confirmed/)
        end
        expect(CheckNonClearingProof.count).to eq(0)
      end
    end

    it "refuses a receipt later cancelled" do
      AirePayrollEntryAcknowledgement.record_from_rows!(rows: [ check.allocation ], source_event_key: "later-void-#{SecureRandom.hex(3)}",
        status: "payment_voided", occurred_at: Time.current, payroll_item_id: item.id)
      refused(/later cancelled or voided/)
    end

    it "never reactivates a voided paycheck" do
      item.update_columns(voided: true)
      refused(/already been reversed/)
    end
  end

  it "rolls back atomically, releasing the reserved number, when the proof insert fails" do
    number = check.company.reload.next_check_number
    events = CheckEvent.count
    allow(CheckNonClearingProof).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(CheckNonClearingProof.new))

    expect { reissue!(check) }.to raise_error(ActiveRecord::RecordInvalid)

    expect([ CheckEvent.count, check.company.reload.next_check_number, item.reload.check_number ]).to eq([ events, number, "9000" ])
  end

  it "honors a chosen replacement number by identity and refuses the original" do
    expect { reissue!(check, replacement_check_number: "09000") }
      .to raise_error(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy::Refusal, /different from the original/)
    reissue!(check, replacement_check_number: "9500")
    expect(item.reload.check_number).to eq("9500")
    expect(check.company.reload.next_check_number).to eq(9501)
  end
end
