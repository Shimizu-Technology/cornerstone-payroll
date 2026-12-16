# frozen_string_literal: true

require "digest"
require "json"
require "uri"

module Timekeeping
  module Retirement
    # Proves that check corrections on legacy AIRE paychecks keep working once
    # the prior timekeeping service (AIRE) is detached (p5.04, #901):
    # - the non-clearing proof gate refuses a bare paper return, a Positive Pay
    #   void without the payer's destruction reference, an unresolved pending
    #   presentment, an expired stop payment, a future confirmation, a cleared
    #   check (also once voided) and a mismatched check number or amount;
    # - an authorized void and reissue succeeds, keeps the original number
    #   and its final disposition, replays a retry, refuses a second attempt
    #   on the retired check and refuses a stale PDF;
    # - an authorized historical financial correction succeeds on frozen
    #   direct allocations, is accepted locally and verified offline, replays,
    #   and refuses paying the same hours twice.
    #
    # Dark. The starting inventory reads in a READ ONLY transaction. The rest
    # runs in a savepoint that is always rolled back, only in a non-production
    # environment or a validated DEPLOYMENT_ENV=rehearsal build, with the
    # detached gate on: the financial lock prefix is taken first, then the
    # company's legacy sources are turned off inside it, while every outbound
    # path is refused (Isolation; NetworkFence counts HTTP and TimeTracking::Client).
    # A SHA-256 of every row of every affected table, before and after, must
    # match: nothing may escape the rollback.
    #
    # A report passes only on positive evidence. It carries IDs, codes,
    # counts, dates and digests: never a name, a reference's text or an amount.
    class CheckCorrectionDetachmentVerifier
      CONTRACT = "timekeeping_retirement_check_corrections.v1"
      REHEARSAL_CHECKS = %w[non_clearing_proof_gate detached_void_reissue detached_financial_correction].freeze
      ISOLATION_CHECK = "detached_legacy_isolation_and_rollback"
      MANDATORY_CHECKS = (REHEARSAL_CHECKS + [ ISOLATION_CHECK ]).freeze
      MAX_CANDIDATES = 200
      LABEL = "Retirement rehearsal"
      # Every lifecycle table a check correction may touch (each carries company_id).
      FINGERPRINT_TABLES = %w[
        payroll_items payroll_item_earnings payroll_item_deductions payroll_time_allocations pay_periods
        pay_period_correction_events time_tracking_sources time_tracking_entry_allocations employee_ytd_totals company_ytd_totals
        payroll_liability_postings payroll_liability_entries employee_loans loan_transactions employee_documents form500_filings
        check_print_runs check_print_generations check_non_clearing_proofs check_events check_reconciliation_events
        time_tracking_financial_correction_links aire_payroll_entry_acknowledgements audit_logs
      ].freeze

      Isolation = Cutover::LegacyContinuityGuard::Isolation
      NetworkFence = StatementSupportVerifier::NetworkFence
      Policy = DetachedInstrumentRetirementPolicy

      attr_reader :company

      def initialize(company:, actor:, now: Time.current)
        @company = company
        @actor = actor
        @now = now
      end

      def verify
        problem = containment_problem
        checks = []
        Isolation.silence_sql do
          checks << read_only("starting_inventory") { inventory_check }
          checks.concat(problem || @candidate.nil? ? not_run_checks(problem || "no_eligible_legacy_check") : rehearsal_checks)
        end
        build_report(checks, rehearsed: problem.nil? && @candidate.present?)
      end

      def self.digest(report)
        Cutover::StatementContinuityVerifier.digest(report)
      end

      private

      def containment_problem(env = ENV)
        problem = Isolation.containment_problem(env)
        return problem if problem
        return "isolated_rehearsal_required" if Rails.env.production? && env["DEPLOYMENT_ENV"].to_s != "rehearsal"
        return "detached_gate_disabled" unless DetachedCheckCorrectionGate.enabled_for?(company, env: env)
        return "actor_not_authorized" unless @actor && StaffRolePolicy.allowed?(@actor, DetachedCheckCorrectionGate::AUTHORITY) &&
          @actor.organization_id == company.organization_id

        nil
      end

      def build_report(checks, rehearsed:)
        present = checks.map { |check| check.fetch("key") }
        unproven = checks.select { |check| MANDATORY_CHECKS.include?(check.fetch("key")) && !%w[pass fail].include?(check.fetch("status")) }
          .map { |check| check.fetch("key") }
        incomplete = (unproven + (MANDATORY_CHECKS - present)).uniq
        summary = checks.map { |check| check.fetch("status") }.tally
        report = {
          "contract" => CONTRACT, "company_id" => company.id, "as_of" => PayrollBusinessClock.date_for(@now).iso8601,
          "rehearsal_ran" => rehearsed, "checks" => checks,
          "summary" => { "pass" => 0, "fail" => 0, "not_applicable" => 0, "not_run" => 0 }.merge(summary),
          "incomplete" => incomplete.any?, "incomplete_checks" => incomplete,
          "passed" => !summary.key?("fail") && incomplete.empty?
        }
        report.merge("digest_sha256" => self.class.digest(report))
      end

      def in_company(&)
        TenantScope.with_company(company.id, &)
      end

      def result(key, status, detail = {})
        { "key" => key, "status" => status }.merge(detail.empty? ? {} : { "detail" => detail })
      end

      def not_run_checks(problem)
        MANDATORY_CHECKS.map { |key| result(key, "not_run", "reason" => problem) }
      end

      def read_only(key)
        outcome = nil
        ActiveRecord::Base.while_preventing_writes do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
            outcome = yield
            raise ActiveRecord::Rollback
          end
        end
        outcome
      rescue StandardError => error
        result(key, "fail", "error_class" => error.class.name)
      end

      # Each rehearsal in its own savepoint, always rolled back.
      def rehearsal(key)
        outcome = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          outcome = yield
          raise ActiveRecord::Rollback
        end
        outcome
      rescue StandardError => error
        result(key, "fail", "error_class" => error.class.name)
      end

      # True when the block was refused (a refusal, an invalid request or a
      # database guard), rolled back either way. Any other error propagates.
      def refused?
        ActiveRecord::Base.transaction(requires_new: true) do
          yield
          raise ActiveRecord::Rollback
        end
        false
      rescue Policy::Refusal, NonClearingProofRequest::Invalid, DetachedCheckCorrectionGate::Refused,
        DetachedProofWrite::IdempotencyConflict, ActiveRecord::StatementInvalid, TimeTracking::FinancialCorrectionService::Error,
        PayPeriodCorrectionService::CorrectionError
        true
      end

      # --- The starting inventory (read-only) ---

      def inventory_check
        detail = in_company do
          fence = TimekeepingPeriodOwnershipFence.find_by(company_id: company.id)
          sources = TimeTrackingSource.where(company_id: company.id)
          @snapshot = ExternalWorkforceSnapshot.where(company_id: company.id, source_system: "aire", status: "verified").order(:id).last
          @candidate = candidate(fence)
          {
            "legacy_sources" => sources.count, "legacy_sources_active" => sources.where(active: true).count,
            "cutover_state" => fence&.state, "verified_snapshot_id" => @snapshot&.id,
            "candidate_payroll_item_id" => @candidate&.id, "candidate_pay_period_id" => @candidate&.pay_period_id,
            "existing_proofs" => CheckNonClearingProof.where(company_id: company.id).count
          }
        end
        result("starting_inventory", "pass", detail)
      end

      # The newest committed paper check before the cutover whose time came
      # wholly from one AIRE source, with its original receipt on file.
      def candidate(fence)
        return unless fence&.state == "native_active" && fence.native_effective_on.present? && @snapshot

        PayrollItem.joins(:pay_period).where(company_id: company.id, voided: false,
          pay_periods: { status: "committed", correction_status: [ nil, "correction" ] })
          .where("pay_periods.end_date < ?", fence.native_effective_on).where.not(check_number: [ nil, "" ])
          .where(id: TimeTrackingEntryAllocation.joins(:time_tracking_source)
            .where(time_tracking_sources: { source_type: "aire_services" }).select(:payroll_item_id))
          .where.not(id: TimeTrackingManualAllocation.select(:payroll_item_id))
          .order(id: :desc).limit(MAX_CANDIDATES)
          .detect do |item|
            item.net_pay.to_d.positive? && item.effective_payment_delivery_method == "paper_check" &&
              item.aire_payroll_entry_acknowledgements.where(payment_reference: item.check_number).exists?
          end
      end

      # --- The rehearsal (rolled back, prior service detached) ---

      def rehearsal_checks
        before = fingerprints
        detached = nil
        network = nil
        checks, proof = Isolation.run(company) do
          lock_financial_prefix!
          detached = detach_legacy_sources
          outcome, network = NetworkFence.run(detached.delete(:hosts)) do
            in_company do
              [
                rehearsal("non_clearing_proof_gate") { proof_gate_check },
                rehearsal("detached_void_reissue") { reissue_check },
                rehearsal("detached_financial_correction") { correction_check }
              ]
            end
          end
          outcome
        end
        checks + [ isolation_check(before, fingerprints, detached, network, proof) ]
      end

      # Organization FOR SHARE (the whole-payroll mode), then the check write
      # lock for the candidate's payroll, before any source is turned off.
      def lock_financial_prefix!
        OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE") if company.organization_id
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ @candidate.pay_period_id ])
      end

      def detach_legacy_sources
        in_company do
          sources = TimeTrackingSource.where(company_id: company.id)
          hosts = sources.pluck(:base_url).filter_map { |url| host_of(url) }
          active_before = sources.where(active: true).count
          deactivated = sources.where(active: true).update_all(active: false, updated_at: Time.current)
          { "sources" => sources.count, "active_before" => active_before, "deactivated" => deactivated,
            "active_after" => sources.where(active: true).count, hosts: hosts }
        end
      rescue StandardError => error
        { "error_class" => error.class.name, hosts: [] }
      end

      def host_of(url)
        URI.parse(url.to_s).host&.downcase
      rescue URI::InvalidURIError
        nil
      end

      def item
        PayrollItem.find(@candidate.id)
      end

      def proof_params(target = item, **overrides)
        today = PayrollBusinessClock.date_for(@now)
        { proof_kind: "bank_stop_payment_confirmed", pending_presentment_disposition: "presentment_blocked_by_stop_payment",
          evidence_reference: "#{LABEL} stop payment", confirmed_on: today.iso8601, stop_payment_expires_on: (today + 180).iso8601,
          external_workforce_snapshot_id: @snapshot.id.to_s, original_check_number: target.check_number,
          original_amount_cents: Policy.cents(target.net_pay).to_s, reason: "#{LABEL}: detached check correction",
          idempotency_key: "rehearsal-#{SecureRandom.hex(8)}" }.merge(overrides)
      end

      def reissue(params, target = item)
        DetachedCheckReissueService.new(payroll_item: target, actor: @actor, params: params).call
      end

      def reconcile_cleared!(target)
        CheckReconciliationEvent.create!(company: company, pay_period: target.pay_period, payroll_item: target, recorded_by: @actor,
          event_type: "cleared", check_number: target.check_number, amount: target.net_pay, effective_on: PayrollBusinessClock.date_for(@now),
          idempotency_key: "rehearsal-cleared-#{SecureRandom.hex(6)}", evidence_type: "bank_statement", evidence_reference: LABEL)
      end

      # (1) Every refusal, each in its own rolled-back probe.
      def proof_gate_check
        key = "non_clearing_proof_gate"
        today = PayrollBusinessClock.date_for(@now)
        proofs_before = CheckNonClearingProof.where(company_id: company.id).count
        probes = {
          "bare_paper_return" => -> { reissue(proof_params(proof_kind: "check_recovered_by_payer")) },
          "positive_pay_without_destruction_reference" => lambda {
            reissue(proof_params(proof_kind: CheckNonClearingProof::DESTRUCTION, stop_payment_expires_on: nil,
              pending_presentment_disposition: "presentment_blocked_by_positive_pay_void"))
          },
          "unresolved_pending_presentment" => lambda {
            reissue(proof_params(proof_kind: "bank_dishonored_and_stop_placed", pending_presentment_disposition: "none_confirmed_by_bank"))
          },
          "expired_stop_payment" => -> { reissue(proof_params(confirmed_on: (today - 10).iso8601, stop_payment_expires_on: (today - 1).iso8601)) },
          "future_confirmation" => -> { reissue(proof_params(confirmed_on: (today + 1).iso8601)) },
          "cleared_check" => -> { reconcile_cleared!(item) && reissue(proof_params) },
          "cleared_then_voided_check" => lambda {
            target = item
            reconcile_cleared!(target)
            PayrollItem.where(id: target.id).update_all(voided: true, voided_at: Time.current)
            hidden = CheckReconciliationStatus.for(PayrollItem.find(target.id)) == "voided" && Policy.cleared?(target, target.check_number)
            raise Policy::Refusal, "cleared" if hidden
          },
          "mismatched_check_number" => -> { reissue(proof_params(original_check_number: "#{item.check_number}9")) },
          "mismatched_cents" => -> { reissue(proof_params(original_amount_cents: (Policy.cents(item.net_pay) + 1).to_s)) }
        }
        outcomes = probes.transform_values { |probe| refused?(&probe) }
        proofs_after = CheckNonClearingProof.where(company_id: company.id).count
        passed = outcomes.values.all? && proofs_after == proofs_before
        result(key, passed ? "pass" : "fail", "refused" => outcomes, "proofs_written" => proofs_after - proofs_before)
      end

      # (2) Void and reissue, replay, a second attempt and a stale PDF.
      def reissue_check
        key = "detached_void_reissue"
        stale = item
        original = stale.check_number
        pay_before = pay_digest(stale)
        params = proof_params
        first = reissue(params)
        events_after_first = CheckEvent.where(payroll_item_id: stale.id).count
        next_number = Company.where(id: company.id).pick(:next_check_number)
        replay = reissue(params)
        current = item
        detail = {
          "proof_recorded" => !first.replayed,
          "original_number_preserved" => first.payload["original_check_number"] == original && current.reprint_of_check_number == original,
          "final_disposition_recorded" => first.payload["final_disposition"] == DetachedCheckReissueService::FINAL_DISPOSITION,
          "replacement_differs" => !CheckNumberIdentity.same?(current.check_number, original),
          "pay_unchanged" => pay_digest(current) == pay_before,
          "retry_replayed" => replay.replayed && replay.payload == first.payload,
          "retry_issued_nothing" => CheckEvent.where(payroll_item_id: stale.id).count == events_after_first &&
            Company.where(id: company.id).pick(:next_check_number) == next_number,
          "second_attempt_refused" => refused? { reissue(proof_params(stale, original_check_number: original)) },
          "stale_pdf_refused" => refused? { Policy.with_verified_pdf(stale) { :rendered } }
        }
        result(key, detail.values.all? ? "pass" : "fail", detail)
      end

      # (3) Proof for every check in the payroll, the whole-payroll void, a
      # corrective run accepted locally and verified offline, replay, and no
      # second payment of the same hours.
      def correction_check
        key = "detached_financial_correction"
        period = item.pay_period
        checks = period.payroll_items.reportable.where(voided: false).where.not(check_number: [ nil, "" ]).order(:id).to_a
        params = checks.to_h { |check| [ check.id, proof_params(check) ] }
        checks.each do |check|
          DetachedFinancialCorrectionService.new(payroll_item: check, actor: @actor, params: params.fetch(check.id)).record_void_proof!
        end
        replayed = DetachedFinancialCorrectionService.new(payroll_item: PayrollItem.find(checks.first.id), actor: @actor,
          params: params.fetch(checks.first.id)).record_void_proof!.replayed
        AdminOverrideService.rollback_payroll!(pay_period: period, actor: @actor, verified: true, impersonated: false,
          reason: "#{LABEL}: detached historical correction", confirmation: AdminOverrideService.payroll_confirmation(period),
          unpaid_acknowledgement: true, acknowledge_later_runs: true)
        correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: @actor,
          reason: "#{LABEL}: detached historical correction")
        correction.payroll_items.each do |row|
          PayrollCalculator.for(row.employee, row).calculate
          row.save!
        end
        correction.update!(status: "calculated")
        lifecycle = PayPeriodLifecycleService.new(pay_period: correction, actor: @actor)
        lifecycle.approve!
        lifecycle.commit!
        links = TimeTrackingFinancialCorrectionLink.where(payroll_item_id: correction.payroll_items.select(:id)).to_a
        detail = {
          "checks_proven" => checks.size,
          "proof_replayed" => replayed,
          "payroll_voided" => period.reload.voided?,
          "corrected_links" => links.size,
          "accepted_locally" => links.any? && links.all? { |link| OfflineReceiptVerifier.local?(link.accepted_receipt) },
          "verified_offline" => links.any? && links.all? { |link| OfflineReceiptVerifier.verify!(link) },
          "no_link_outbox" => links.none? { |link| link.aire_payroll_entry_acknowledgements.exists? },
          "payment_ready" => correction.payroll_items.all? { |row| TimeTracking::FinancialCorrectionService.require_payment_ready!(row) },
          "same_hours_refused" => refused? do
            PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: @actor, reason: "#{LABEL}: a second payment")
          end
        }
        result(key, detail.except("checks_proven", "corrected_links").values.all? ? "pass" : "fail", detail)
      end

      def pay_digest(target)
        Digest::SHA256.hexdigest(JSON.generate(target.attributes.slice("gross_pay", "net_pay", "withholding_tax", "social_security_tax",
          "medicare_tax", "total_deductions", "hours_worked", "overtime_hours").transform_values(&:to_s)))
      end

      # --- Isolation and rollback ---

      # SHA-256 of every row of every affected table for this company, read
      # in the database, plus the company's next check number. Rows never
      # leave the database; only digests do.
      def fingerprints
        in_company do
          connection = ActiveRecord::Base.connection
          digests = FINGERPRINT_TABLES.index_with do |table|
            sql = "SELECT encode(sha256(convert_to(coalesce(string_agg(to_jsonb(t)::text, ',' ORDER BY t.id), ''), 'UTF8')), 'hex') " \
              "FROM #{connection.quote_table_name(table)} t WHERE t.company_id = #{Integer(company.id)}"
            connection.select_value(sql)
          end
          digests.merge("companies.next_check_number" =>
            Digest::SHA256.hexdigest(Company.where(id: company.id).pick(:next_check_number).to_s))
        end
      end

      def isolation_check(before, after, detached, network, proof)
        unchanged = before.to_h { |name, digest| [ name, after[name] == digest ] }
        network ||= {}
        detail = proof.merge("legacy_sources" => detached || {}, "legacy_network_attempts" => network, "rows_unchanged" => unchanged)
        passed = proof.fetch("clean") && detached.is_a?(Hash) && detached["active_after"]&.zero? && !detached.key?("error_class") &&
          network.any? && network.values.all?(&:zero?) && unchanged.values.all?
        result(ISOLATION_CHECK, passed ? "pass" : "fail", detail)
      end
    end
  end
end
