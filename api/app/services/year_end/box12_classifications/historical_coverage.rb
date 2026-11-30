# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Evaluates complete historical Box 12 TP/TT coverage for a single applied
    # HistoricalEmployeeYtdBalance. Shared by W2GuAggregator, Workspace,
    # CsvPreviewExporter, and Recorder so every surface enforces one rule:
    #
    # - Complete coverage must account for the entire effective ledger
    #   (raw imported paychecks + signed HistoricalPaycheckAdjustments +
    #   opening summaries) represented by the current applied bridge balance.
    # - Raw-check classifications can only prove coverage when there are no
    #   adjustments, no opening summaries, and the raw checks sum exactly to
    #   the current applied bridge balance, AND every raw-check review digest
    #   matches the current applied bridge balance.
    # - Any bridge change invalidates prior raw-check reviews. Where raw-check
    #   coverage cannot be proved, a fresh review of the whole current bridge
    #   balance is required.
    class HistoricalCoverage
      CheckResult = Data.define(
        :check, :classification, :digest, :stale, :fresh,
        :tips, :overtime_earnings, :overtime_hours, :overtime_labels,
        :needs_tip_review, :needs_overtime_review,
        :effective_tp, :effective_tt, :tip_wage_misclassification, :status
      )

      Result = Data.define(
        :balance, :batch_id, :balance_classification, :balance_digest, :balance_stale,
        :balance_tips, :balance_ot_earnings, :balance_ot_hours, :balance_ot_labels,
        :needs_tip_review, :needs_overtime_review,
        :can_prove_via_raw_checks, :requires_balance_review, :coverage_note,
        :has_adjustments, :adjustment_count, :has_opening_summary,
        :has_paycheck_classifications, :relevant_checks, :stale_count,
        :effective_tp, :effective_tt,
        :missing_tip_classification, :missing_qualified_overtime,
        :tip_wage_misclassification, :tipped_work_ranges, :status
      ) do
        def should_display?
          needs_tip_review || needs_overtime_review || balance_classification.present? || has_paycheck_classifications
        end
      end

      def self.evaluate(balance:, batch_id:, checks:, adjustments:, balance_classification:, paycheck_classifications_by_check_id:)
        new(
          balance: balance,
          batch_id: batch_id,
          checks: checks,
          adjustments: adjustments,
          balance_classification: balance_classification,
          paycheck_classifications_by_check_id: paycheck_classifications_by_check_id
        ).call
      end

      def initialize(balance:, batch_id:, checks:, adjustments:, balance_classification:, paycheck_classifications_by_check_id:)
        @balance = balance
        @batch_id = batch_id
        @checks = Array(checks)
        @adjustments = Array(adjustments)
        @balance_cls = balance_classification
        @by_check = paycheck_classifications_by_check_id || {}
      end

      def call
        balance_tips = balance.reported_tips.to_d.round(2)
        balance_has_tips = !balance_tips.zero?
        balance_ot_earnings = Box12SourceEvidence.historical_balance_overtime_earnings(balance)
        balance_ot_hours_raw = Box12SourceEvidence.historical_balance_overtime_hours(balance)
        balance_ot_labels_raw = Box12SourceEvidence.historical_balance_overtime_labels(balance)
        balance_has_ot = Box12SourceEvidence.historical_balance_overtime?(balance)
        balance_ss_tips = balance.social_security_taxable_tips.to_d.round(2)

        has_adjustments = adjustments.any?
        has_opening_summary = checks.any? { |c| Box12SourceEvidence.historical_paycheck_is_opening_summary?(c) }
        raw_checks_gross = checks.sum(0.to_d) { |c| c.gross_pay.to_d }.round(2)
        raw_checks_tips = checks.sum(0.to_d) { |c| Box12SourceEvidence.historical_paycheck_tips(c) }.round(2)
        raw_checks_ot_earnings = checks.sum(0.to_d) { |c| Box12SourceEvidence.historical_paycheck_overtime_earnings(c) }.round(2)

        can_prove_via_raw_checks = checks.any? &&
          !has_adjustments &&
          !has_opening_summary &&
          !balance.source_breakdown.to_h["prior_provider_verified"] &&
          raw_checks_gross == balance.gross_pay.to_d.round(2) &&
          raw_checks_tips == balance_tips &&
          raw_checks_ot_earnings == balance_ot_earnings

        requires_balance_review = !can_prove_via_raw_checks
        coverage_note = build_coverage_note(
          requires_balance_review: requires_balance_review,
          has_adjustments: has_adjustments,
          has_opening_summary: has_opening_summary
        )

        balance_digest = Box12SourceEvidence.for_historical_balance(balance)
        balance_stale = balance_cls.present? && balance_cls.source_evidence_digest != balance_digest
        balance_fresh = balance_cls.present? && !balance_stale

        relevant_raw_checks = checks.select do |check|
          by_check.key?(check.id) ||
            Box12SourceEvidence.historical_paycheck_has_tips?(check) ||
            Box12SourceEvidence.historical_paycheck_has_overtime?(check)
        end
        has_paycheck_cls = relevant_raw_checks.any? { |check| by_check.key?(check.id) }

        check_results = relevant_raw_checks.map do |check|
          evaluate_check(
            check: check,
            balance_ss_tips: balance_ss_tips,
            can_prove_via_raw_checks: can_prove_via_raw_checks
          )
        end

        # Carry forward every constituent check's and adjustment's TP/TT candidate
        # signal (including OT/DT hours when earnings were booked under "Regular")
        # so whole-bridge review never silently drops a candidate to $0.
        any_check_has_tips = check_results.any?(&:needs_tip_review)
        any_check_has_ot = check_results.any?(&:needs_overtime_review)
        any_adjustment_has_tips = adjustments.any? { |adj| Box12SourceEvidence.historical_adjustment_has_tips?(adj) }
        any_adjustment_has_ot = adjustments.any? { |adj| Box12SourceEvidence.historical_adjustment_has_overtime?(adj) }

        bridge_needs_tips = balance_has_tips || any_check_has_tips || any_adjustment_has_tips
        bridge_needs_ot = balance_has_ot || any_check_has_ot || any_adjustment_has_ot

        check_ot_hours = check_results.sum(0.to_d, &:overtime_hours)
        adj_ot_hours = adjustments.sum(0.to_d) { |adj| Box12SourceEvidence.historical_adjustment_overtime_hours(adj) }
        balance_ot_hours = (balance_ot_hours_raw.nonzero? ? balance_ot_hours_raw : (check_ot_hours + adj_ot_hours)).round(4)
        balance_ot_labels = (
          balance_ot_labels_raw +
          check_results.flat_map(&:overtime_labels) +
          adjustments.flat_map { |adj| Box12SourceEvidence.historical_adjustment_overtime_labels(adj) }
        ).uniq.sort

        stale_count = (balance_stale ? 1 : 0) + check_results.count(&:stale)

        if balance_cls
          effective_tp = balance_fresh && !balance_cls.cash_tips_reported.nil? ? balance_cls.cash_tips_reported.to_d.round(2) : 0.to_d
          effective_tt = balance_fresh && !balance_cls.qualified_overtime_compensation.nil? ? balance_cls.qualified_overtime_compensation.to_d.round(2) : 0.to_d
          missing_tip = bridge_needs_tips && !(balance_fresh && !balance_cls.cash_tips_reported.nil?)
          missing_ot = bridge_needs_ot && !(balance_fresh && !balance_cls.qualified_overtime_compensation.nil?)
          explicit_service_charge = balance_cls.service_charge_misclassification? &&
            (balance_tips.positive? || balance_ss_tips.positive?)
          tip_wage_misclassification = explicit_service_charge || (
            balance_fresh && balance_misclassified?(balance_cls, balance_tips: balance_tips, balance_ss_tips: balance_ss_tips)
          )
          status = if balance_stale
            "stale"
          elsif !missing_tip && !missing_ot && !tip_wage_misclassification
            "resolved"
          else
            "unresolved"
          end
          tipped_ranges = if effective_tp.positive? || (missing_tip && balance_tips.positive?)
            balance_tipped_work_ranges(balance_tips: balance_tips, has_opening_summary: has_opening_summary)
          else
            []
          end
        elsif can_prove_via_raw_checks
          effective_tp = check_results.sum(0.to_d, &:effective_tp).round(2)
          effective_tt = check_results.sum(0.to_d, &:effective_tt).round(2)
          tip_unresolved = check_results.count { |c| c.needs_tip_review && !(c.fresh && !c.classification.cash_tips_reported.nil?) }
          tip_resolved = check_results.count { |c| c.needs_tip_review && c.fresh && !c.classification.cash_tips_reported.nil? }
          ot_unresolved = check_results.count { |c| c.needs_overtime_review && !(c.fresh && !c.classification.qualified_overtime_compensation.nil?) }
          ot_resolved = check_results.count { |c| c.needs_overtime_review && c.fresh && !c.classification.qualified_overtime_compensation.nil? }

          missing_tip = tip_unresolved.positive? || (bridge_needs_tips && tip_resolved.zero?)
          missing_ot = ot_unresolved.positive? || (bridge_needs_ot && ot_resolved.zero?)
          tip_wage_misclassification = check_results.any?(&:tip_wage_misclassification)
          status = if check_results.any?(&:stale)
            "stale"
          elsif !missing_tip && !missing_ot && !tip_wage_misclassification
            "resolved"
          else
            "unresolved"
          end
          tipped_ranges = check_results.filter_map do |c|
            next unless c.effective_tp.positive? || (c.needs_tip_review && c.tips.positive? && !(c.fresh && !c.classification.cash_tips_reported.nil?))

            check_work_range(c.check)
          end
        else
          # Coverage via raw checks cannot be proved (ledger adjustments, opening
          # summary, or bridge mismatch). Require a fresh review of the whole
          # current bridge balance and never file partial raw-check sums.
          effective_tp = 0.to_d
          effective_tt = 0.to_d
          has_tip_check_cls = check_results.any? { |c| c.classification&.cash_tips_reported.present? }
          has_ot_check_cls = check_results.any? { |c| c.classification&.qualified_overtime_compensation.present? }
          missing_tip = bridge_needs_tips || has_tip_check_cls
          missing_ot = bridge_needs_ot || has_ot_check_cls
          tip_wage_misclassification = check_results.any? { |c| c.classification&.service_charge_misclassification? } &&
            (balance_tips.positive? || balance_ss_tips.positive?)
          status = if check_results.any?(&:stale)
            "stale"
          elsif missing_tip || missing_ot || tip_wage_misclassification
            "unresolved"
          else
            "resolved"
          end
          tipped_ranges = if missing_tip && balance_tips.positive?
            balance_tipped_work_ranges(balance_tips: balance_tips, has_opening_summary: has_opening_summary)
          else
            []
          end
        end

        Result.new(
          balance: balance,
          batch_id: batch_id,
          balance_classification: balance_cls,
          balance_digest: balance_digest,
          balance_stale: balance_stale,
          balance_tips: balance_tips,
          balance_ot_earnings: balance_ot_earnings,
          balance_ot_hours: balance_ot_hours,
          balance_ot_labels: balance_ot_labels,
          needs_tip_review: bridge_needs_tips,
          needs_overtime_review: bridge_needs_ot,
          can_prove_via_raw_checks: can_prove_via_raw_checks,
          requires_balance_review: requires_balance_review,
          coverage_note: coverage_note,
          has_adjustments: has_adjustments,
          adjustment_count: adjustments.length,
          has_opening_summary: has_opening_summary,
          has_paycheck_classifications: has_paycheck_cls,
          relevant_checks: check_results,
          stale_count: stale_count,
          effective_tp: effective_tp,
          effective_tt: effective_tt,
          missing_tip_classification: missing_tip,
          missing_qualified_overtime: missing_ot,
          tip_wage_misclassification: tip_wage_misclassification,
          tipped_work_ranges: tipped_ranges,
          status: status
        )
      end

      private

      attr_reader :balance, :batch_id, :checks, :adjustments, :balance_cls, :by_check

      def evaluate_check(check:, balance_ss_tips:, can_prove_via_raw_checks:)
        cls = by_check[check.id]
        digest = Box12SourceEvidence.for_historical_paycheck(check, balance: balance)
        stale = cls.present? && (cls.source_evidence_digest != digest || !can_prove_via_raw_checks)
        fresh = cls.present? && !stale

        tips = Box12SourceEvidence.historical_paycheck_tips(check)
        ot_earnings = Box12SourceEvidence.historical_paycheck_overtime_earnings(check)
        ot_hours = Box12SourceEvidence.historical_paycheck_overtime_hours(check)
        ot_labels = Box12SourceEvidence.historical_paycheck_overtime_labels(check)
        needs_tip = !tips.zero?
        needs_ot = !ot_earnings.zero? || !ot_hours.zero?

        effective_tp = fresh && !cls.cash_tips_reported.nil? ? cls.cash_tips_reported.to_d.round(2) : 0.to_d
        effective_tt = fresh && !cls.qualified_overtime_compensation.nil? ? cls.qualified_overtime_compensation.to_d.round(2) : 0.to_d
        tip_misclassified = fresh && check_misclassified?(cls, tips: tips, balance_ss_tips: balance_ss_tips)

        status = if stale
          "stale"
        elsif (!needs_tip || (fresh && !cls.cash_tips_reported.nil?)) &&
              (!needs_ot || (fresh && !cls.qualified_overtime_compensation.nil?)) &&
              !tip_misclassified
          "resolved"
        else
          "unresolved"
        end

        CheckResult.new(
          check: check,
          classification: cls,
          digest: digest,
          stale: stale,
          fresh: fresh,
          tips: tips,
          overtime_earnings: ot_earnings,
          overtime_hours: ot_hours,
          overtime_labels: ot_labels,
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          effective_tp: effective_tp,
          effective_tt: effective_tt,
          tip_wage_misclassification: tip_misclassified,
          status: status
        )
      end

      def balance_misclassified?(cls, balance_tips:, balance_ss_tips:)
        return true if cls.service_charge_misclassification? && (balance_tips.positive? || balance_ss_tips.positive?)

        balance_ss_tips.positive? && !cls.cash_tips_reported.nil? && cls.cash_tips_reported.to_d.zero?
      end

      def check_misclassified?(cls, tips:, balance_ss_tips:)
        return true if cls.service_charge_misclassification? && (tips.positive? || balance_ss_tips.positive?)

        tips.positive? && balance_ss_tips.positive? && !cls.cash_tips_reported.nil? && cls.cash_tips_reported.to_d.zero?
      end

      def build_coverage_note(requires_balance_review:, has_adjustments:, has_opening_summary:)
        return nil unless requires_balance_review

        if has_adjustments && has_opening_summary
          "This applied bridge includes signed ledger adjustments and opening summary amounts. Review the full current historical YTD balance rather than individual raw checks."
        elsif has_adjustments
          "This applied bridge includes #{adjustments.length} ledger adjustment#{'s' unless adjustments.length == 1}. Raw check reviews cannot prove complete coverage; review the full current historical YTD balance."
        elsif has_opening_summary
          "This applied bridge includes opening summary amounts without itemized paychecks. Review the full current historical YTD balance."
        else
          "Raw imported checks do not prove complete coverage of this applied bridge balance. Review the full current historical YTD balance."
        end
      end

      def balance_tipped_work_ranges(balance_tips:, has_opening_summary:)
        adjustments_by_check = adjustments.group_by(&:historical_paycheck_id)
        checks_by_id = checks.index_by(&:id)
        ledger_tips_total = 0.to_d
        tipped_ranges = []

        checks.each do |check|
          check_adjs = adjustments_by_check.fetch(check.id, [])
          effective_check_tips = (
            Box12SourceEvidence.historical_paycheck_tips(check) +
            check_adjs.sum(0.to_d) { |adj| Box12SourceEvidence.historical_adjustment_tips(adj) }
          ).round(2)
          ledger_tips_total += effective_check_tips
          next unless effective_check_tips.positive?

          tipped_ranges << if Box12SourceEvidence.historical_paycheck_is_opening_summary?(check)
            opening_start = Date.new(balance.tax_year, 1, 1)
            opening_end = check.period_end || check.pay_date
            [ opening_start, opening_end ].min..[ opening_start, opening_end ].max
          else
            check_work_range(check)
          end
        end

        adjustments.each do |adj|
          next if checks_by_id.key?(adj.historical_paycheck_id)

          adj_tips = Box12SourceEvidence.historical_adjustment_tips(adj)
          ledger_tips_total += adj_tips
          if adj_tips.positive?
            date = adj.effective_pay_date
            tipped_ranges << (date..date)
          end
        end

        # Use the exact work periods where tips were earned whenever the
        # itemized ledger accounts for the bridge balance's reported tips, so
        # unrelated adjustments never drag untipped periods' Box 14b codes onto
        # the W-2. Fall back to the full bridge span only when tipped periods
        # cannot be proved from the itemized ledger.
        return tipped_ranges if tipped_ranges.any? && ledger_tips_total.round(2) == balance_tips.round(2)

        start_date = if has_opening_summary
          Date.new(balance.tax_year, 1, 1)
        else
          checks.filter_map { |c| c.period_start || c.pay_date }.min || Date.new(balance.tax_year, 1, 1)
        end
        end_date = balance.through_period_end || balance.through_pay_date
        [ [ start_date, end_date ].min..[ start_date, end_date ].max ]
      end

      def check_work_range(check)
        start_d = check.period_start || check.pay_date
        end_d = check.period_end || check.pay_date
        [ start_d, end_d ].min..[ start_d, end_d ].max
      end
    end
  end
end
