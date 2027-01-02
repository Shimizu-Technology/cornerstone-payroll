# frozen_string_literal: true

module Timekeeping
  module HandoffRehearsal
    # Pure read-only evaluator for scheduled clock handoff readiness (p3.17,
    # #890). Assembles the full handoff inventory and runs all 6 fail-closed
    # release-blocking checks:
    #   1. unexplained_difference
    #   2. undelivered_payment
    #   3. delayed_receipt
    #   4. precreated_draft
    #   5. published_calendar
    #   6. legacy_item_routed_forward
    #
    # Never mutates payroll, sends emails, or moves money.
    class ReadinessEvaluator
      DEFAULT_LOOKBACK_DAYS = 90
      MAX_SHADOW_DIFFERENCES = 200

      Evaluation = Data.define(
        :company_id, :native_effective_on, :fence_generation, :fence_state,
        :outcome, :blocking_count, :blocking_codes, :inventory_checksum,
        :clearance_digest, :checks, :items, :invariants, :summary
      ) do
        def blocked?
          outcome == "blocked"
        end

        def cleared?
          outcome == "cleared"
        end
      end

      def self.evaluate(company:, native_effective_on:, fence: :load, shadow_differences: [],
                        lookback_days: DEFAULT_LOOKBACK_DAYS, now: Time.current)
        new(
          company: company,
          native_effective_on: native_effective_on,
          fence: fence,
          shadow_differences: shadow_differences,
          lookback_days: lookback_days,
          now: now
        ).evaluate
      end

      def initialize(company:, native_effective_on:, fence: :load, shadow_differences: [],
                     lookback_days: DEFAULT_LOOKBACK_DAYS, now: Time.current)
        @company = company
        @effective_on = native_effective_on
        @fence = fence == :load ? Timekeeping::PeriodOwnershipFence.fence_for(company) : fence
        @shadow_differences = normalize_shadow_differences(shadow_differences)
        @lookback_days = parse_lookback_days(lookback_days)
        @lookback_cutoff = @lookback_days ? (@effective_on - @lookback_days.days) : nil
        @now = now
        @today = @now.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date
      end

      def evaluate
        @items = []
        @precreated_drafts = []
        @boundary_spanning_ids = Timekeeping::PeriodOwnershipFence::NativeInventory
          .boundary_spanning_period_ids(@company.id, @effective_on)

        check_unexplained_differences
        check_undelivered_payments
        check_delayed_receipts
        check_precreated_drafts
        check_published_calendars
        check_legacy_items_routed_forward

        sorted_items = @items.sort_by { |item| [ CHECK_CODES.index(item[:check_code]) || 99, item[:item_key] ] }
        blocking_items = sorted_items.select { |item| item[:blocking] }
        blocking_codes = blocking_items.map { |item| item[:blocking_code] }.uniq.sort
        outcome = blocking_items.empty? ? "cleared" : "blocked"
        generation = @fence&.activation_generation || 0
        checks = build_check_summary(sorted_items)
        invariants = build_invariants(sorted_items)

        # Ad-hoc caller-supplied shadow_differences gate evaluation outcome when
        # unexplained, while inventory_checksum hashes only the persisted DB
        # inventory so an explained ad-hoc shadow check preserves checksum parity
        # with PeriodOwnershipFence::Transitions#begin_activation/#complete_activation.
        persisted_items = sorted_items.reject { |item| item[:ad_hoc_shadow] }
        ad_hoc_shadow_items = sorted_items.select { |item| item[:ad_hoc_shadow] }

        canonical_inventory = {
          "contract_version" => CONTRACT_VERSION,
          "company_id" => @company.id,
          "native_effective_on" => @effective_on.iso8601,
          "boundary_spanning_period_ids" => @boundary_spanning_ids,
          "items" => persisted_items.map { |item| canonical_item(item) }
        }
        inventory_checksum = TimeTracking::CanonicalPayload.checksum(canonical_inventory)
        clearance = if outcome == "cleared"
          HandoffRehearsal.clearance_digest(
            company_id: @company.id,
            native_effective_on: @effective_on,
            fence_generation: generation,
            inventory_checksum: inventory_checksum
          )
        end

        summary = {
          "total_items" => sorted_items.size,
          "blocking_count" => blocking_items.size,
          "blocking_codes" => blocking_codes,
          "rehearsal_only" => false,
          "disburses_money" => false,
          "lookback_days" => @lookback_days,
          "lookback_cutoff_on" => @lookback_cutoff&.iso8601,
          "ad_hoc_shadow_count" => ad_hoc_shadow_items.size,
          "ad_hoc_shadow_checksum" => (
            if ad_hoc_shadow_items.any?
              TimeTracking::CanonicalPayload.checksum("items" => ad_hoc_shadow_items.map { |item| canonical_item(item) })
            end
          ),
          "precreated_draft_count" => @precreated_drafts.size,
          "boundary_spanning_period_ids" => @boundary_spanning_ids,
          "invariants" => invariants
        }.compact

        Evaluation.new(
          company_id: @company.id,
          native_effective_on: @effective_on,
          fence_generation: generation,
          fence_state: @fence&.state || "unconfigured",
          outcome: outcome,
          blocking_count: blocking_items.size,
          blocking_codes: blocking_codes,
          inventory_checksum: inventory_checksum,
          clearance_digest: clearance,
          checks: checks,
          items: sorted_items,
          invariants: invariants,
          summary: summary
        )
      end

      private

      # ── 1. Unexplained shadow/reconciliation differences ───────────────────
      def check_unexplained_differences
        evaluate_parallel_run_reviews
        evaluate_unverified_snapshots
        evaluate_statement_record_discrepancies
        evaluate_obligation_discrepancies
        evaluate_import_reconciliation_exceptions
        evaluate_classification_reconciliations
        evaluate_shadow_differences
      end

      def evaluate_parallel_run_reviews
        scope = PayrollParallelRunReview.joins(:pay_period).where(company_id: @company.id)
        scope = scope.where("pay_periods.end_date >= ?", @lookback_cutoff) if @lookback_cutoff
        scope.order(:id).find_each do |review|
          diff_gross = (review.cornerstone_gross_pay.to_d - review.source_gross_pay.to_d).round(2)
          diff_net = (review.cornerstone_net_pay.to_d - review.source_net_pay.to_d).round(2)
          diff_taxes = (review.cornerstone_taxes.to_d - review.source_taxes.to_d).round(2)
          diff_deductions = (review.cornerstone_deductions.to_d - review.source_deductions.to_d).round(2)
          diff_employees = review.cornerstone_employee_count.to_i - review.source_employee_count.to_i
          has_diff = [ diff_gross, diff_net, diff_taxes, diff_deductions ].any?(&:nonzero?) || diff_employees.nonzero?
          next unless review.result == "fail" || (has_diff && !review.pass?)

          checksum = canonical_checksum("parallel_run_review", review.id, diff_gross.to_s("F"), diff_net.to_s("F"), review.result)
          add_item(
            check_code: "unexplained_difference",
            item_key: "parallel_run_review:#{review.id}",
            source_record_type: "PayrollParallelRunReview",
            source_record_id: review.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "unexplained_difference",
            disposition: "unexplained_parallel_run_difference",
            owner_user_id: review.recorded_by_id,
            owner_label: user_label(review.recorded_by_id),
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: checksum,
            details: {
              "pay_period_id" => review.pay_period_id,
              "result" => review.result,
              "gross_diff" => diff_gross.to_s("F"),
              "net_diff" => diff_net.to_s("F"),
              "taxes_diff" => diff_taxes.to_s("F"),
              "deductions_diff" => diff_deductions.to_s("F"),
              "employee_count_diff" => diff_employees
            }
          )
        end
      end

      def evaluate_unverified_snapshots
        scope = ExternalWorkforceSnapshot.where(company_id: @company.id).where.not(status: "verified")
        scope = scope.where("created_at >= ?", @lookback_cutoff.beginning_of_day) if @lookback_cutoff
        scope.order(:id).find_each do |snap|
          add_item(
            check_code: "unexplained_difference",
            item_key: "unverified_snapshot:#{snap.id}",
            source_record_type: "ExternalWorkforceSnapshot",
            source_record_id: snap.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "unexplained_difference",
            disposition: "snapshot_unverified",
            owner_user_id: snap.started_by_user_id,
            owner_label: user_label(snap.started_by_user_id),
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: snap.bundle_sha256,
            details: { "snapshot_key" => snap.snapshot_key, "status" => snap.status }
          )
        end
      end

      def evaluate_statement_record_discrepancies
        ExternalWorkforceStatementRecord.includes(:pay_period, :external_workforce_snapshot)
          .where(company_id: @company.id)
          .where("checksum_status = 'mismatch' OR reconciliation_status <> 'reconciled' OR disposition IN ('pending_review', 'checksum_mismatch')")
          .order(:id).find_each do |record|
            if @lookback_cutoff
              anchor_date = record.pay_period&.end_date || record.work_period_end || record.created_at.to_date
              next if anchor_date < @lookback_cutoff
            end
            add_item(
              check_code: "unexplained_difference",
              item_key: "statement_record:#{record.id}",
              source_record_type: "ExternalWorkforceStatementRecord",
              source_record_id: record.source_record_id,
              status: "blocking",
              blocking: true,
              blocking_code: "unexplained_difference",
              disposition: record.disposition,
              owner_user_id: record.external_workforce_snapshot&.started_by_user_id,
              owner_label: user_label(record.external_workforce_snapshot&.started_by_user_id),
              deadline_on: @effective_on,
              paying_path: "none",
              paying_path_count: 0,
              evidence_checksum: record.original_checksum,
              details: {
                "record_kind" => record.record_kind,
                "checksum_status" => record.checksum_status,
                "reconciliation_status" => record.reconciliation_status,
                "pay_period_id" => record.pay_period_id
              }
            )
          end
      end

      def evaluate_obligation_discrepancies
        ExternalWorkforcePayrollObligation.where(company_id: @company.id)
          .where.not(obligation_status: ExternalWorkforcePayrollObligation::CLOSED_STATUSES)
          .where("checksum_status = 'mismatch' OR reconciliation_status <> 'reconciled' OR disposition IN ('pending_review', 'checksum_mismatch', 'unresolved_employee')")
          .order(:id).find_each do |obligation|
            add_item(
              check_code: "unexplained_difference",
              item_key: "obligation_discrepancy:#{obligation.id}",
              source_record_type: "ExternalWorkforcePayrollObligation",
              source_record_id: obligation.source_record_id,
              status: "blocking",
              blocking: true,
              blocking_code: "unexplained_difference",
              disposition: obligation.disposition,
              owner_user_id: obligation_owner_id(obligation),
              owner_label: obligation_owner_label(obligation),
              deadline_on: obligation_deadline(obligation),
              paying_path: "none",
              paying_path_count: 0,
              evidence_checksum: obligation.original_checksum,
              details: {
                "obligation_kind" => obligation.obligation_kind,
                "obligation_status" => obligation.obligation_status,
                "checksum_status" => obligation.checksum_status,
                "reconciliation_status" => obligation.reconciliation_status
              }
            )
          end
      end

      def evaluate_import_reconciliation_exceptions
        legacy_period_ids = legacy_pay_periods.map(&:id)
        return if legacy_period_ids.empty?

        TimeTrackingImport.where(company_id: @company.id, pay_period_id: legacy_period_ids).order(:id).find_each do |imp|
          unresolved = imp.status == "failed" ||
            (imp.status == "applied" && imp.reconciled_at.nil? && imp.reconciliation_exceptions.present?)
          next unless unresolved

          checksum = imp.external_batch_checksum || canonical_checksum("time_tracking_import", imp.id, imp.source_payload_hash)
          add_item(
            check_code: "unexplained_difference",
            item_key: "import_reconciliation:#{imp.id}",
            source_record_type: "TimeTrackingImport",
            source_record_id: imp.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "unexplained_difference",
            disposition: imp.status == "failed" ? "import_failed" : "unreconciled_import_exceptions",
            owner_user_id: imp.applied_by_id,
            owner_label: user_label(imp.applied_by_id),
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: checksum,
            details: {
              "pay_period_id" => imp.pay_period_id,
              "status" => imp.status,
              "external_batch_id" => imp.external_batch_id
            }
          )
        end
      end

      def evaluate_classification_reconciliations
        scope = TimeTrackingClassificationReconciliation.joins(:pay_period)
          .where(company_id: @company.id, status: "pending")
        scope = scope.where("pay_periods.end_date >= ?", @lookback_cutoff) if @lookback_cutoff
        scope.order(:id).find_each do |rec|
          checksum = canonical_checksum("classification_reconciliation", rec.id, rec.gross_wage_difference.to_s("F"))
          add_item(
            check_code: "unexplained_difference",
            item_key: "classification_reconciliation:#{rec.id}",
            source_record_type: "TimeTrackingClassificationReconciliation",
            source_record_id: rec.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "unexplained_difference",
            disposition: "pending_classification_reconciliation",
            owner_user_id: rec.created_by_id,
            owner_label: user_label(rec.created_by_id),
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: checksum,
            details: {
              "pay_period_id" => rec.pay_period_id,
              "gross_wage_difference" => rec.gross_wage_difference.to_s("F"),
              "hours_diff" => ((rec.payroll_regular_hours + rec.payroll_overtime_hours) -
                               (rec.source_regular_hours + rec.source_overtime_hours)).to_s("F")
            }
          )
        end
      end

      def normalize_shadow_differences(raw)
        return [] if raw.nil?
        unless raw.is_a?(Array) && raw.size <= MAX_SHADOW_DIFFERENCES
          raise Error.new("invalid_shadow_differences", "Provide an array of up to #{MAX_SHADOW_DIFFERENCES} shadow differences.")
        end

        entries = raw.map do |item|
          item = item.to_unsafe_h if item.respond_to?(:to_unsafe_h)
          raise Error.new("invalid_shadow_differences", "Each shadow difference must be an object.") unless item.is_a?(Hash)

          entry = item.deep_stringify_keys
          hours = entry.fetch("hours_diff", 0).to_s
          decimal = BigDecimal(hours, exception: false) if hours.length <= 64
          unless decimal&.finite? && decimal.exponent.abs <= 64
            raise Error.new("invalid_shadow_differences", "Enter a finite number for hours_diff.")
          end

          entry["hours_diff"] = decimal
          entry["amount_cents_diff"] = shadow_integer!(entry, "amount_cents_diff", -(2**63)...2**63)
          entry["paying_path_count"] = shadow_integer!(entry, "paying_path_count", 0...2**31)
          entry["owner_user_id"] = shadow_integer!(entry, "owner_user_id", 1...2**63) unless entry["owner_user_id"].nil?
          entry
        end

        owner_ids = entries.filter_map { |entry| entry["owner_user_id"] }.uniq
        if owner_ids.any?
          owners = User.where(organization_id: @company.organization_id, id: owner_ids).to_a
          unless owners.size == owner_ids.size && owners.all? { |owner| owner.can_access_company?(@company.id) }
            raise Error.new("invalid_shadow_differences", "Choose an owner with access to this company.")
          end
        end
        entries
      end

      def shadow_integer!(entry, field, range)
        text = entry.fetch(field, 0).to_s
        return text.to_i if text.match?(/\A[+-]?\d{1,19}\z/) && range.cover?(text.to_i)

        raise Error.new("invalid_shadow_differences", "Enter a valid integer for #{field}.")
      end

      def evaluate_shadow_differences
        @shadow_differences.each_with_index do |entry, idx|
          hours_diff = entry.fetch("hours_diff")
          amount_cents_diff = entry.fetch("amount_cents_diff")
          next if hours_diff.zero? && amount_cents_diff.zero?

          key = entry["item_key"].presence || "shadow_diff:#{idx + 1}"
          explained = entry["explained"] == true && entry["disposition"].to_s.strip.present? && entry["owner_label"].to_s.strip.present?
          checksum = entry["evidence_checksum"].to_s.match?(TimekeepingHandoffRehearsal::SHA256_FORMAT) ?
            entry["evidence_checksum"] :
            canonical_checksum("shadow_diff", key, hours_diff.to_s("F"), amount_cents_diff)

          add_item(
            check_code: "unexplained_difference",
            item_key: key,
            source_record_type: entry["source_record_type"].presence || "ShadowComparison",
            source_record_id: entry["source_record_id"].presence || key,
            status: explained ? "accounted" : "blocking",
            blocking: !explained,
            blocking_code: explained ? nil : "unexplained_difference",
            disposition: explained ? entry["disposition"].to_s.strip : "unexplained_shadow_difference",
            owner_user_id: entry["owner_user_id"],
            owner_label: entry["owner_label"].presence,
            deadline_on: parse_optional_date(entry["deadline_on"]) || @effective_on,
            paying_path: explained ? (entry["paying_path"].presence || "not_payable") : "none",
            paying_path_count: explained ? entry.fetch("paying_path_count") : 0,
            evidence_checksum: checksum,
            details: {
              "hours_diff" => hours_diff.to_s("F"),
              "amount_cents_diff" => amount_cents_diff,
              "explained" => explained,
              "ad_hoc_shadow" => true
            },
            ad_hoc_shadow: true
          )
        end
      end

      # ── 2. Undelivered payments & payment attestations ────────────────────
      def check_undelivered_payments
        evaluate_undelivered_obligations
        evaluate_unissued_manual_allocations
        evaluate_payment_failed_imports
        evaluate_undelivered_committed_legacy_items
        evaluate_undelivered_late_corrections
      end

      def evaluate_undelivered_obligations
        ExternalWorkforcePayrollObligation.where(company_id: @company.id)
          .where(obligation_kind: %w[pending_payment_attestation unissued_manual_allocation open_settlement_case excluded_hours_obligation])
          .where(obligation_status: %w[open pending_evidence committed_unissued pending_review])
          .order(:id).find_each do |obligation|
            # Skip if it is exclusively a delayed receipt (handled in check 3) or already routed forward (check 6).
            next if delayed_receipt_obligation?(obligation)

            add_item(
              check_code: "undelivered_payment",
              item_key: "obligation_undelivered:#{obligation.id}",
              source_record_type: "ExternalWorkforcePayrollObligation",
              source_record_id: obligation.source_record_id,
              status: "blocking",
              blocking: true,
              blocking_code: "undelivered_payment",
              disposition: "unresolved_#{obligation.obligation_kind}",
              owner_user_id: obligation_owner_id(obligation),
              owner_label: obligation_owner_label(obligation),
              deadline_on: obligation_deadline(obligation),
              paying_path: "none",
              paying_path_count: 0,
              evidence_checksum: obligation.original_checksum,
              details: {
                "obligation_kind" => obligation.obligation_kind,
                "obligation_status" => obligation.obligation_status,
                "destination_kind" => obligation.destination_kind,
                "hours" => obligation.hours&.to_s("F"),
                "amount_cents" => obligation.amount_cents,
                "pay_period_id" => obligation.pay_period_id
              }
            )
          end
      end

      def evaluate_unissued_manual_allocations
        TimeTrackingManualAllocation.where(company_id: @company.id)
          .where("status = 'committed' OR (payment_resolution_intent <> '{}'::jsonb AND payment_resolution_receipt = '{}'::jsonb)")
          .order(:id).find_each do |alloc|
            checksum = canonical_checksum("manual_allocation", alloc.id, alloc.commit_command_id, alloc.original_work_date.iso8601)
            add_item(
              check_code: "undelivered_payment",
              item_key: "manual_allocation_undelivered:#{alloc.id}",
              source_record_type: "TimeTrackingManualAllocation",
              source_record_id: alloc.id.to_s,
              status: "blocking",
              blocking: true,
              blocking_code: "undelivered_payment",
              disposition: alloc.payment_resolution_pending? ? "pending_payment_attestation_receipt" : "committed_unissued_allocation",
              owner_user_id: alloc.created_by_id,
              owner_label: user_label(alloc.created_by_id),
              deadline_on: alloc.original_work_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: checksum,
              details: {
                "pay_period_id" => alloc.pay_period_id,
                "status" => alloc.status,
                "original_work_date" => alloc.original_work_date.iso8601,
                "total_hours" => alloc.total_hours.to_s("F")
              }
            )
          end
      end

      def evaluate_payment_failed_imports
        legacy_period_ids = legacy_pay_periods.map(&:id)
        return if legacy_period_ids.empty?

        attested_period_ids = WageDeliveryAttestation.current
          .where(company_id: @company.id, pay_period_id: legacy_period_ids)
          .pluck(:pay_period_id).to_set

        TimeTrackingImport.where(company_id: @company.id, pay_period_id: legacy_period_ids, source_processing_status: "payment_failed")
          .order(:id).find_each do |imp|
            next if attested_period_ids.include?(imp.pay_period_id)

            checksum = imp.external_batch_checksum || canonical_checksum("import_payment_failed", imp.id, imp.source_payload_hash)
            add_item(
              check_code: "undelivered_payment",
              item_key: "import_payment_failed:#{imp.id}",
              source_record_type: "TimeTrackingImport",
              source_record_id: imp.id.to_s,
              status: "blocking",
              blocking: true,
              blocking_code: "undelivered_payment",
              disposition: "legacy_payment_failed_unattested",
              owner_user_id: imp.applied_by_id,
              owner_label: user_label(imp.applied_by_id),
              deadline_on: imp.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: checksum,
              details: { "pay_period_id" => imp.pay_period_id, "external_batch_id" => imp.external_batch_id }
            )
          end
      end

      def evaluate_undelivered_committed_legacy_items
        committed_legacy = legacy_pay_periods.select { |pp| pp.status == "committed" && !pp.parallel_run? }
        return if committed_legacy.empty?

        period_ids = committed_legacy.map(&:id)
        attested_ids = WageDeliveryAttestation.current.where(company_id: @company.id, pay_period_id: period_ids).pluck(:pay_period_id).to_set
        confirmed_dd_ids = DirectDepositPaymentConfirmation.where(company_id: @company.id).pluck(:payroll_item_id).to_set

        periods_by_id = committed_legacy.index_by(&:id)
        PayrollItem.where(company_id: @company.id, pay_period_id: period_ids)
          .where("voided = false AND net_pay > 0")
          .preload(:pay_period, :employee, :check_events)
          .order(:id).find_each do |item|
            period = periods_by_id.fetch(item.pay_period_id)
            next if attested_ids.include?(period.id)

            # A paper check is delivered when its current number was recorded as
            # issued, as BoundaryActivationPreflight counts it. Printing it isn't
            # proof the worker has it.
            method = item.effective_payment_delivery_method
            delivered = if method == "direct_deposit"
              confirmed_dd_ids.include?(item.id)
            else
              item.check_status == "delivered"
            end
            next if delivered

            checksum = canonical_checksum("payroll_item_delivery", item.id, period.id, method, item.net_pay.to_d.to_s("F"))
            add_item(
              check_code: "undelivered_payment",
              item_key: "payroll_item_undelivered:#{item.id}",
              source_record_type: "PayrollItem",
              source_record_id: item.id.to_s,
              status: "blocking",
              blocking: true,
              blocking_code: "undelivered_payment",
              disposition: method == "direct_deposit" ? "missing_direct_deposit_confirmation" : "missing_check_delivery_evidence",
              owner_user_id: period.committed_by_id,
              owner_label: user_label(period.committed_by_id),
              deadline_on: period.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: checksum,
              details: {
                "pay_period_id" => period.id,
                "payment_delivery_method" => method,
                "has_check_number" => item.check_number.present?,
                "has_check_printed_at" => item.check_printed_at.present?,
                "check_status" => item.check_status
              }
            )
          end
      end

      def evaluate_undelivered_late_corrections
        PayrollLateCorrectionDisposition.includes(:pay_period, :target_pay_period, deliveries: :target_pay_period)
          .where(company_id: @company.id).order(:id).find_each do |disp|
            next if disp.delivered?
            next if disp.pay_period.end_date >= @effective_on

            target = disp.effective_target_pay_period
            # Routed forward to a native period is validated in check 6; here we block missing/overdue ones.
            next if target.present? && target.start_date >= @effective_on && !disp.overdue?(@today)

            add_item(
              check_code: "undelivered_payment",
              item_key: "late_correction_undelivered:#{disp.id}",
              source_record_type: "PayrollLateCorrectionDisposition",
              source_record_id: disp.id.to_s,
              status: "blocking",
              blocking: true,
              blocking_code: "undelivered_payment",
              disposition: disp.overdue?(@today) ? "overdue_late_correction" : "undelivered_late_correction_no_target",
              owner_user_id: disp.approved_by_id,
              owner_label: user_label(disp.approved_by_id),
              deadline_on: disp.deliver_by,
              paying_path: target ? "legacy_settlement" : "none",
              paying_path_count: target ? 1 : 0,
              evidence_checksum: disp.observed_source_digest,
              details: {
                "pay_period_id" => disp.pay_period_id,
                "target_pay_period_id" => target&.id,
                "deliver_by" => disp.deliver_by.iso8601,
                "overdue" => disp.overdue?(@today)
              }
            )
          end
      end

      # ── 3. Delayed legacy receipts & pre-boundary completion path ─────────
      def check_delayed_receipts
        evaluate_pending_aire_events
        evaluate_in_flight_legacy_imports
        evaluate_unresolved_late_hours_runs
        evaluate_pending_legacy_calendar_publications
        evaluate_delayed_receipt_obligations
        verify_pre_boundary_legacy_completion_path
      end

      def evaluate_pending_aire_events
        AirePayrollEvent.joins(:aire_payroll_calendar_period)
          .includes(aire_payroll_calendar_period: :pay_period)
          .where(aire_payroll_calendar_periods: { company_id: @company.id })
          .where(verification_status: %w[pending failed])
          .order(:id).find_each do |event|
            period = event.aire_payroll_calendar_period.pay_period
            ownership = hypothetical_ownership(period)
            add_item(
              check_code: "delayed_receipt",
              item_key: "aire_event_pending:#{event.id}",
              source_record_type: "AirePayrollEvent",
              source_record_id: event.event_id,
              status: "blocking",
              blocking: true,
              blocking_code: "delayed_receipt",
              disposition: "pending_finalizer_event_verification",
              owner_user_id: nil,
              owner_label: "Payroll release operator",
              deadline_on: period.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: ownership == :legacy ? "legacy_settlement" : "none",
              paying_path_count: ownership == :legacy ? 1 : 0,
              evidence_checksum: event.payload_checksum,
              details: {
                "pay_period_id" => period.id,
                "ownership" => ownership.to_s,
                "verification_status" => event.verification_status,
                "payroll_batch_id" => event.payroll_batch_id
              }
            )
          end
      end

      def evaluate_in_flight_legacy_imports
        legacy_period_ids = legacy_pay_periods.map(&:id)
        return if legacy_period_ids.empty?

        TimeTrackingImport.where(company_id: @company.id, pay_period_id: legacy_period_ids)
          .where("status = 'previewed' OR source_processing_sync_error IS NOT NULL")
          .order(:id).find_each do |imp|
            checksum = imp.external_batch_checksum || canonical_checksum("in_flight_import", imp.id, imp.source_payload_hash)
            add_item(
              check_code: "delayed_receipt",
              item_key: "in_flight_import:#{imp.id}",
              source_record_type: "TimeTrackingImport",
              source_record_id: imp.id.to_s,
              status: "blocking",
              blocking: true,
              blocking_code: "delayed_receipt",
              disposition: imp.status == "previewed" ? "in_flight_import_preview" : "delayed_processing_receipt_sync_error",
              owner_user_id: imp.applied_by_id,
              owner_label: user_label(imp.applied_by_id),
              deadline_on: imp.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: checksum,
              details: {
                "pay_period_id" => imp.pay_period_id,
                "status" => imp.status,
                "source_processing_sync_error_present" => imp.source_processing_sync_error.present?
              }
            )
          end
      end

      def evaluate_unresolved_late_hours_runs
        TimeTrackingLateHoursRun.includes(:origin_pay_period, :adjustment_pay_period)
          .where(company_id: @company.id).order(:id).find_each do |run|
            next unless run.unresolved?

            checksum = canonical_checksum("late_hours_run", run.id, run.command_id, run.state)
            add_item(
              check_code: "delayed_receipt",
              item_key: "late_hours_run:#{run.id}",
              source_record_type: "TimeTrackingLateHoursRun",
              source_record_id: run.command_id,
              status: "blocking",
              blocking: true,
              blocking_code: "delayed_receipt",
              disposition: "unresolved_late_hours_run_#{run.state}",
              owner_user_id: run.created_by_id,
              owner_label: user_label(run.created_by_id),
              deadline_on: run.origin_pay_period.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: checksum,
              details: {
                "origin_pay_period_id" => run.origin_pay_period_id,
                "adjustment_pay_period_id" => run.adjustment_pay_period_id,
                "state" => run.state
              }
            )
          end
      end

      def evaluate_pending_legacy_calendar_publications
        AirePayrollCalendarPeriod.includes(:pay_period, :publications)
          .where(company_id: @company.id).order(:id).find_each do |cal|
            next unless cal.pay_period.end_date < @effective_on

            undelivered = cal.undelivered_publication
            next unless undelivered && !undelivered.supersedable?(@now)

            add_item(
              check_code: "delayed_receipt",
              item_key: "legacy_calendar_publication:#{undelivered.id}",
              source_record_type: "AirePayrollCalendarPublication",
              source_record_id: undelivered.publication_id,
              status: "blocking",
              blocking: true,
              blocking_code: "delayed_receipt",
              disposition: "undelivered_legacy_calendar_publication",
              owner_user_id: undelivered.created_by_id,
              owner_label: user_label(undelivered.created_by_id),
              deadline_on: cal.pay_period.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: undelivered.payload_checksum,
              details: {
                "pay_period_id" => cal.pay_period_id,
                "schedule_version" => undelivered.schedule_version,
                "delivery_status" => undelivered.delivery_status
              }
            )
          end
      end

      def evaluate_delayed_receipt_obligations
        ExternalWorkforcePayrollObligation.where(company_id: @company.id)
          .where(obligation_status: ExternalWorkforcePayrollObligation::OPEN_STATUSES)
          .order(:id).find_each do |obligation|
            next unless delayed_receipt_obligation?(obligation)

            add_item(
              check_code: "delayed_receipt",
              item_key: "obligation_delayed_receipt:#{obligation.id}",
              source_record_type: "ExternalWorkforcePayrollObligation",
              source_record_id: obligation.source_record_id,
              status: "blocking",
              blocking: true,
              blocking_code: "delayed_receipt",
              disposition: "delayed_legacy_receipt_pending",
              owner_user_id: obligation_owner_id(obligation),
              owner_label: obligation_owner_label(obligation),
              deadline_on: obligation_deadline(obligation),
              paying_path: "legacy_settlement",
              paying_path_count: 1,
              evidence_checksum: obligation.original_checksum,
              details: {
                "obligation_kind" => obligation.obligation_kind,
                "obligation_status" => obligation.obligation_status,
                "pay_period_id" => obligation.pay_period_id
              }
            )
          end
      end

      def verify_pre_boundary_legacy_completion_path
        fence = effective_enforcing_fence
        native_block = Timekeeping::PeriodOwnershipFence.external_block_for_fence(
          fence: fence,
          pay_period: native_probe_period
        )
        native_fenced = native_block.present?

        legacy_pay_periods.each do |period|
          ownership = Timekeeping::PeriodOwnershipFence.ownership_for(
            company: @company,
            period: period,
            fence: fence
          )
          legacy_block = Timekeeping::PeriodOwnershipFence.external_block_for_fence(
            fence: fence,
            pay_period: period
          )
          legacy_open = ownership == :legacy && legacy_block.nil? && native_fenced
          checksum = canonical_checksum("pre_boundary_path", period.id, period.start_date.iso8601, period.end_date.iso8601, @effective_on.iso8601)
          add_item(
            check_code: "delayed_receipt",
            item_key: "pre_boundary_path:#{period.id}",
            source_record_type: "PayPeriod",
            source_record_id: period.id.to_s,
            status: legacy_open ? "verified" : "blocking",
            blocking: !legacy_open,
            blocking_code: legacy_open ? nil : "delayed_receipt",
            disposition: legacy_open ? "pre_boundary_legacy_completion_path_open" : "pre_boundary_path_blocked",
            owner_user_id: nil,
            owner_label: "Period ownership fence",
            deadline_on: period.end_date + GUAM_WAGE_DEADLINE_DAYS.days,
            paying_path: "legacy_settlement",
            paying_path_count: 1,
            evidence_checksum: checksum,
            details: {
              "start_date" => period.start_date.iso8601,
              "end_date" => period.end_date.iso8601,
              "ownership" => ownership.to_s,
              "fence_external_write_allowed" => legacy_block.nil?,
              "native_period_fenced" => native_fenced,
              "native_period_refusal_code" => native_fenced ? Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE : nil,
              "reopens_native_periods" => !native_fenced
            }
          )
        end
      end

      # ── 4. Precreated Payroll drafts covering >= native_effective_on ──────
      def check_precreated_drafts
        @boundary_spanning_ids.each do |period_id|
          period = PayPeriod.find_by(company_id: @company.id, id: period_id)
          next unless period

          checksum = canonical_checksum("boundary_span", period.id, period.start_date.iso8601, period.end_date.iso8601, @effective_on.iso8601)
          add_item(
            check_code: "precreated_draft",
            item_key: "boundary_spanning_period:#{period.id}",
            source_record_type: "PayPeriod",
            source_record_id: period.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "boundary_overlaps_pay_period",
            disposition: "period_spans_native_effective_date",
            owner_user_id: nil,
            owner_label: "Payroll release operator",
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: checksum,
            details: {
              "start_date" => period.start_date.iso8601,
              "end_date" => period.end_date.iso8601,
              "ownership" => "boundary_overlap"
            }
          )
        end

        # Inventory every non-voided native pay period (start_date >= native_effective_on),
        # including draft, calculated, approved, and correction runs, so an external import
        # attached to a calculated/approved native run cannot slip past the readiness gate.
        @precreated_drafts = PayPeriod.where(company_id: @company.id)
          .where("correction_status IS DISTINCT FROM 'voided'")
          .where("start_date >= ?", @effective_on)
          .order(:start_date, :id).to_a

        return if @precreated_drafts.empty?

        imports_by_period = TimeTrackingImport.where(company_id: @company.id, pay_period_id: @precreated_drafts.map(&:id))
          .where(status: %w[previewed applied]).group_by(&:pay_period_id)
        fence = effective_enforcing_fence

        @precreated_drafts.each do |draft|
          external_imports = imports_by_period[draft.id] || []
          native_auth = NativeTimePayAuthorization.covering(@company.id, draft.start_date, draft.end_date)
          ownership = Timekeeping::PeriodOwnershipFence.ownership_for(company: @company, period: draft, fence: fence)
          refusal = Timekeeping::PeriodOwnershipFence.external_block_for_fence(fence: fence, pay_period: draft)
          external_claim_refused = refusal.present?
          external_claim_refused_code = external_claim_refused ? Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE : nil
          has_external_claim = external_imports.any?
          blocking = has_external_claim || !external_claim_refused
          checksum = canonical_checksum("precreated_draft", draft.id, draft.status, draft.start_date.iso8601, draft.end_date.iso8601, has_external_claim, external_claim_refused)

          disposition = if has_external_claim
            "precreated_draft_has_external_import"
          elsif !external_claim_refused
            "native_period_not_fenced"
          else
            "pinned_to_native_timekeeping"
          end

          add_item(
            check_code: "precreated_draft",
            item_key: "precreated_draft:#{draft.id}",
            source_record_type: "PayPeriod",
            source_record_id: draft.id.to_s,
            status: blocking ? "blocking" : "pinned",
            blocking: blocking,
            blocking_code: blocking ? "precreated_draft" : nil,
            disposition: disposition,
            owner_user_id: nil,
            owner_label: "Native Payroll timekeeping",
            deadline_on: draft.pay_date,
            paying_path: "native_next_regular",
            paying_path_count: 1,
            evidence_checksum: checksum,
            details: {
              "start_date" => draft.start_date.iso8601,
              "end_date" => draft.end_date.iso8601,
              "pay_date" => draft.pay_date.iso8601,
              "period_status" => draft.status,
              "correction_status" => draft.correction_status,
              "ownership" => ownership.to_s,
              "external_claim_refused" => external_claim_refused,
              "external_claim_refused_code" => external_claim_refused_code,
              "external_import_ids" => external_imports.map(&:id),
              "native_time_pay_authorized" => native_auth.present?
            }
          )
        end
      end

      # ── 5. Already-published external calendars & carried cutoff state ────
      def check_published_calendars
        cutoff_by_period = TimekeepingCutoff.where(company_id: @company.id).index_by(&:pay_period_id)
        ack_counts = TimekeepingCutoffAcknowledgement.where(company_id: @company.id).group(:pay_period_id).count
        # Unresolved entries survive later runs that omit their source rows.
        # Conflicting payloads are counted on the receipt, outside the ledger.
        runs = ExternalWorkforceCutoffCarryRun.where(company_id: @company.id)
        unresolved = ExternalWorkforceCutoffCarryRecord.where(company_id: @company.id, disposition: "unresolved")
          .group(:last_run_id).count
        latest_id = runs.maximum(:id)
        runs.where(id: unresolved.keys | [ latest_id ]).order(:id).each do |carry|
          carry_unresolved = unresolved.fetch(carry.id, 0)
          carry_unresolved += carry.counts.fetch("conflicts", 0).to_i if carry.id == latest_id
          next if carry_unresolved.zero?

          checksum = canonical_checksum("cutoff_carry_unresolved", carry.id, carry_unresolved)
          add_item(
            check_code: "published_calendar",
            item_key: "cutoff_carry_conflicts:#{carry.id}",
            source_record_type: "ExternalWorkforceCutoffCarryRun",
            source_record_id: carry.id.to_s,
            status: "blocking",
            blocking: true,
            blocking_code: "published_calendar",
            disposition: "unresolved_cutoff_carry_records",
            owner_user_id: carry.actor_user_id,
            owner_label: user_label(carry.actor_user_id),
            deadline_on: @effective_on,
            paying_path: "none",
            paying_path_count: 0,
            evidence_checksum: checksum,
            details: { "carry_run_id" => carry.id, "unresolved_or_conflict_count" => carry_unresolved }
          )
        end

        fence = effective_enforcing_fence
        AirePayrollCalendarPeriod.includes(:pay_period, :publications)
          .where(company_id: @company.id).order(:id).find_each do |cal|
            period = cal.pay_period
            next if period.end_date < @effective_on

            ownership = Timekeeping::PeriodOwnershipFence.ownership_for(company: @company, period: period, fence: fence)
            refusal = Timekeeping::PeriodOwnershipFence.external_block_for_fence(fence: fence, pay_period: period)
            external_claim_refused = refusal.present?
            external_claim_refused_code = external_claim_refused ? Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE : nil
            latest_pub = cal.latest_publication
            undelivered = cal.undelivered_publication
            pending_delivery = undelivered.present? && !undelivered.supersedable?(@now) && !(@fence&.enforcing?)
            spanning = ownership == :boundary_overlap
            blocking = spanning || pending_delivery || !external_claim_refused
            cutoff = cutoff_by_period[period.id]
            checksum = latest_pub&.payload_checksum || canonical_checksum("published_calendar", cal.id, period.id, ownership.to_s, external_claim_refused)

            disposition = if spanning
              "published_calendar_spans_boundary"
            elsif pending_delivery
              "published_calendar_pending_delivery"
            elsif !external_claim_refused
              "published_calendar_not_fenced"
            else
              "fenced_cannot_claim_native_period"
            end

            add_item(
              check_code: "published_calendar",
              item_key: "published_calendar:#{cal.id}",
              source_record_type: "AirePayrollCalendarPeriod",
              source_record_id: cal.external_pay_period_id,
              status: blocking ? "blocking" : "fenced",
              blocking: blocking,
              blocking_code: blocking ? "published_calendar" : nil,
              disposition: disposition,
              owner_user_id: latest_pub&.created_by_id,
              owner_label: user_label(latest_pub&.created_by_id) || "Period ownership fence",
              deadline_on: period.pay_date,
              paying_path: "not_payable",
              paying_path_count: 0,
              evidence_checksum: checksum,
              details: {
                "pay_period_id" => period.id,
                "start_date" => period.start_date.iso8601,
                "end_date" => period.end_date.iso8601,
                "ownership" => ownership.to_s,
                "external_claim_refused" => external_claim_refused,
                "external_claim_refused_code" => external_claim_refused_code,
                "latest_schedule_version" => latest_pub&.schedule_version,
                "latest_delivery_status" => latest_pub&.delivery_status,
                "carried_cutoff_present" => cutoff.present?,
                "carried_cutoff_source" => cutoff&.cutoff_source,
                "carried_acknowledgement_count" => ack_counts[period.id] || 0
              }
            )
          end
      end

      # ── 6. Legacy owed items routed forward across the switch ─────────────
      def check_legacy_items_routed_forward
        evaluate_routed_forward_obligations
        evaluate_routed_forward_late_corrections
        evaluate_routed_forward_manual_allocations
      end

      def evaluate_routed_forward_obligations
        # Include settled obligations alongside open/pending ones when checking
        # duplicate paying paths so an already-settled legacy obligation plus a
        # routed-forward native obligation for the same work is caught as a
        # double-pay risk. Exclude only non-paying statuses (not_payable/superseded).
        paying_obligations = ExternalWorkforcePayrollObligation.includes(:pay_period, :target_pay_period, :external_workforce_snapshot)
          .where(company_id: @company.id)
          .where.not(obligation_status: %w[not_payable superseded])
          .order(:id).to_a

        obligations = paying_obligations.reject { |ob| ob.obligation_status.in?(ExternalWorkforcePayrollObligation::CLOSED_STATUSES) }

        obligations.each do |obligation|
          routed = obligation.obligation_status == "routed_to_next_period" ||
            (obligation.target_pay_period.present? && obligation.target_pay_period.start_date >= @effective_on && legacy_origin_obligation?(obligation))
          next unless routed

          target = obligation.target_pay_period
          deadline = obligation_deadline(obligation)
          owner_id = obligation_owner_id(obligation)
          owner_lbl = obligation_owner_label(obligation)
          evidence_ok = obligation.checksum_status == "verified" &&
            obligation.original_checksum.present? &&
            obligation.original_checksum == obligation.recomputed_checksum
          target_ok = target.present? && target.company_id == @company.id &&
            target.correction_status != "voided" && target.start_date >= @effective_on
          deadline_ok = deadline.present? && target_ok && target.pay_date <= deadline
          owner_ok = owner_id.present? || owner_lbl.present?

          path_count = count_paying_paths_for_obligation(obligation, paying_obligations, target_ok)
          paying_path = if path_count > 1
            "conflict_multiple_paths"
          elsif path_count == 0
            "none"
          elsif obligation.destination_kind == "supplemental"
            "native_corrective_paycheck"
          else
            "native_next_regular"
          end

          failures = []
          failures << "missing_or_invalid_target_period" unless target_ok
          failures << "evidence_checksum_unverified" unless evidence_ok
          failures << "misses_guam_wage_deadline" unless deadline_ok
          failures << "missing_owner" unless owner_ok
          failures << "no_paying_path" if path_count == 0
          failures << "multiple_paying_paths" if path_count > 1

          blocking = failures.any?
          add_item(
            check_code: "legacy_item_routed_forward",
            item_key: "routed_obligation:#{obligation.id}",
            source_record_type: "ExternalWorkforcePayrollObligation",
            source_record_id: obligation.source_record_id,
            status: blocking ? "blocking" : "verified",
            blocking: blocking,
            blocking_code: blocking ? "legacy_item_routed_forward" : nil,
            disposition: blocking ? failures.join(",") : "single_timely_native_paying_path",
            owner_user_id: owner_id,
            owner_label: owner_lbl,
            deadline_on: deadline,
            paying_path: paying_path,
            paying_path_count: path_count,
            evidence_checksum: obligation.original_checksum,
            details: {
              "obligation_kind" => obligation.obligation_kind,
              "origin_pay_period_id" => obligation.pay_period_id,
              "target_pay_period_id" => target&.id,
              "target_pay_date" => target&.pay_date&.iso8601,
              "destination_kind" => obligation.destination_kind,
              "guam_deadline_on" => deadline&.iso8601,
              "evidence_verified" => evidence_ok,
              "failures" => failures
            }
          )
        end
      end

      def evaluate_routed_forward_late_corrections
        dispositions = PayrollLateCorrectionDisposition.includes(:pay_period, :target_pay_period, deliveries: :target_pay_period)
          .where(company_id: @company.id).order(:id).to_a

        dispositions.each do |disp|
          next if disp.delivered?
          next unless disp.pay_period.end_date < @effective_on

          target = disp.effective_target_pay_period
          next unless target.present? && target.start_date >= @effective_on

          target_ok = target.company_id == @company.id && target.correction_status != "voided" && target.start_date >= @effective_on
          deadline = disp.deliver_by
          deadline_ok = target_ok && !disp.overdue?(@today) && target.pay_date <= deadline
          owner_ok = disp.approved_by_id.present?
          evidence_ok = disp.observed_source_digest.to_s.match?(TimekeepingHandoffRehearsal::SHA256_FORMAT)
          duplicate_count = if !target_ok
            0
          elsif disp.payroll_source_seal_id.present?
            dispositions.count do |other|
              other.payroll_source_seal_id.present? &&
                other.payroll_source_seal_id == disp.payroll_source_seal_id &&
                other.base_source_digest == disp.base_source_digest
            end
          else
            1
          end
          path_count = if !target_ok
            0
          elsif duplicate_count > 1
            duplicate_count
          else
            1
          end
          paying_path = if path_count > 1
            "conflict_multiple_paths"
          elsif path_count == 0
            "none"
          elsif disp.paying_path == "corrective_paycheck"
            "native_corrective_paycheck"
          else
            "native_next_regular"
          end

          failures = []
          failures << "missing_or_invalid_target_period" unless target_ok
          failures << "evidence_checksum_unverified" unless evidence_ok
          failures << "misses_guam_wage_deadline" unless deadline_ok
          failures << "missing_owner" unless owner_ok
          failures << "no_paying_path" if path_count == 0
          failures << "multiple_paying_paths" if path_count > 1
          blocking = failures.any?

          add_item(
            check_code: "legacy_item_routed_forward",
            item_key: "routed_late_correction:#{disp.id}",
            source_record_type: "PayrollLateCorrectionDisposition",
            source_record_id: disp.id.to_s,
            status: blocking ? "blocking" : "verified",
            blocking: blocking,
            blocking_code: blocking ? "legacy_item_routed_forward" : nil,
            disposition: blocking ? failures.join(",") : "single_timely_native_paying_path",
            owner_user_id: disp.approved_by_id,
            owner_label: user_label(disp.approved_by_id),
            deadline_on: deadline,
            paying_path: paying_path,
            paying_path_count: path_count,
            evidence_checksum: disp.observed_source_digest,
            details: {
              "origin_pay_period_id" => disp.pay_period_id,
              "target_pay_period_id" => target.id,
              "target_pay_date" => target.pay_date.iso8601,
              "guam_deadline_on" => deadline.iso8601,
              "failures" => failures
            }
          )
        end
      end

      def evaluate_routed_forward_manual_allocations
        TimeTrackingManualAllocation.includes(:pay_period)
          .where(company_id: @company.id)
          .where.not(status: "voided")
          .where("original_work_date < ?", @effective_on)
          .order(:id).find_each do |alloc|
            next unless alloc.pay_period.start_date >= @effective_on

            target_ok = alloc.pay_period.company_id == @company.id && alloc.pay_period.correction_status != "voided"
            deadline = alloc.original_work_date + GUAM_WAGE_DEADLINE_DAYS.days
            deadline_ok = target_ok && alloc.pay_period.pay_date <= deadline
            owner_ok = alloc.created_by_id.present?
            checksum = canonical_checksum("routed_manual_allocation", alloc.id, alloc.commit_command_id, alloc.original_work_date.iso8601)
            legacy_dup = if alloc.source_time_entry_id.present?
              TimeTrackingManualAllocation.joins(:pay_period)
                .where(company_id: @company.id, employee_id: alloc.employee_id, source_time_entry_id: alloc.source_time_entry_id)
                .where.not(id: alloc.id)
                .where.not(status: "voided")
                .where("pay_periods.end_date < ?", @effective_on)
                .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
                .exists?
            else
              false
            end
            path_count = if !target_ok
              0
            elsif legacy_dup
              2
            else
              1
            end
            paying_path = if path_count > 1
              "conflict_multiple_paths"
            elsif path_count == 0
              "none"
            else
              "native_next_regular"
            end
            failures = []
            failures << "missing_or_invalid_target_period" unless target_ok
            failures << "misses_guam_wage_deadline" unless deadline_ok
            failures << "missing_owner" unless owner_ok
            failures << "no_paying_path" if path_count == 0
            failures << "multiple_paying_paths" if path_count > 1
            blocking = failures.any?

            add_item(
              check_code: "legacy_item_routed_forward",
              item_key: "routed_manual_allocation:#{alloc.id}",
              source_record_type: "TimeTrackingManualAllocation",
              source_record_id: alloc.id.to_s,
              status: blocking ? "blocking" : "verified",
              blocking: blocking,
              blocking_code: blocking ? "legacy_item_routed_forward" : nil,
              disposition: blocking ? failures.join(",") : "single_timely_native_paying_path",
              owner_user_id: alloc.created_by_id,
              owner_label: user_label(alloc.created_by_id),
              deadline_on: deadline,
              paying_path: paying_path,
              paying_path_count: path_count,
              evidence_checksum: checksum,
              details: {
                "target_pay_period_id" => alloc.pay_period_id,
                "original_work_date" => alloc.original_work_date.iso8601,
                "target_pay_date" => alloc.pay_period.pay_date.iso8601,
                "guam_deadline_on" => deadline.iso8601,
                "failures" => failures
              }
            )
          end
      end

      # ── Helpers ───────────────────────────────────────────────────────────
      def parse_lookback_days(raw)
        return nil if raw.nil?

        days = Integer(raw.to_s, 10)
        raise ArgumentError, "lookback_days must be positive" unless days.positive?

        days
      end

      def effective_enforcing_fence
        @effective_enforcing_fence ||= if @fence&.enforcing? && @fence.native_effective_on == @effective_on
          @fence
        else
          TimekeepingPeriodOwnershipFence.new(
            company_id: @company.id,
            native_effective_on: @effective_on,
            state: "native_active",
            activation_generation: (@fence&.activation_generation || 0) + 1
          )
        end
      end

      def native_probe_period
        @native_probe_period ||= PayPeriod.where(company_id: @company.id)
          .where("correction_status IS DISTINCT FROM 'voided'")
          .where("start_date >= ?", @effective_on)
          .order(:start_date, :id).first ||
          PayPeriod.new(company_id: @company.id, start_date: @effective_on, end_date: @effective_on + 1.day)
      end

      def legacy_pay_periods
        @legacy_pay_periods ||= begin
          scope = PayPeriod.where(company_id: @company.id)
            .where("correction_status IS DISTINCT FROM 'voided'")
            .where("end_date < ?", @effective_on)
          scope = scope.where("end_date >= ?", @lookback_cutoff) if @lookback_cutoff
          scope.order(:start_date, :id).to_a
        end
      end

      def hypothetical_ownership(period)
        Timekeeping::PeriodOwnershipFence.ownership_for(
          company: @company,
          period: period,
          fence: effective_enforcing_fence
        )
      end

      def delayed_receipt_obligation?(obligation)
        obligation.obligation_status == "pending_evidence" &&
          (obligation.evidence_summary["delayed_receipt"] == true ||
           obligation.source_record_type.to_s.include?("receipt") ||
           obligation.source_record_type.to_s.include?("event"))
      end

      def legacy_origin_obligation?(obligation)
        return true if obligation.original_work_date && obligation.original_work_date < @effective_on
        return true if obligation.work_period_end && obligation.work_period_end < @effective_on
        return true if obligation.pay_period && obligation.pay_period.end_date < @effective_on

        false
      end

      # Statutory Guam 7-day wage deadline (22 GCA § 3201) ALWAYS caps the
      # obligation deadline: an operator-supplied action_due_on can tighten
      # the deadline, never relax it past statutory_deadline.
      def obligation_deadline(obligation)
        anchor = obligation.work_period_end || obligation.original_work_date || obligation.pay_period&.end_date
        statutory_deadline = anchor ? anchor + GUAM_WAGE_DEADLINE_DAYS.days : nil
        [ statutory_deadline, obligation.action_due_on ].compact.min || @effective_on
      end

      def obligation_owner_id(obligation)
        raw = obligation.evidence_summary["owner_user_id"]
        return raw.to_i if raw.present? && raw.to_i.positive?

        obligation.external_workforce_snapshot&.started_by_user_id
      end

      def obligation_owner_label(obligation)
        explicit = obligation.evidence_summary["owner_label"].to_s.strip
        return explicit if explicit.present?

        user_label(obligation_owner_id(obligation))
      end

      def count_paying_paths_for_obligation(obligation, paying_obligations, target_ok)
        return 0 unless target_ok && obligation.destination_kind.in?(%w[regular supplemental])

        paths = 1
        duplicate_obligations = paying_obligations.count do |other|
          next false if other.id == obligation.id

          same_worker_and_date = obligation.employee_id.present? && obligation.original_work_date.present? &&
            other.employee_id == obligation.employee_id &&
            other.original_work_date == obligation.original_work_date &&
            other.obligation_kind == obligation.obligation_kind

          same_source_ref = (obligation.raw_source_id.present? && other.raw_source_id == obligation.raw_source_id) ||
            (obligation.source_record_id.present? && other.source_record_id == obligation.source_record_id)

          same_worker_and_date || same_source_ref
        end
        paths += duplicate_obligations

        # Check if a non-voided legacy manual allocation ALSO pays the same work
        # (by employee + original_work_date, or by source reference when date/employee is absent).
        legacy_allocation_exists = if obligation.employee_id.present? && obligation.original_work_date.present?
          TimeTrackingManualAllocation.joins(:pay_period)
            .where(company_id: @company.id, employee_id: obligation.employee_id, original_work_date: obligation.original_work_date)
            .where.not(status: "voided")
            .where("pay_periods.end_date < ?", @effective_on)
            .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
            .exists?
        elsif obligation.raw_source_id.present?
          TimeTrackingManualAllocation.joins(:pay_period)
            .where(company_id: @company.id, source_time_entry_id: obligation.raw_source_id)
            .where.not(status: "voided")
            .where("pay_periods.end_date < ?", @effective_on)
            .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
            .exists?
        else
          false
        end
        paths += 1 if legacy_allocation_exists
        paths
      end

      def user_label(user_id)
        return nil unless user_id

        @user_labels ||= {}
        return @user_labels[user_id] if @user_labels.key?(user_id)

        user = User.find_by(id: user_id)
        @user_labels[user_id] = user ? "#{user.name} (User ##{user.id})" : "User ##{user_id}"
      end

      def parse_optional_date(raw)
        return nil if raw.blank?
        return raw if raw.is_a?(Date)

        Date.iso8601(raw.to_s)
      rescue ArgumentError, Date::Error
        nil
      end

      def canonical_checksum(*parts)
        TimeTracking::CanonicalPayload.checksum("parts" => parts.map(&:to_s))
      end

      def add_item(**attrs)
        @items << attrs
      end

      def canonical_item(item)
        {
          "check_code" => item[:check_code],
          "item_key" => item[:item_key],
          "source_record_type" => item[:source_record_type],
          "source_record_id" => item[:source_record_id],
          "status" => item[:status],
          "blocking" => item[:blocking],
          "blocking_code" => item[:blocking_code],
          "disposition" => item[:disposition],
          "owner_user_id" => item[:owner_user_id],
          "owner_label" => item[:owner_label],
          "deadline_on" => item[:deadline_on]&.iso8601,
          "paying_path" => item[:paying_path],
          "paying_path_count" => item[:paying_path_count],
          "evidence_checksum" => item[:evidence_checksum]
        }
      end

      def build_check_summary(sorted_items)
        CHECK_CODES.each_with_object({}) do |code, hash|
          group = sorted_items.select { |item| item[:check_code] == code }
          blocked = group.count { |item| item[:blocking] }
          hash[code] = {
            "status" => blocked.positive? ? "blocked" : "passed",
            "total_count" => group.size,
            "blocking_count" => blocked,
            "verified_count" => group.size - blocked,
            "blocking_codes" => group.select { |item| item[:blocking] }.map { |item| item[:blocking_code] }.uniq.sort
          }
        end
      end

      def build_invariants(sorted_items)
        routed = sorted_items.select { |item| item[:check_code] == "legacy_item_routed_forward" }
        calendars = sorted_items.select { |item| item[:check_code] == "published_calendar" }
        drafts = sorted_items.select { |item| item[:check_code] == "precreated_draft" }
        published_cals = calendars.select { |item| item[:item_key].start_with?("published_calendar:") }
        pinned_drafts = drafts.select { |item| item[:item_key].start_with?("precreated_draft:") }
        pre_boundary = sorted_items.select { |item| item[:item_key].start_with?("pre_boundary_path:") }

        {
          "disburses_money" => false,
          "boundary_spanning_periods_clear" => @boundary_spanning_ids.empty?,
          "prior_calendar_cannot_claim_native_time" => calendars.none? { |item| item[:blocking] } &&
            drafts.none? { |item| item[:blocking] } &&
            published_cals.all? { |item| item.dig(:details, "external_claim_refused_code") == Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE } &&
            pinned_drafts.all? { |item| item.dig(:details, "external_claim_refused_code") == Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE },
          "pre_boundary_legacy_completion_open" => pre_boundary.none? { |item| item[:blocking] },
          "all_routed_items_single_timely_path" => routed.all? { |item| !item[:blocking] && item[:paying_path_count] == 1 },
          "all_routed_items_preserve_evidence_and_deadline" => routed.all? { |item| !item[:blocking] && item[:evidence_checksum].present? && item[:deadline_on].present? }
        }
      end
    end
  end
end
