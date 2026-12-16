# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): one locked instrument-retirement policy for every check entry
# point on a legacy AIRE paycheck while the prior timekeeping service is
# detached, and the dark endpoints that record proof. With the gate off every
# entry point answers exactly as before.
RSpec.describe "Detached legacy check corrections", :check_write_guard, :detached_check_corrections, type: :request do
  let(:policy) { Timekeeping::Retirement::DetachedInstrumentRetirementPolicy }
  let!(:check) { build_legacy_check! }
  let(:item) { check.item }

  def post_proof(action, params)
    post "/api/v1/admin/payroll_items/#{item.id}/detached_check_corrections/#{action}", params: params, as: :json
  end

  context "with the gate off" do
    it "hides the endpoints and leaves every entry point on its existing path" do
      expect(TimeTrackingSource).not_to receive(:where)
      expect(policy.applies?(item)).to be(false)

      post_proof("reissue", stop_payment_params(check))
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { reason: "Lost in the mail" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("The connected time source must verify payment cancellation support before retiring this check.")
      expect(CheckNonClearingProof.count).to eq(0)
    end

    it "refuses a validated-rehearsal-only gate for a real production company" do
      enable_detached_gate!
      allow(Rails.env).to receive(:production?).and_return(true)
      expect(Timekeeping::Retirement::DetachedCheckCorrectionGate.enabled_for?(check.company)).to be(false)
      expect(Timekeeping::Retirement::DetachedCheckCorrectionGate.enabled_for?(check.company,
        env: { "RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED" => " TRUE " })).to be(false)
      demo = instance_double(Company, demo?: true)
      expect(Timekeeping::Retirement::DetachedCheckCorrectionGate.enabled_for?(demo,
        env: { "RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED" => " TRUE " })).to be(true)
    end
  end

  context "with the gate on" do
    before { enable_detached_gate! }

    it "records a reissue, replays it, and refuses a changed request under the key" do
      params = stop_payment_params(check)
      post_proof("reissue", params)
      expect(response).to have_http_status(:created), response.body
      result = response.parsed_body["result"]
      expect(result).to include("replacement_check_number" => "9001", "final_disposition" => "original_check_retired_replacement_issued")

      post_proof("reissue", params)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("replayed" => true, "result" => result)

      post_proof("reissue", params.merge(reason: "Another reason for this check"))
      expect(response).to have_http_status(:conflict)
    end

    it "refuses a reprint, standalone void, replacement, payment-method change and renumbering of the detached check" do
      post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { reason: "Lost in the mail" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::LOCKED_OUT[:reprint])

      post "/api/v1/admin/payroll_items/#{item.id}/void", params: { reason: "Employee lost this check" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::VOID_NEEDS_PROOF)

      prepared = build_legacy_check!(company: check.company, check_number: "9060", delivered: false, fence: false)
      patch "/api/v1/admin/payroll_items/#{prepared.item.id}/check_number", params: { check_number: "9300", reason: "Matched the stock" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::LOCKED_OUT[:renumber])
      expect(prepared.item.reload.check_number).to eq("9060")

      replace = ReplaceCheckService.new(payroll_item: item, corrected_inputs: { bonus: 10 }, reason: "Corrected bonus amount", actor: check.admin)
      expect { replace.send(:assert_replaceable!) }.to raise_error(ReplaceCheckService::InvalidStateError, policy::LOCKED_OUT[:replace])

      expect do
        PayrollPaymentMethodService.new(payroll_item: item, actor: check.admin, method: "direct_deposit",
          reason: "Original instrument recovered and cancelled", confirm_not_paid: true, retire_existing_check: true,
          confirm_check_cancelled: true, cancellation_evidence_reference: "Bank stop", expected_check_number: "9000").call
      end.to raise_error(PayrollPaymentMethodService::Error, policy::LOCKED_OUT[:payment_method])

      expect(item.reload).to have_attributes(check_number: "9000", voided: false, payment_delivery_method: "paper_check")
    end

    it "voids the check only with active whole-payroll proof, and never through an absent-activity early return" do
      # Never delivered, only prepared: the bridge's absent-delivery path is never taken as proof.
      quiet = build_legacy_check!(company: check.company, check_number: "9050", delivered: false, fence: false)
      post "/api/v1/admin/payroll_items/#{quiet.item.id}/void", params: { reason: "Employee lost this check" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::VOID_NEEDS_PROOF)

      post_proof("whole_payroll_void_proof", stop_payment_params(check))
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/admin/payroll_items/#{item.id}/void", params: { reason: "Employee lost this check" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload).to be_voided
    end

    it "refuses a lapsed stop payment at release time, and accepts it again after an append-only renewal" do
      post_proof("whole_payroll_void_proof", stop_payment_params(check, stop_payment_expires_on: PayrollBusinessClock.today.iso8601))
      proof = CheckNonClearingProof.sole
      tomorrow = PayrollBusinessClock.today + 1
      expect(policy.active_retirement(item.reload, on: tomorrow)).to be_nil
      renewal = stop_payment_params(check, prior_proof_id: proof.id.to_s, stop_payment_expires_on: (tomorrow + 90).iso8601,
        evidence_reference: "BANK-STOP-RENEWED")
      post_proof("stop_payment_renewal", renewal)
      expect(response).to have_http_status(:created), response.body
      expect(policy.active_retirement(item.reload, on: tomorrow)).to eq(proof)
      expect(CheckNonClearingProof.count).to eq(2)
      expect(CheckNonClearingProof.find(proof.id).attributes).to eq(proof.attributes)
    end

    it "renews a reissued check's stop payment after its number changed" do
      post_proof("reissue", stop_payment_params(check))
      proof = CheckNonClearingProof.sole
      post_proof("stop_payment_renewal", stop_payment_params(check, original_check_number: "9000", original_amount_cents: "51234",
        prior_proof_id: proof.id.to_s, stop_payment_expires_on: (PayrollBusinessClock.today + 365).iso8601))
      expect(response).to have_http_status(:created), response.body
      expect(proof.effective_stop_payment_expires_on).to eq(PayrollBusinessClock.today + 365)
    end

    it "takes the direct clearing history, not the status, even after the check is voided" do
      reconcile!(item, "cleared")
      item.update_columns(voided: true)
      expect(CheckReconciliationStatus.for(item.reload)).to eq("voided")
      expect(policy.cleared?(item, "009000")).to be(true)
    end

    describe "check PDFs" do
      it "refuses a stale single check, batch package or print run after the check is reissued" do
        stale = PayrollItem.find(item.id)
        reissue!(check)

        expect do
          policy.with_verified_pdf(stale) { raise "rendered" }
        end.to raise_error(policy::Refusal, policy::STALE_PDF)
        expect do
          PayrollItem.record_batch_download!(check.period, [ stale ], user: check.admin)
        end.to raise_error(policy::Refusal, policy::STALE_PDF)
        run = instance_double(CheckPrintRun, company_id: check.company.id, pay_period_id: check.period.id, pay_period: check.period,
          manifest: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => "9000", "amount" => "512.34" } ])
        expect { ApplicationRecord.transaction { policy.verify_print_run!(run) } }.to raise_error(policy::Refusal, policy::STALE_PDF)
        expect(CheckEvent.where(event_type: "batch_downloaded")).to be_empty
      end

      it "never serves a check number retired by proof, and serves the live replacement" do
        post_proof("whole_payroll_void_proof", stop_payment_params(check))
        get "/api/v1/admin/payroll_items/#{item.id}/check"
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq(policy::RETIRED_PDF)

        other = build_legacy_check!(company: check.company, check_number: "9070", fence: false)
        reissue!(other)
        get "/api/v1/admin/payroll_items/#{other.item.id}/check"
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("application/pdf")
      end
    end
  end
end
