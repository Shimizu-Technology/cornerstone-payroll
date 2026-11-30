# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Reconciles a native PayrollItem and all committed corrective supplementals
    # targeting it (`correction_for_payroll_item_id`) as ONE correction lineage
    # for 2026+ Box 12 TP/TT reporting.
    #
    # Shared by W2GuAggregator, Workspace, and CsvPreviewExporter so that:
    # - Both original and corrective supplemental records are preserved untouched.
    # - A reporting-only classification on the original paycheck and a native
    #   corrective supplemental delta computed from a different baseline (e.g.
    #   original TT nil + reviewed $40, then supplemental commits $60 from $0
    #   baseline) NEVER double-count ($100); instead, the lineage digest changes,
    #   invalidating the prior review and requiring a single reconciled lineage
    #   review for the combined original + supplemental total ($60).
    # - Reviewed $0.00 TP (or mandatory service-charge reclassification) on a
    #   lineage that still leaves positive Social Security tips in Box 7 raises
    #   a hard wage-vs-tip correction blocker.
    class NativeLineage
      Result = Data.define(
        :original_item, :supplementals, :classification, :digest, :stale,
        :combined_gross_pay, :combined_reported_tips, :combined_overtime_hours,
        :combined_ss_tips, :native_tp, :native_tt,
        :effective_tp, :effective_tt,
        :uses_unresolved_tip_fallback,
        :needs_tip_review, :needs_overtime_review,
        :missing_tip_classification, :missing_qualified_overtime,
        :tip_wage_misclassification, :lineage_baseline_conflict, :lineage_note,
        :tipped_work_ranges, :status
      ) do
        def should_display?
          needs_tip_review || needs_overtime_review ||
            missing_tip_classification || missing_qualified_overtime ||
            tip_wage_misclassification || lineage_baseline_conflict ||
            classification.present?
        end
      end

      def self.group_and_evaluate(items:, classifications_by_item_id:)
        items = Array(items)
        by_id = items.index_by(&:id)
        supplementals_by_original = Hash.new { |h, k| h[k] = [] }
        roots = []

        items.each do |item|
          parent_id = item.correction_for_payroll_item_id
          if parent_id.present? && by_id.key?(parent_id)
            supplementals_by_original[parent_id] << item
          else
            roots << item
          end
        end

        roots.map do |original|
          supplementals = supplementals_by_original[original.id].sort_by(&:id)
          new(
            original: original,
            supplementals: supplementals,
            classifications_by_item_id: classifications_by_item_id
          ).call
        end
      end

      def initialize(original:, supplementals:, classifications_by_item_id:)
        @original = original
        @supplementals = Array(supplementals)
        @by_item = classifications_by_item_id || {}
      end

      def call
        lineage_items = [ original, *supplementals ]
        combined_gross = lineage_items.sum(0.to_d) { |i| i.gross_pay.to_d }.round(2)
        combined_reported_tips = lineage_items.sum(0.to_d) { |i| i.reported_tips.to_d }.round(2)
        combined_ot_hours = lineage_items.sum(0.to_d) { |i| i.overtime_hours.to_d }.round(4)
        combined_ss_tips = lineage_items.sum(0.to_d) { |i| W2GuTaxableWages.for_item(i).fetch(:ss_tips) }.round(2)

        digest = Box12SourceEvidence.for_payroll_item(original, supplementals: supplementals)
        orig_cls = by_item[original.id]
        supp_classifications = supplementals.filter_map { |s| by_item[s.id] }
        stale = (orig_cls.present? && orig_cls.source_evidence_digest != digest) || supp_classifications.any?
        orig_cls_fresh = orig_cls.present? && !stale && supp_classifications.empty?

        if supplementals.empty?
          evaluate_standalone(
            combined_gross: combined_gross,
            combined_reported_tips: combined_reported_tips,
            combined_ot_hours: combined_ot_hours,
            combined_ss_tips: combined_ss_tips,
            digest: digest,
            orig_cls: orig_cls,
            stale: stale,
            orig_cls_fresh: orig_cls_fresh
          )
        else
          evaluate_correction_lineage(
            combined_gross: combined_gross,
            combined_reported_tips: combined_reported_tips,
            combined_ot_hours: combined_ot_hours,
            combined_ss_tips: combined_ss_tips,
            digest: digest,
            orig_cls: orig_cls,
            supp_classifications: supp_classifications,
            stale: stale,
            orig_cls_fresh: orig_cls_fresh
          )
        end
      end

      private

      attr_reader :original, :supplementals, :by_item

      def evaluate_standalone(combined_gross:, combined_reported_tips:, combined_ot_hours:, combined_ss_tips:, digest:, orig_cls:, stale:, orig_cls_fresh:)
        native_tp = original.cash_tips_reported&.to_d&.round(2)
        native_tt = original.qualified_overtime_compensation&.to_d&.round(2)
        has_reviewed_tp = orig_cls.present? && !orig_cls.cash_tips_reported.nil?
        has_reviewed_tt = orig_cls.present? && !orig_cls.qualified_overtime_compensation.nil?
        needs_tip = (!combined_reported_tips.zero? || has_reviewed_tp) && native_tp.nil?
        needs_ot = (!combined_ot_hours.zero? || has_reviewed_tt) && native_tt.nil?

        if !native_tp.nil?
          effective_tp = native_tp
          missing_tp = false
          unresolved_tip_preview = false
        elsif orig_cls_fresh && has_reviewed_tp
          effective_tp = orig_cls.cash_tips_reported.to_d.round(2)
          missing_tp = false
          unresolved_tip_preview = false
        else
          effective_tp = combined_reported_tips
          missing_tp = !combined_reported_tips.zero? || has_reviewed_tp
          unresolved_tip_preview = missing_tp && !effective_tp.zero?
        end

        if !native_tt.nil?
          effective_tt = native_tt
          missing_tt = false
        elsif orig_cls_fresh && has_reviewed_tt
          effective_tt = orig_cls.qualified_overtime_compensation.to_d.round(2)
          missing_tt = false
        else
          effective_tt = 0.to_d
          missing_tt = !combined_ot_hours.zero? || has_reviewed_tt
        end

        explicit_service_charge = orig_cls&.service_charge_misclassification? &&
          (combined_reported_tips.positive? || combined_ss_tips.positive?)
        tip_wage_misclassification = explicit_service_charge || (
          native_tp.nil? && orig_cls_fresh &&
          lineage_tip_misclassified?(orig_cls, reported_tips: combined_reported_tips, ss_tips: combined_ss_tips)
        )

        status = if stale
          "stale"
        elsif !missing_tp && !missing_tt && !tip_wage_misclassification
          "resolved"
        else
          "unresolved"
        end

        tipped_ranges = if effective_tp.positive? || (missing_tp && combined_reported_tips.positive?)
          [ work_range(original) ]
        else
          []
        end

        Result.new(
          original_item: original,
          supplementals: [],
          classification: orig_cls,
          digest: digest,
          stale: stale,
          combined_gross_pay: combined_gross,
          combined_reported_tips: combined_reported_tips,
          combined_overtime_hours: combined_ot_hours,
          combined_ss_tips: combined_ss_tips,
          native_tp: native_tp,
          native_tt: native_tt,
          effective_tp: effective_tp,
          effective_tt: effective_tt,
          uses_unresolved_tip_fallback: unresolved_tip_preview,
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          missing_tip_classification: missing_tp,
          missing_qualified_overtime: missing_tt,
          tip_wage_misclassification: tip_wage_misclassification,
          lineage_baseline_conflict: false,
          lineage_note: nil,
          tipped_work_ranges: tipped_ranges,
          status: status
        )
      end

      def evaluate_correction_lineage(combined_gross:, combined_reported_tips:, combined_ot_hours:, combined_ss_tips:, digest:, orig_cls:, supp_classifications:, stale:, orig_cls_fresh:)
        supp_tp_sum = supplementals.sum(0.to_d) { |s| s.cash_tips_reported.to_d }.round(2)
        supp_tt_sum = supplementals.sum(0.to_d) { |s| s.qualified_overtime_compensation.to_d }.round(2)
        supp_tp_all_present = supplementals.all? { |s| !s.cash_tips_reported.nil? }
        supp_tt_all_present = supplementals.all? { |s| !s.qualified_overtime_compensation.nil? }
        supp_explicit_tp = supplementals.any? { |s| supplemental_explicitly_changed?(s, "reported_tips", :cash_tips_reported) }
        supp_explicit_tt = supplementals.any? { |s| supplemental_explicitly_changed?(s, "qualified_overtime_compensation", :qualified_overtime_compensation) }

        # --- TP (cash tips) reconciliation across the correction lineage ---
        tp_all_native = !original.cash_tips_reported.nil? && supp_tp_all_present && supp_classifications.empty?
        native_tp = tp_all_native ? (original.cash_tips_reported.to_d + supp_tp_sum).round(2) : nil
        native_fallback_tp = (original.reported_tips.to_d + supp_tp_sum).round(2)
        tp_conflict = false

        if tp_all_native
          effective_tp = native_tp
          missing_tp = false
          unresolved_tip_preview = false
          needs_tip = false
        elsif orig_cls_fresh && !orig_cls.cash_tips_reported.nil?
          # Fresh lineage review replaces the combined original + supplemental TP
          # total directly without double-counting the supplemental delta.
          effective_tp = orig_cls.cash_tips_reported.to_d.round(2)
          missing_tp = false
          unresolved_tip_preview = false
          needs_tip = true
        elsif orig_cls.present? && !orig_cls.cash_tips_reported.nil?
          # Prior reporting-only review is stale because a corrective supplemental
          # changed the lineage (even with a $0 TP delta). Fail closed until
          # re-reviewed; never emit $0 from a stale review or double-count.
          tp_conflict = supp_explicit_tp || !supp_tp_sum.zero? || supp_classifications.any?
          effective_tp = native_fallback_tp
          missing_tp = true
          unresolved_tip_preview = !effective_tp.zero?
          needs_tip = true
        elsif supp_classifications.any?
          tp_conflict = true
          effective_tp = native_fallback_tp
          missing_tp = true
          unresolved_tip_preview = !effective_tp.zero?
          needs_tip = true
        elsif combined_reported_tips.zero? && native_fallback_tp.zero? && supp_explicit_tp
          # Original tips were completely reversed by a native corrective supplemental.
          effective_tp = 0.to_d
          missing_tp = false
          unresolved_tip_preview = false
          needs_tip = false
        else
          effective_tp = native_fallback_tp
          missing_tp = !combined_reported_tips.zero? || !original.reported_tips.to_d.zero? || !supp_tp_sum.zero?
          unresolved_tip_preview = missing_tp && !effective_tp.zero?
          needs_tip = missing_tp
        end

        # --- TT (qualified overtime) reconciliation across the correction lineage ---
        tt_all_native = !original.qualified_overtime_compensation.nil? && supp_tt_all_present && supp_classifications.empty?
        native_tt = tt_all_native ? (original.qualified_overtime_compensation.to_d + supp_tt_sum).round(2) : nil
        tt_conflict = false

        if tt_all_native
          effective_tt = native_tt
          missing_tt = false
          needs_ot = false
        elsif orig_cls_fresh && !orig_cls.qualified_overtime_compensation.nil?
          # Fresh lineage review represents the reconciled total for the entire
          # correction lineage (original + supplementals) — never double-counted.
          effective_tt = orig_cls.qualified_overtime_compensation.to_d.round(2)
          missing_tt = false
          needs_ot = true
        elsif orig_cls.present? && !orig_cls.qualified_overtime_compensation.nil?
          # Prior reporting-only review on original (e.g. $40) is stale because
          # a corrective supplemental changed the lineage (even with a $0 TT
          # delta). Fail closed until re-reviewed; never emit $0 from a stale
          # review or double-count with a supplemental delta.
          tt_conflict = supp_explicit_tt || !supp_tt_sum.zero? || supp_classifications.any?
          effective_tt = supp_tt_sum
          missing_tt = true
          needs_ot = true
        elsif supp_classifications.any?
          tt_conflict = true
          effective_tt = supp_tt_sum
          missing_tt = true
          needs_ot = true
        elsif supp_explicit_tt
          # Corrective supplemental explicitly set TT from a $0 native baseline
          # with no conflicting reporting-only review on the original item.
          effective_tt = supp_tt_sum
          missing_tt = false
          needs_ot = false
        else
          effective_tt = 0.to_d
          missing_tt = !combined_ot_hours.zero? || !original.overtime_hours.to_d.zero?
          needs_ot = missing_tt
        end

        lineage_baseline_conflict = tp_conflict || tt_conflict
        explicit_service_charge = [ orig_cls, *supp_classifications ].compact.any?(&:service_charge_misclassification?) &&
          (combined_reported_tips.positive? || combined_ss_tips.positive?)
        tip_wage_misclassification = explicit_service_charge || (
          native_tp.nil? && orig_cls_fresh &&
          lineage_tip_misclassified?(orig_cls, reported_tips: combined_reported_tips, ss_tips: combined_ss_tips)
        )

        status = if stale || lineage_baseline_conflict
          "stale"
        elsif !missing_tp && !missing_tt && !tip_wage_misclassification
          "resolved"
        else
          "unresolved"
        end

        tipped_ranges = if effective_tp.positive? || (missing_tp && combined_reported_tips.positive?)
          [ work_range(original) ]
        else
          []
        end

        lineage_note = build_lineage_note(
          supp_count: supplementals.length,
          supp_tp_sum: supp_tp_sum,
          supp_tt_sum: supp_tt_sum,
          conflict: lineage_baseline_conflict,
          stale: stale
        )

        Result.new(
          original_item: original,
          supplementals: supplementals,
          classification: orig_cls,
          digest: digest,
          stale: stale,
          combined_gross_pay: combined_gross,
          combined_reported_tips: combined_reported_tips,
          combined_overtime_hours: combined_ot_hours,
          combined_ss_tips: combined_ss_tips,
          native_tp: native_tp,
          native_tt: native_tt,
          effective_tp: effective_tp,
          effective_tt: effective_tt,
          uses_unresolved_tip_fallback: unresolved_tip_preview,
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          missing_tip_classification: missing_tp,
          missing_qualified_overtime: missing_tt,
          tip_wage_misclassification: tip_wage_misclassification,
          lineage_baseline_conflict: lineage_baseline_conflict,
          lineage_note: lineage_note,
          tipped_work_ranges: tipped_ranges,
          status: status
        )
      end

      def supplemental_explicitly_changed?(supplemental, adjustment_key, column)
        adjustments = supplemental.calculation_context_snapshot.to_h.dig("corrective_paycheck", "input_adjustments").to_h
        adjustments.key?(adjustment_key) || !supplemental.public_send(column).to_d.zero?
      end

      def lineage_tip_misclassified?(cls, reported_tips:, ss_tips:)
        return true if cls.service_charge_misclassification? && (reported_tips.positive? || ss_tips.positive?)

        ss_tips.positive? && !cls.cash_tips_reported.nil? && cls.cash_tips_reported.to_d.zero?
      end

      def build_lineage_note(supp_count:, supp_tp_sum:, supp_tt_sum:, conflict:, stale: false)
        parts = [ "Includes #{supp_count} corrective supplemental#{'s' unless supp_count == 1}" ]
        parts << "native supplemental TP delta #{format('$%.2f', supp_tp_sum)}" if supp_tp_sum.nonzero?
        parts << "native supplemental TT delta #{format('$%.2f', supp_tt_sum)}" if supp_tt_sum.nonzero?
        if conflict
          "#{parts.join(' · ')}. Reporting-only review and corrective delta used different baselines — enter the single reconciled total for the entire correction lineage."
        elsif stale
          "#{parts.join(' · ')}. A corrective supplemental changed this paycheck lineage after the prior review — re-confirm the combined total for the entire lineage."
        else
          "#{parts.join(' · ')}. Any reviewed amount entered here represents the combined total for the entire correction lineage (original + supplementals)."
        end
      end

      def work_range(item)
        start_d = item.pay_period.start_date || item.pay_period.pay_date
        end_d = item.pay_period.end_date || item.pay_period.pay_date
        [ start_d, end_d ].min..[ start_d, end_d ].max
      end
    end
  end
end
