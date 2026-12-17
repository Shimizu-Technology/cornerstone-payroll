# frozen_string_literal: true

require "json"

module Timekeeping
  module Retirement
    # The one locked policy for every check-mutating and check-PDF-releasing
    # entry point on a legacy AIRE paycheck while the prior timekeeping
    # service is detached (p5.04, #901). docs/runbooks/AIRE_RETIREMENT_CHECK_CORRECTIONS.md.
    #
    # It applies only when DetachedCheckCorrectionGate is on for the company
    # AND the paycheck's time came from a source that is now turned off. With
    # the gate off (every real company in production), each entry point runs
    # exactly as it did before: applies? reads only the flag.
    #
    # When it applies:
    # - a reissue goes only through DetachedCheckReissueService, with verified
    #   non-clearing proof; reprint, replace, payment-method change and
    #   renumbering an issued instrument are refused;
    # - a standalone void needs active proof retiring the current check (or a
    #   zero-net statement with no instrument at all), never the absence of
    #   check activity;
    # - a whole-payroll void needs active whole-payroll proof for every
    #   paycheck that still has a check;
    # - a check PDF is served only after its rendered paycheck, check number
    #   and cents are re-read under lock and match a live check no proof has
    #   retired.
    module DetachedInstrumentRetirementPolicy
      Gate = DetachedCheckCorrectionGate

      class Refusal < ArgumentError; end

      LOCKED_OUT = {
        reprint: "This paycheck's time came from the detached AIRE service. Reissue it only through the detached check " \
          "reissue with verified bank non-clearing proof.",
        replace: "This paycheck's time came from the detached AIRE service. Changing its wages or hours needs a separate " \
          "reviewed workflow; a replacement check cannot be issued here.",
        payment_method: "This paycheck's time came from the detached AIRE service. Its payment method cannot change " \
          "without verified bank non-clearing proof for the original check.",
        renumber: "This paycheck's check was already prepared, printed or delivered and its time came from the detached " \
          "AIRE service. Its number cannot change; reissue it with verified bank non-clearing proof."
      }.freeze
      STALE_PDF = "This check changed or was retired since it was opened. Refresh and review the current check before printing."
      RETIRED_PDF = "This check number was retired with bank non-clearing proof and can never be printed, prepared or " \
        "delivered again."
      VOID_NEEDS_PROOF = "This paycheck's time came from the detached AIRE service. Record verified bank non-clearing " \
        "proof for this exact check before voiding it."
      ORIGINAL_STOP_LAPSED = "This replacement check is held: the bank's stop payment on the original check it replaced has " \
        "expired. Renew the stop payment before printing, downloading or delivering the replacement."
      CHECK_CLEARED = "the bank reports this check cleared, so it cannot be reversed with the payroll"
      ORIGINAL_CLEARED = "This replacement check is held: the original check it replaced has cleared the bank. Review the " \
        "payment history before releasing the replacement."
      SNAPSHOT_RECORD_TYPE = "payroll_entry_processing_event"
      ORIGINAL_RECEIPT_STATUSES = TimeTracking::PaymentCancellationBridge::ORIGINAL_RECEIPT_STATUSES
      LATER_RECEIPT_STATUSES = %w[payment_cancelled payment_voided].freeze
      SNAPSHOT_TEXT_FIELDS = %w[event_id status source_time_entry_id source_line_key source_user_uuid source_kind].freeze
      SNAPSHOT_HOUR_FIELDS = %w[regular_hours overtime_hours total_hours].freeze
      PRELOADED_RETIREMENTS = :detached_instrument_retirement_preloaded_retirements

      module_function

      # --- Whether it applies ---

      def applies?(item)
        return false unless Gate.flag_on?

        Gate.enabled_for?(item.company) && detached_legacy?(item)
      end

      # Whether any time on this paycheck came from a source now turned off:
      # its frozen lines, corrected-hours links or unvoided manual lines.
      def detached_legacy?(item)
        legacy_sources(item).any? { |source| !source.active? }
      end

      def legacy_sources(item)
        linked = TimeTrackingFinancialCorrectionLink.where(payroll_item_id: item.id).select(:original_allocation_id)
        ids = TimeTrackingEntryAllocation.where(payroll_item_id: item.id).pluck(:time_tracking_source_id) +
          TimeTrackingEntryAllocation.where(id: linked).pluck(:time_tracking_source_id) +
          TimeTrackingManualAllocation.where(payroll_item_id: item.id).where.not(status: "voided").pluck(:time_tracking_source_id)
        ids.empty? ? [] : TimeTrackingSource.where(id: ids.uniq).order(:id).to_a
      end

      # --- Refusals for entry points that cannot run detached ---

      def refuse!(item, action, error_class: Refusal)
        raise error_class, LOCKED_OUT.fetch(action) if applies?(item)
      end

      # Renumbering is refused once a check instrument exists.
      def refuse_renumbering!(item, error_class: Refusal)
        raise error_class, LOCKED_OUT.fetch(:renumber) if applies?(item) && instrument_exists?(item)
      end

      def instrument_exists?(item)
        item.check_prepared? || item.check_printed_at.present? || item.check_print_count.to_i.positive? ||
          PayrollPaymentMethodEligibility.new(item).check_has_activity?
      end

      # --- Voids ---

      # Called from PayrollItem#void! under the check write lock and the
      # paycheck's row lock, for every void (standalone or whole payroll). An
      # absent-activity early return is never taken as proof.
      def require_void_authority!(item)
        return unless applies?(item)

        CheckWriteLock.require_held!(company_id: item.company_id, pay_period_id: item.pay_period_id)
        return if TimeTracking::FinancialCorrectionService.instrumentless?(item)
        raise Refusal, VOID_NEEDS_PROOF unless active_retirement(item)
      end

      # Proof retiring the paycheck's current check, for its exact cents,
      # still blocking presentment today, on a check that never cleared.
      def active_retirement(item, on: PayrollBusinessClock.today)
        identity = CheckNumberIdentity.normalize(item.check_number)
        return unless identity

        proof = CheckNonClearingProof.retiring(item, identity).order(:id).last
        return unless proof && proof.original_amount_cents == cents(item.net_pay) && proof.active_on?(on)
        return if cleared?(item, identity)

        proof
      end

      # A whole-payroll void releases this paycheck's obligation only with
      # active whole-payroll proof for its current check.
      def whole_payroll_proof?(item)
        proof = active_retirement(item)
        proof&.operation_kind == CheckNonClearingProof::WHOLE_PAYROLL_VOID
      end

      # PayrollRevisionPaymentPreflight's extra blockers for a detached legacy
      # payroll. Every detached paycheck of the payroll (voided, unnumbered
      # and dispositioned ones too) must either be a genuine zero-net
      # statement with no instrument evidence at all, or have its check
      # covered: active whole-payroll proof for a live check, active proof of
      # any retirement for a check already voided, and every earlier check it
      # replaced still stopped and never cleared.
      #
      # A payroll already voided released its obligations at that void; what
      # reads it later checks its own void evidence (local_void_evidence!, or
      # the void AIRE confirmed before it was detached).
      def whole_payroll_void_blockers(pay_period, _items = nil)
        return [] unless Gate.flag_on? && Gate.enabled_for?(pay_period.company)
        return [] if pay_period.voided?

        pay_period.payroll_items.order(:id).filter_map do |item|
          next unless detached_legacy?(item)
          next if TimeTracking::FinancialCorrectionService.instrumentless?(item)

          label = item.check_number.present? ? "Employee check #{item.check_number}" : "Paycheck #{item.id}"
          if (problem = replacement_release_problem(item))
            next "#{label}: #{problem}"
          end
          next "#{label}: #{CHECK_CLEARED}" if item.check_number.present? && cleared?(item, item.check_number)
          covered = item.voided? ? active_retirement(item).present? : whole_payroll_proof?(item)
          next if covered

          "#{label}: record verified bank non-clearing proof before voiding this detached AIRE payroll"
        end
      end

      # A replacement check is released (printed, downloaded, prepared or
      # delivered) only while every original check it replaced is still
      # blocked: the tip of its proof's renewal chain still in force today,
      # and no unreversed clearing. Checked after a reissue changed the
      # paycheck's check number, so the current number alone would miss it.
      # Not gated by the flag: once a reissue exists its hold stays, even if
      # the flag is later turned off (callers limit it to the gate's scope).
      def verify_replacement_release!(item, on: PayrollBusinessClock.today)
        problem = replacement_release_problem(item, on: on)
        raise Refusal, problem if problem
      end

      # Every release of a paycheck's check (printing, preparing, delivering,
      # downloading): its earlier checks still blocked, and its current check
      # never one that proof retired (a whole-payroll void's proof included).
      # Not gated by the flag; callers limit it to the gate's scope.
      def verify_release!(item, on: PayrollBusinessClock.today)
        verify_replacement_release!(item, on: on)
        raise Refusal, RETIRED_PDF if current_check_retired?(item)
      end

      def current_check_retired?(item)
        identity = CheckNumberIdentity.normalize(item.check_number)
        identity.present? && retirement_proofs(item).any? { |proof| proof.normalized_check_number == identity }
      end

      def replacement_release_problem(item, on: PayrollBusinessClock.today)
        reissue_proofs(item).each do |proof|
          return ORIGINAL_CLEARED if cleared?(item, proof.normalized_check_number)
          return ORIGINAL_STOP_LAPSED unless proof.active_on?(on)
        end
        nil
      end

      # Runs a batch of check releases with every paycheck's retirement
      # proofs read in one query, not one per check. The caller holds the
      # check write lock for the batch, so no proof can be recorded
      # meanwhile. Outside the gate's scope nothing is read.
      def preloading_retirements(company, payroll_item_ids)
        return yield unless Gate.eligible_scope?(company)

        previous = ActiveSupport::IsolatedExecutionState[PRELOADED_RETIREMENTS]
        begin
          ids = payroll_item_ids.to_set
          proofs = CheckNonClearingProof.where(company_id: company.id, payroll_item_id: ids.to_a,
            operation_kind: CheckNonClearingProof::RETIREMENT_KINDS).order(:id).group_by(&:payroll_item_id)
          ActiveSupport::IsolatedExecutionState[PRELOADED_RETIREMENTS] = { company_id: company.id, ids: ids, proofs: proofs }
          yield
        ensure
          ActiveSupport::IsolatedExecutionState[PRELOADED_RETIREMENTS] = previous
        end
      end

      # The paycheck's reissue and whole-payroll proofs, in id order: from
      # the batch's preload when there is one, else in one query.
      def retirement_proofs(item)
        preloaded = ActiveSupport::IsolatedExecutionState[PRELOADED_RETIREMENTS]
        if preloaded && preloaded[:company_id] == item.company_id && preloaded[:ids].include?(item.id)
          return preloaded[:proofs].fetch(item.id, [])
        end

        CheckNonClearingProof.where(company_id: item.company_id, payroll_item_id: item.id, operation_kind: CheckNonClearingProof::RETIREMENT_KINDS)
          .order(:id).to_a
      end

      def reissue_proofs(item)
        retirement_proofs(item).select { |proof| proof.operation_kind == CheckNonClearingProof::REISSUE }
      end

      # Whether a delivered check is covered by active whole-payroll proof, so
      # its stopped instrument may be reversed with the payroll.
      def delivered_check_retired?(item)
        Gate.flag_on? && applies?(item) && whole_payroll_proof?(item)
      end

      # The newest cleared or clearing_reversed event for this paycheck and
      # check number (by identity), read directly: CheckReconciliationStatus
      # reports "voided" before "cleared", so it can hide a cleared check.
      def cleared?(item, check_number)
        scope = CheckReconciliationEvent.where(payroll_item_id: item.id, event_type: %w[cleared clearing_reversed])
        CheckNumberIdentity.matching(scope, :check_number, [ check_number ]).order(:created_at, :id).last&.event_type == "cleared"
      end

      # --- Check PDFs ---

      # Whether a paycheck's check PDFs are guarded: where detached
      # corrections could ever have run (never a live real company in
      # production), when proof already names the paycheck, even after the
      # flag is turned off, or while the policy applies. The flag gates new
      # correction writes, not enforcement of existing proof.
      def pdf_guarded?(item)
        return false unless Gate.eligible_scope?(item.company)

        CheckNonClearingProof.exists?(company_id: item.company_id, payroll_item_id: item.id) || applies?(item)
      end

      # Renders the single check PDF. When guarded, under the check write lock
      # and the paycheck's row lock, after the loaded paycheck is matched to
      # the locked one, so a stale or retired check is never rendered.
      # Otherwise it just renders.
      def with_verified_pdf(item)
        return yield unless pdf_guarded?(item)

        ApplicationRecord.transaction do
          CheckWriteLock.lock!(company_id: item.company_id, pay_period_ids: [ item.pay_period_id ])
          item.with_source_release_fence do
            verify_rendered!(PayrollItem.lock.find(item.id), check_number: item.check_number, net_pay: item.net_pay, voided: item.voided?)
            yield
          end
        end
      end

      # A batch download's guarded checks (see pdf_guarded?), under the
      # caller's check write lock. Proof is read for the whole batch at once.
      def verify_batch!(pay_period, items)
        return unless Gate.eligible_scope?(pay_period.company)

        proven = CheckNonClearingProof.where(company_id: pay_period.company_id, payroll_item_id: items.map(&:id))
          .distinct.pluck(:payroll_item_id).to_set
        flagged = Gate.flag_on?
        return unless flagged || proven.any?

        CheckWriteLock.require_held!(company_id: pay_period.company_id, pay_period_id: pay_period.id)
        detached = items.select { |item| proven.include?(item.id) || (flagged && detached_legacy?(item)) }
        locked = PayrollItem.where(id: detached.map(&:id)).order(:id).lock.index_by(&:id)
        detached.each do |item|
          verify_rendered!(locked.fetch(item.id) { raise Refusal, STALE_PDF }, check_number: item.check_number,
            net_pay: item.net_pay, voided: item.voided?)
        end
      end

      # Whether a print run holds a guarded paycheck (see pdf_guarded?), so
      # its package is served only after verify_print_run!.
      def print_run_applies?(run)
        return false unless Gate.eligible_scope?(run.pay_period.company)

        ids = print_run_item_ids(run)
        return true if CheckNonClearingProof.where(company_id: run.company_id, payroll_item_id: ids).exists?

        Gate.flag_on? && PayrollItem.where(id: ids, company_id: run.company_id).any? { |item| detached_legacy?(item) }
      end

      # A print run's package, after its stored bytes were read and checked
      # and under the caller's check write lock (taken before the release
      # fence). Every paycheck entry of the manifest, its ID coerced from the
      # stored JSON (never skipped), must still be the live, unretired check
      # it printed, with its replaced checks still blocked.
      def verify_print_run!(run)
        CheckWriteLock.require_held!(company_id: run.company_id, pay_period_id: run.pay_period_id)
        entries = run.manifest.select { |entry| entry["source_type"] == "payroll_item" }
        ids = print_run_item_ids(run)
        locked = PayrollItem.where(id: ids, company_id: run.company_id).order(:id).lock.index_by(&:id)
        entries.zip(ids).each do |entry, id|
          amount = BigDecimal(entry["amount"].to_s, exception: false)
          raise Refusal, STALE_PDF unless amount && (item = locked[id])

          verify_rendered!(item, check_number: entry["check_number"], net_pay: amount, voided: false)
        end
      end

      def print_run_item_ids(run)
        run.manifest.select { |entry| entry["source_type"] == "payroll_item" }.map do |entry|
          Integer(entry["source_id"].to_s, 10)
        rescue ArgumentError, TypeError
          raise Refusal, STALE_PDF
        end
      end

      # The rendered paycheck must be the live one: the same check number and
      # cents on a paycheck not voided since, and no proof may retire it. A
      # voided paycheck renders only its VOID copy, never a payable check.
      def verify_rendered!(locked, check_number:, net_pay:, voided:)
        if voided
          raise Refusal, STALE_PDF unless locked.voided? && CheckNumberIdentity.same?(locked.check_number, check_number)
          return
        end
        unless !locked.voided? && CheckNumberIdentity.same?(locked.check_number, check_number) && cents(locked.net_pay) == cents(net_pay)
          raise Refusal, STALE_PDF
        end
        raise Refusal, RETIRED_PDF if CheckNonClearingProof.retiring(locked, check_number).exists?
        verify_replacement_release!(locked)
      end

      # --- Eligibility for recording proof (under the caller's locks) ---

      # The v1 contract: one retired AIRE source, verified identities, a
      # verified retained AIRE snapshot, a period before the native cutover,
      # exact unchanged direct allocations covering the paycheck's hours and
      # nothing manual, mixed, partial, corrected or pending. Returns the
      # paycheck's frozen allocation lines.
      #
      # A reissue never takes a corrected-hours paycheck. Whole-payroll proof
      # does (operation: WHOLE_PAYROLL_VOID): a detached corrective payroll's
      # check is retired like any other once its accepted corrected-hours
      # chain verifies, local receipts included; its lines are the original
      # allocations that chain took over.
      def verify_eligible!(item, snapshot:, operation: CheckNonClearingProof::REISSUE)
        period = item.pay_period
        raise Refusal, "Only a committed, active payroll's check can be retired here" unless period.committed? && !period.voided?
        raise Refusal, "This paycheck has already been reversed" unless item.payroll_included? && !item.voided?
        raise Refusal, "Only a paper check can be retired here" unless item.effective_payment_delivery_method == "paper_check"
        raise Refusal, "No check number is assigned to this paycheck" if item.check_number.blank?
        raise Refusal, "A bank transfer was already confirmed for this paycheck" if item.direct_deposit_payment_confirmation.present?
        raise Refusal, "Review the linked source accounting correction first" if item.source_accounting_correction_linked?
        raise Refusal, "Review the duplicate check reconciliation first" if item.duplicate_check_linked?
        if (pending = TimeTracking::PaymentCancellationBridge.resolution_blocker_for(item))
          raise Refusal, pending
        end
        # Any manual provenance, voided or not.
        if TimeTrackingManualAllocation.where(payroll_item_id: item.id).exists?
          raise Refusal, "Manual or mixed AIRE allocations need their separate reviewed workflow"
        end
        rows = if corrected_hours_successor?(item)
          raise Refusal, "Corrected-hours paychecks need their separate reviewed workflow" unless operation == CheckNonClearingProof::WHOLE_PAYROLL_VOID

          verified_corrected_rows!(item)
        else
          item.time_tracking_entry_allocations.includes(:time_tracking_import, :time_tracking_source).order(:id).to_a
        end
        raise Refusal, "This paycheck has no frozen AIRE allocation to retire" if rows.empty?
        sources = rows.map(&:time_tracking_source).uniq(&:id)
        raise Refusal, "Mixed source ownership needs its separate reviewed workflow" unless sources.one?
        source = sources.first
        unless source.source_type == "aire_services" && !source.active? && source.remote_identity_pinned?
          raise Refusal, "The AIRE source must be retired with its installation identity verified"
        end
        raise Refusal, "Verify every connected employee identity first" if rows.any? { |row| row.verified_source_user_uuid.blank? }
        unless rows.sum(&:regular_hours) == item.hours_worked.to_d && rows.sum(&:overtime_hours) == item.overtime_hours.to_d
          raise Refusal, "Partial or changed AIRE hours need their separate reviewed workflow"
        end
        verify_snapshot!(item, snapshot)
        verify_boundary!(item)
        raise Refusal, "The original check already cleared" if cleared?(item, item.check_number)

        rows
      end

      # Whether this paycheck took over frozen work through corrected-hours links.
      def corrected_hours_successor?(item)
        TimeTrackingFinancialCorrectionLink.where(payroll_item_id: item.id).exists?
      end

      # A corrective paycheck's original allocations, once every link is
      # accepted and its receipt (local or retained) verifies offline, and
      # the whole chain is one linear succession ending at this paycheck.
      def verified_corrected_rows!(item)
        links = TimeTrackingFinancialCorrectionLink.where(payroll_item_id: item.id)
          .includes(original_allocation: %i[time_tracking_import time_tracking_source]).order(:id).to_a
        links.each { |link| OfflineReceiptVerifier.verify!(link) }
        rows = links.map(&:original_allocation)
        DetachedFinancialCorrectionService.verify_succession!(rows, item, error_class: Refusal)
        rows
      rescue OfflineReceiptVerifier::Error => e
        raise Refusal, "This corrected paycheck's accepted corrected-hours chain needs review: #{e.message}"
      end

      def verify_snapshot!(item, snapshot)
        unless snapshot && snapshot.company_id == item.company_id && snapshot.source_system == CheckNonClearingProof::SOURCE_SYSTEM &&
            snapshot.status == "verified"
          raise Refusal, "Choose this company's verified retained AIRE snapshot"
        end
      end

      # The payroll must end before the native cutover's effective date.
      def verify_boundary!(item)
        fence = TimekeepingPeriodOwnershipFence.find_by(company_id: item.company_id)
        unless fence&.state == "native_active" && fence.native_effective_on.present? && item.pay_period.end_date < fence.native_effective_on
          raise Refusal, "Only a payroll before the native timekeeping cutover can be corrected here"
        end
      end

      # Each frozen line's original paper-check receipt, exactly: identity,
      # hours, kind, method and the check number AIRE was told (see
      # receipt_check_number), with no later cancellation or void, from the
      # pinned installation, and corroborated locally (delivered to AIRE
      # before detachment, or in the verified snapshot).
      def verify_original_receipts!(item, rows, snapshot)
        number = receipt_check_number(item)
        rows.each do |row|
          receipt = TimeTracking::PaymentCancellationBridge.original_receipt(item, row, number)
          unless receipt && receipt_matches?(receipt, row, item, check_number: number) && installation_matches?(row)
            raise Refusal, "The original check's exact AIRE receipt is missing or changed"
          end
          later = AirePayrollEntryAcknowledgement.where(payroll_item_id: item.id, time_tracking_import_id: row.time_tracking_import_id,
            source_time_entry_id: row.source_time_entry_id, source_line_key: row.line_key, status: LATER_RECEIPT_STATUSES)
            .where("id > ?", receipt.id)
          raise Refusal, "The original check's AIRE receipt was later cancelled or voided" if later.exists?
          unless receipt.delivered_at.present? || snapshot_corroborates?(snapshot, receipt, item, check_number: number)
            raise Refusal, "The original check's AIRE receipt was never confirmed by AIRE or the verified snapshot"
          end
        end
      end

      # The check number AIRE's original receipt names: the paycheck's
      # current number or, after local reissues, the number the chain of
      # this paycheck's own reissue proofs leads back to (each proof's
      # replacement is the next one's original). Never a number from an
      # unrelated instrument.
      def receipt_check_number(item)
        number = item.check_number
        proofs = reissue_proofs(item)
        seen = Set.new
        while (proof = proofs.reverse.find { |row| CheckNumberIdentity.same?(row.replacement_check_number, number) }) && seen.add?(proof.id)
          number = proof.original_check_number
        end
        number
      end

      def receipt_matches?(receipt, row, item, check_number: item.check_number)
        receipt.line_contract? && ORIGINAL_RECEIPT_STATUSES.include?(receipt.status) &&
          receipt.time_tracking_import_id == row.time_tracking_import_id && receipt.source_time_entry_id == row.source_time_entry_id &&
          receipt.source_line_key == row.line_key && receipt.source_user_uuid == row.verified_source_user_uuid &&
          receipt.regular_hours == row.regular_hours && receipt.overtime_hours == row.overtime_hours &&
          receipt.total_hours == row.total_hours && receipt.source_kind == row.source_kind &&
          receipt.payment_method == "paper_check" && receipt.payment_reference.to_s == check_number.to_s
      end

      # The frozen batch came from the installation the source is pinned to.
      def installation_matches?(row)
        source = row.time_tracking_source
        identity = TimeTracking::ConnectionIdentity.validate!(source: source, payload: row.time_tracking_import.raw_payload.to_h)
        !identity.legacy && identity.source_instance_id == source.expected_source_instance_id.to_s.downcase
      rescue TimeTracking::ConnectionIdentity::Error
        false
      end

      # The verified snapshot holds exactly one AIRE entry-processing event
      # for this receipt, and it states every field of the original line:
      # event, status, paycheck, entry, line, worker, kind, exact hours, and a
      # paper check under this check number. A missing field is a mismatch.
      def snapshot_corroborates?(snapshot, receipt, item, check_number: item.check_number)
        return false unless snapshot

        records = snapshot.records.where(record_type: SNAPSHOT_RECORD_TYPE)
          .where("canonical_payload::jsonb ->> 'event_id' = ?", receipt.event_id).limit(2).to_a
        return false unless records.one?

        payload = JSON.parse(records.first.canonical_payload)
        SNAPSHOT_TEXT_FIELDS.all? { |field| payload[field].is_a?(String) && payload[field] == receipt.public_send(field).to_s } &&
          SNAPSHOT_HOUR_FIELDS.all? { |field| OfflineReceiptVerifier.exact_decimal?(payload[field], receipt.public_send(field)) } &&
          payload["external_payroll_item_id"].to_s == item.id.to_s &&
          payload["payment_method"] == "paper_check" && payload["payment_reference"] == check_number.to_s
      rescue JSON::ParserError
        false
      end

      # --- Shared ---

      # Exact cents of a decimal amount, or nil when it has a fraction of a cent.
      def cents(amount)
        value = amount.to_d * 100
        value.frac.zero? ? value.to_i : nil
      end
    end
  end
end
