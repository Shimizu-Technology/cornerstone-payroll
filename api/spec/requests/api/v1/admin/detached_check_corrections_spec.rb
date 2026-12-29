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

      post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { expected_check_number: item.check_number, reason: "Lost in the mail" }, as: :json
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
      post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { expected_check_number: item.check_number, reason: "Lost in the mail" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::LOCKED_OUT[:reprint])

      post "/api/v1/admin/payroll_items/#{item.id}/void", params: { expected_check_number: item.check_number, reason: "Employee lost this check" }, as: :json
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
      post "/api/v1/admin/payroll_items/#{quiet.item.id}/void", params: { expected_check_number: quiet.item.check_number, reason: "Employee lost this check" }, as: :json
      expect(response.parsed_body["error"]).to eq(policy::VOID_NEEDS_PROOF)

      post_proof("whole_payroll_void_proof", stop_payment_params(check))
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/admin/payroll_items/#{item.id}/void", params: { expected_check_number: item.check_number, reason: "Employee lost this check" }, as: :json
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

    describe "a replacement released only while the original stays blocked" do
      def released?(target)
        target.reload.ensure_financial_source_payment_ready!
        true
      rescue policy::Refusal
        false
      end

      it "holds the replacement's PDF, print mark and delivery once the original's stop payment lapses, until it is renewed" do
        reissue!(check, stop_payment_expires_on: PayrollBusinessClock.today.iso8601)
        proof = CheckNonClearingProof.sole
        today = PayrollBusinessClock.today
        expect(released?(item)).to be(true)

        allow(PayrollBusinessClock).to receive(:today).and_return(today + 1)
        get "/api/v1/admin/payroll_items/#{item.id}/check"
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq(policy::ORIGINAL_STOP_LAPSED)
        expect { item.reload.mark_printed!(user: check.admin) }.to raise_error(ArgumentError, policy::ORIGINAL_STOP_LAPSED)
        expect do
          item.reload.mark_delivered!(user: check.admin, delivered_on: today.iso8601, delivery_method: "hand_delivery", attestation: true,
            expected_check_number: item.check_number, expected_net_pay: item.net_pay.to_s, expected_fingerprint: item.issue_fingerprint,
            year_change_confirmed: true)
        end.to raise_error(ArgumentError, policy::ORIGINAL_STOP_LAPSED)
        expect { PayrollItem.record_batch_download!(check.period, [ item.reload ], user: check.admin) }
          .to raise_error(ArgumentError, policy::ORIGINAL_STOP_LAPSED)
        expect(item.reload.check_events.where(check_number: item.check_number, event_type: %w[printed delivered batch_downloaded])).to be_empty

        post_proof("stop_payment_renewal", stop_payment_params(check, original_check_number: "9000", original_amount_cents: "51234",
          prior_proof_id: proof.id.to_s, confirmed_on: today.iso8601, stop_payment_expires_on: (today + 90).iso8601))
        expect(response).to have_http_status(:created), response.body
        expect(released?(item)).to be(true)
        get "/api/v1/admin/payroll_items/#{item.id}/check"
        expect(response).to have_http_status(:ok)
      end

      it "judges only the renewal tip: a newer, shorter renewal replaces an older, longer expiry" do
        today = PayrollBusinessClock.today
        reissue!(check, stop_payment_expires_on: (today + 180).iso8601)
        root = CheckNonClearingProof.sole
        renewal = stop_payment_params(check, original_check_number: "9000", original_amount_cents: "51234",
          prior_proof_id: root.id.to_s, stop_payment_expires_on: (today + 10).iso8601)
        post_proof("stop_payment_renewal", renewal)
        expect(response).to have_http_status(:created), response.body
        tip = CheckNonClearingProof.where(prior_proof_id: root.id).sole
        expect(root.renewal_tip).to eq(tip)
        expect(root.effective_stop_payment_expires_on).to eq(today + 10)
        expect(root.active_on?(today + 20)).to be(false)

        allow(PayrollBusinessClock).to receive(:today).and_return(today + 20)
        expect(released?(item)).to be(false)
        expect { item.reload.ensure_financial_source_payment_ready! }.to raise_error(policy::Refusal, policy::ORIGINAL_STOP_LAPSED)

        # The root is no longer the tip, so it cannot be renewed again.
        post_proof("stop_payment_renewal", renewal.merge(idempotency_key: "renew-the-root-again", stop_payment_expires_on: (today + 200).iso8601))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/already renewed/)
      end

      it "keeps the hold after the flag is turned off in a demo or rehearsal scope" do
        today = PayrollBusinessClock.today
        reissue!(check, stop_payment_expires_on: today.iso8601)
        enable_detached_gate!("false")
        allow(PayrollBusinessClock).to receive(:today).and_return(today + 1)
        expect(Timekeeping::Retirement::DetachedCheckCorrectionGate.eligible_scope?(check.company)).to be(true)
        expect { item.reload.ensure_financial_source_payment_ready! }.to raise_error(policy::Refusal, policy::ORIGINAL_STOP_LAPSED)
      end

      it "never runs the proof check for a live real company in production, even with the flag on" do
        allow(Rails.env).to receive(:production?).and_return(true)
        expect(Timekeeping::Retirement::DetachedCheckCorrectionGate.eligible_scope?(check.company)).to be(false)
        expect(policy).not_to receive(:verify_release!)
        expect(CheckNonClearingProof).not_to receive(:where)
        item.reload.ensure_financial_source_payment_ready!
      end

      it "holds the replacement once the original shows an unreversed clearing" do
        reissue!(check)
        allow(policy).to receive(:cleared?).and_call_original
        allow(policy).to receive(:cleared?).with(have_attributes(id: item.id), "9000").and_return(true)
        get "/api/v1/admin/payroll_items/#{item.id}/check"
        expect(response.parsed_body["error"]).to eq(policy::ORIGINAL_CLEARED)
        expect(released?(item)).to be(false)
      end
    end

    describe "the whole-payroll void never skips a voided or unnumbered paycheck" do
      def blockers(period)
        PayrollRevisionPaymentPreflight.new(pay_period: period).call[:blockers]
      end

      it "refuses a check voided earlier without bank proof" do
        item.update_columns(voided: true, voided_at: Time.current)
        expect(blockers(check.period)).to include("Employee check 9000: record verified bank non-clearing proof before voiding this detached AIRE payroll")
        expect do
          PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: check.period,
            actor: check.admin, reason: "Correct the detached legacy payroll")
        end.to raise_error(PayPeriodCorrectionService::InvalidStateError, /non-clearing proof/)
        expect(check.period.reload).not_to be_voided
      end

      it "refuses a zero-net statement that still carries check evidence, and passes a true zero-net statement" do
        zero = build_legacy_check!(company: check.company, check_number: "9080", delivered: false, fence: false)
        zero.item.update_columns(net_pay: 0, check_number: nil, check_prepared_at: nil, check_printed_at: nil)
        expect(blockers(zero.period)).to include("Paycheck #{zero.item.id}: record verified bank non-clearing proof before voiding this detached AIRE payroll")

        clean = create(:payroll_item, pay_period: check.period, employee: create(:employee, company: check.company), company: check.company,
          net_pay: 0, gross_pay: 0, check_number: nil, hours_worked: 1, overtime_hours: 0)
        TimeTrackingEntryAllocation.create!(check.allocation.attributes.except("id", "created_at", "updated_at").merge(
          "payroll_item_id" => clean.id, "employee_id" => clean.employee_id, "source_time_entry_id" => "42", "line_key" => "flight:42",
          "regular_hours" => 1, "overtime_hours" => 0, "total_hours" => 1))
        expect(TimeTracking::FinancialCorrectionService.instrumentless?(clean)).to be(true)
        expect(blockers(check.period).grep(/Paycheck #{clean.id}/)).to be_empty
      end
    end

    describe "print runs" do
      let(:bytes) { "%PDF-1.4 detached package" }

      def print_run(source_id, check_number: item.check_number, amount: "512.34")
        CheckPrintRun.create!(company: check.company, pay_period: check.period, created_by: check.admin, status: "confirmed",
          check_stock_type: check.company.check_stock_type, starting_slot: 1, selected_count: 1,
          manifest: [ { "source_type" => "payroll_item", "source_id" => source_id, "check_number" => check_number, "amount" => amount } ],
          storage_key: "check-print-runs/p504-#{SecureRandom.hex(4)}.pdf", filename: "p504.pdf", sha256: Digest::SHA256.hexdigest(bytes),
          byte_size: bytes.bytesize, generated_at: Time.current, confirmed_at: Time.current, confirmed_by: check.admin)
      end

      before { allow_any_instance_of(R2StorageService).to receive(:download).and_return(bytes) }

      it "reads the stored bytes first, then the check write lock before the release fence, and verifies a string manifest ID" do
        run = print_run(item.id.to_s)
        storage = instance_double(R2StorageService)
        allow(R2StorageService).to receive(:new).and_return(storage)
        expect(storage).to receive(:download).ordered.and_return(bytes)
        expect(CheckWriteLock).to receive(:lock!).ordered.and_call_original
        expect(PayrollSourceFreshness).to receive(:fence_release!).ordered.and_call_original
        get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
        expect(response).to have_http_status(:ok), response.body
        expect(response.body).to eq(bytes)
      end

      it "refuses a confirmed run whose string-ID paycheck was reissued since, and one with an unreadable ID" do
        run = print_run(item.id.to_s)
        reissue!(check)
        get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to eq(policy::STALE_PDF)

        broken = print_run(item.id.to_s)
        broken.update_columns(manifest: [ { "source_type" => "payroll_item", "source_id" => "#{item.id}x", "check_number" => "9001", "amount" => "512.34" } ])
        get "/api/v1/admin/check_print_runs/#{broken.id}/pdf"
        expect(response).to have_http_status(:conflict)
      end
    end

    describe "lock order" do
      it "locks organization, company, period, paycheck, allocations, links and proofs in that order before writing proof" do
        statements = []
        counter = lambda do |*, payload|
          table = payload[:sql][/FROM "(\w+)".* FOR (?:KEY SHARE|SHARE|NO KEY UPDATE|UPDATE)/m, 1]
          statements << table if table
        end
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { reissue!(check) }
        order = %w[organizations companies pay_periods payroll_items time_tracking_entry_allocations
          time_tracking_financial_correction_links check_non_clearing_proofs]
        positions = order.map { |table| statements.index(table) }
        expect(positions).to all(be_present), statements.inspect
        expect(positions).to eq(positions.sort), statements.inspect
      end

      it "refuses a proof written outside the check write lock" do
        attributes = { company_id: check.company.id, pay_period_id: check.period.id, payroll_item_id: item.id }
        expect { CheckNonClearingProof.new(attributes).send(:require_check_write_lock) }
          .to raise_error(CheckWriteLock::Error, /CheckWriteLock first/)
      end
    end

    describe "the AIRE cockpit with the source detached" do
      let(:reviewer) { create(:user, company: check.company, organization: check.company.organization, role: "org_admin") }

      before do
        create(:aire_payroll_calendar_period, company: check.company, time_tracking_source: check.source, pay_period: check.period)
        allow_any_instance_of(Api::V1::Admin::AirePayrollCockpitsController).to receive(:current_company_id).and_return(check.company.id)
        allow_any_instance_of(Api::V1::Admin::AirePayrollCockpitsController).to receive(:current_user).and_return(reviewer)
        expect(TimeTracking::Client).not_to receive(:new)
        expect(TimeTracking::Client).not_to receive(:for_payroll_actor)
      end

      it "serves saved history and refuses live reads without building a client" do
        get "/api/v1/admin/pay_periods/#{check.period.id}/aire_payroll_cockpit"
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to include("detached")

        get "/api/v1/admin/pay_periods/#{check.period.id}/aire_payroll_cockpit/manual_review"
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("source_available" => false)

        get "/api/v1/admin/pay_periods/#{check.period.id}/aire_payroll_cockpit/payment_evidence"
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("source_available" => false)
      end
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
        end.to raise_error(policy::Refusal, policy::RETIRED_PDF) # the stale copy still names the retired #9000
        run = instance_double(CheckPrintRun, company_id: check.company.id, pay_period_id: check.period.id, pay_period: check.period,
          manifest: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => "9000", "amount" => "512.34" } ])
        expect do
          ApplicationRecord.transaction do
            CheckWriteLock.lock!(company_id: check.company.id, pay_period_ids: [ check.period.id ])
            policy.verify_print_run!(run)
          end
        end.to raise_error(policy::Refusal, policy::STALE_PDF)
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
