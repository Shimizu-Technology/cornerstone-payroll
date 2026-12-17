# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): holds that must outlast the moment they were set. Proof-backed
# PDF holds survive the flag being turned off, a print-run download is
# decided under the check write lock after its storage read, a retired
# original's clearing is recorded through the check register, the reissued
# check can still be retired for a whole-payroll void, and a single-paycheck
# reversal is never held by another paycheck's detached check.
RSpec.describe "Detached legacy check holds", :check_write_guard, :detached_check_corrections, type: :request do
  let(:policy) { Timekeeping::Retirement::DetachedInstrumentRetirementPolicy }
  let(:gate) { Timekeeping::Retirement::DetachedCheckCorrectionGate }
  let!(:check) { build_legacy_check! }
  let(:item) { check.item }
  let(:bytes) { "%PDF-1.4 detached package" }

  def post_proof(action, params)
    post "/api/v1/admin/payroll_items/#{item.id}/detached_check_corrections/#{action}", params: params, as: :json
  end

  def released?(target)
    target.reload.ensure_financial_source_payment_ready!
    true
  rescue policy::Refusal
    false
  end

  def print_run(check_number: item.check_number)
    CheckPrintRun.create!(company: check.company, pay_period: check.period, created_by: check.admin, status: "confirmed",
      check_stock_type: check.company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => check_number, "amount" => "512.34" } ],
      storage_key: "check-print-runs/p504-#{SecureRandom.hex(4)}.pdf", filename: "p504.pdf", sha256: Digest::SHA256.hexdigest(bytes),
      byte_size: bytes.bytesize, generated_at: Time.current, confirmed_at: Time.current, confirmed_by: check.admin)
  end

  def void_period!(period)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period,
      actor: check.admin, reason: "Correct the detached legacy payroll")
  end

  describe "PDF holds after the flag is turned off" do
    before { enable_detached_gate! }

    it "keeps the single PDF, batch PDF and confirmed print run of a reissued check refused" do
      stale = PayrollItem.find(item.id)
      run = print_run
      reissue!(check)
      enable_detached_gate!("false")
      expect(gate.eligible_scope?(check.company)).to be(true)
      allow_any_instance_of(R2StorageService).to receive(:download).and_return(bytes)

      expect { policy.with_verified_pdf(stale) { raise "rendered" } }.to raise_error(policy::Refusal, policy::STALE_PDF)
      expect { PayrollItem.record_batch_download!(check.period, [ stale ], user: check.admin) }
        .to raise_error(policy::Refusal, policy::STALE_PDF)
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq(policy::STALE_PDF)
      expect(CheckEvent.where(event_type: "batch_downloaded")).to be_empty
    end

    it "keeps a check retired by whole-payroll proof unprintable" do
      post_proof("whole_payroll_void_proof", stop_payment_params(check))
      expect(response).to have_http_status(:created), response.body
      enable_detached_gate!("false")

      get "/api/v1/admin/payroll_items/#{item.id}/check"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(policy::RETIRED_PDF)
    end

    it "never reads proof for a live real company in production" do
      enable_detached_gate!("false")
      allow(Rails.env).to receive(:production?).and_return(true)
      expect(CheckNonClearingProof).not_to receive(:exists?)
      expect(CheckNonClearingProof).not_to receive(:where)
      expect(policy.with_verified_pdf(item) { :rendered }).to eq(:rendered)
      expect(policy.verify_batch!(check.period, [ item ])).to be_nil
    end
  end

  describe "a print-run download decided after its storage read" do
    it "refuses the package when a detached reissue commits during the storage read" do
      run = print_run
      expect(policy.print_run_applies?(run)).to be(false)
      allow_any_instance_of(R2StorageService).to receive(:download) do
        enable_detached_gate!
        reissue!(check)
        bytes
      end

      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq(policy::STALE_PDF)
      expect(response.body).not_to include(bytes)
      expect(item.reload.check_number).to eq("9001")
    end
  end

  describe "the bank clearing of a retired original, through the check register" do
    before { enable_detached_gate! }

    def record(event_type, idempotency_key:, **extra)
      post "/api/v1/admin/check_register/events", params: { event: {
        source_type: "payroll_item", source_id: item.id, event_type: event_type, effective_on: PayrollBusinessClock.today.iso8601,
        evidence_type: "bank_statement", evidence_reference: "STATEMENT-9000", idempotency_key: idempotency_key
      }.merge(extra) }, as: :json
    end

    it "records #9000 cleared, which holds the #9001 replacement until the clearing is reversed" do
      reissue!(check)
      expect(item.reload.check_number).to eq("9001")
      expect(released?(item)).to be(true)

      # Without the instrument, the current check is reconciled as before.
      record("cleared", idempotency_key: "current-check")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Only an issued check can be marked cleared")

      record("cleared", idempotency_key: "unrelated-check", instrument_check_number: "9999")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/not a retired check of this paycheck/)

      record("replacement_required", idempotency_key: "retired-replacement", instrument_check_number: "9000",
        reason: "The bank asks for a replacement")
      expect(response).to have_http_status(:unprocessable_entity)

      record("cleared", idempotency_key: "retired-cleared", instrument_check_number: "009000")
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["event"]).to include("check_number" => "9000", "amount" => "512.34")
      expect(policy.cleared?(item, "9000")).to be(true)
      expect(CheckReconciliationStatus.for(item.reload)).not_to eq("cleared")
      expect(released?(item)).to be(false)
      get "/api/v1/admin/payroll_items/#{item.id}/check"
      expect(response.parsed_body["error"]).to eq(policy::ORIGINAL_CLEARED)

      record("cleared", idempotency_key: "retired-cleared", instrument_check_number: "009000")
      expect(response).to have_http_status(:created)
      expect(CheckReconciliationEvent.where(payroll_item_id: item.id).count).to eq(1)

      record("clearing_reversed", idempotency_key: "retired-reversed", instrument_check_number: "9000",
        reason: "The bank reversed the clearing in error")
      expect(response).to have_http_status(:created), response.body
      expect(released?(item)).to be(true)
    end
  end

  describe "whole-payroll proof for a reissued check" do
    before { enable_detached_gate! }

    it "retires #9001 through the original #9000 receipt, and the payroll voids" do
      reissue!(check)
      post_proof("whole_payroll_void_proof", stop_payment_params(check, original_check_number: "9001"))
      expect(response).to have_http_status(:created), response.body
      expect(CheckNonClearingProof.where(operation_kind: CheckNonClearingProof::WHOLE_PAYROLL_VOID).sole)
        .to have_attributes(original_check_number: "9001")

      void_period!(check.period)
      expect(check.period.reload).to be_voided
      expect(item.reload).to be_voided
    end

    it "never takes a receipt from a check the paycheck's own reissues do not reach" do
      item.update_columns(check_number: "9002")
      post_proof("whole_payroll_void_proof", stop_payment_params(check, original_check_number: "9002"))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/exact AIRE receipt is missing or changed/)
      expect(CheckNonClearingProof.count).to eq(0)
    end
  end

  describe "the payment preflight" do
    before { enable_detached_gate! }

    it "lists the delivered checks it accepted on bank proof" do
      post_proof("whole_payroll_void_proof", stop_payment_params(check))
      result = PayrollRevisionPaymentPreflight.new(pay_period: check.period).call
      expect(result[:eligible]).to be(true), result[:blockers].inspect
      expect(result[:bank_proof_backed_payroll_item_ids]).to eq([ item.id ])
      expect(result[:employee_checks].find { |row| row[:id] == item.id }).to include(bank_proof_backed: true)
    end

    it "scopes a single-paycheck reversal to its own paycheck" do
      other = create(:payroll_item, pay_period: check.period, employee: create(:employee, company: check.company), company: check.company,
        check_number: nil, net_pay: 0, gross_pay: 0)
      detached_blocker = "Employee check 9000: record verified bank non-clearing proof before voiding this detached AIRE payroll"

      expect(PayrollRevisionPaymentPreflight.new(pay_period: check.period).call[:blockers]).to include(detached_blocker)
      single = PayrollRevisionPaymentPreflight.new(pay_period: check.period, payroll_item: other).call
      expect(single[:blockers]).not_to include(detached_blocker)
      expect(single[:bank_proof_backed_payroll_item_ids]).to eq([])
    end
  end
end
