# frozen_string_literal: true

require "bigdecimal"

module W2c
  # Evaluates IRS electronic vs. paper W-2c channel rules (T.D. 9972),
  # enforces territorial Guam exclusion across all three SSA channels
  # (efw2c_upload, bso_direct_entry, paper_ssa), and checks SSA's 3-year,
  # 3-month, 15-day statutory wage-reduction correction window (Pub. 42-014 §3.1).
  class ChannelEligibility
    BSO_DIRECT_ENTRY_LIMIT = 25
    PRE_2024_THRESHOLD = 250
    MODERN_THRESHOLD = 10
    NOT_APPLICABLE_CHANNEL = "not_applicable_guam_only"
    SSA_CHANNELS = %w[efw2c_upload bso_direct_entry paper_ssa].freeze
    MANUAL_REASON_FORM_8508_WAIVER = "form_8508_waiver_paper_ssa"
    MANUAL_REASON_WAGE_REDUCTION_WINDOW = "wage_reduction_outside_window"
    SSA_WAGE_REDUCTION_FIELDS = %w[
      social_security_wages
      medicare_wages_tips
      social_security_tips
      nonqualified_plans
    ].freeze
    SSA_REPORTABLE_FIELDS = (
      W2c::Fields::NAME_FIELDS + W2c::Fields::SHARED_MONEY_FIELDS + %w[box12 box13 box14b]
    ).freeze

    Result = Struct.new(
      :targets_ssa,
      :required_filing_year,
      :threshold_applied,
      :threshold_rule,
      :original_medium,
      :efile_required_for_original,
      :original_return_count,
      :ssa_reportable_items,
      :guam_only_items,
      :recommended_channel,
      :selected_channel,
      :effective_channel,
      :allowed_channels,
      :blocked_channels,
      :form_8508_waiver_documented,
      :form_8508_waiver,
      :wage_reduction_cutoff_date,
      :wage_reduction_item_ids,
      :wage_reduction_outside_window,
      :manual_ssa_review_required,
      :manual_ssa_review_reasons,
      :manual_ssa_review_reason_codes,
      :manual_ssa_review_attested,
      :manual_ssa_review,
      :blockers,
      keyword_init: true
    ) do
      def eligible?
        blockers.empty?
      end

      def channel_allowed?(channel)
        allowed_channels.include?(channel.to_s)
      end

      def ssa_reportable_count
        ssa_reportable_items.size
      end

      def guam_only_excluded_count
        guam_only_items.size
      end

      def to_h
        {
          targets_ssa: targets_ssa,
          required_filing_year: required_filing_year,
          threshold_applied: threshold_applied,
          threshold_rule: threshold_rule,
          original_medium: original_medium,
          efile_required_for_original: efile_required_for_original,
          original_return_count: original_return_count,
          ssa_reportable_count: ssa_reportable_count,
          guam_only_excluded_count: guam_only_excluded_count,
          recommended_channel: recommended_channel,
          selected_channel: selected_channel,
          effective_channel: effective_channel,
          allowed_channels: allowed_channels,
          blocked_channels: blocked_channels,
          form_8508_waiver_documented: form_8508_waiver_documented,
          form_8508_waiver: form_8508_waiver,
          wage_reduction_cutoff_date: wage_reduction_cutoff_date&.iso8601,
          wage_reduction_item_ids: wage_reduction_item_ids,
          wage_reduction_outside_window: wage_reduction_outside_window,
          manual_ssa_review_required: manual_ssa_review_required,
          manual_ssa_review_reasons: manual_ssa_review_reasons,
          manual_ssa_review_reason_codes: manual_ssa_review_reason_codes,
          manual_ssa_review_attested: manual_ssa_review_attested,
          manual_ssa_review: manual_ssa_review,
          eligible: eligible?,
          blockers: blockers
        }
      end
    end

    def self.evaluate(batch, as_of: nil)
      new(batch, as_of: as_of).evaluate
    end

    # Statutory cutoff: 3 years, 3 months, and 15 days after the end of tax_year
    # (Dec 31 of Y + 3y 3m 15d = April 15 of Y + 4).
    def self.wage_reduction_cutoff_date(tax_year)
      Date.new(tax_year.to_i + 4, 4, 15)
    end

    # T.D. 9972 threshold keyed strictly to the calendar year the original
    # return was REQUIRED to be filed (tax_year + 1), never a late filing date.
    def self.required_filing_year_for(tax_year)
      tax_year.to_i + 1
    end

    def self.threshold_for_tax_year(tax_year)
      required_filing_year_for(tax_year) >= 2024 ? MODERN_THRESHOLD : PRE_2024_THRESHOLD
    end

    # Canonical SSA filter used across efw2c_upload, bso_direct_entry, and paper_ssa.
    # Omits employees whose corrections only change Guam territorial Boxes 1-2.
    def self.ssa_reportable_item?(item)
      return true if item.ssn_changed?

      (item.changed_fields & SSA_REPORTABLE_FIELDS).any?
    end

    def self.ssa_reportable_items(batch)
      batch.items.to_a.select { |item| ssa_reportable_item?(item) }
    end

    def self.guam_only_items(batch)
      batch.items.to_a.reject { |item| ssa_reportable_item?(item) }
    end

    # Strips Guam territorial income-tax Boxes 1 and 2 so they never enter any
    # SSA channel payload (EFW2C, BSO Direct Entry, or Paper SSA).
    def self.ssa_sanitized_values(values)
      W2c::Fields.normalize(values).except(*W2c::Fields::GUAM_MONEY_FIELDS)
    end

    # Canonical per-employee payload for BSO Direct Entry and Paper SSA views.
    def self.ssa_channel_payload(batch)
      ssa_reportable_items(batch).map do |item|
        before = ssa_sanitized_values(item.canonical_before)
        after = ssa_sanitized_values(item.canonical_after)
        changed = (item.changed_fields - W2c::Fields::GUAM_MONEY_FIELDS)
        {
          item_id: item.id,
          employee_id: item.employee_id,
          employee_name: item.employee&.full_name,
          before_ssn_masked: item.before_ssn_masked,
          after_ssn_masked: item.after_ssn_masked,
          ssn_changed: item.ssn_changed?,
          before_values: before,
          after_values: after,
          changed_fields: changed
        }
      end
    end

    def self.wage_reduction_item?(item)
      return false unless ssa_reportable_item?(item)

      before = item.canonical_before
      after = item.canonical_after
      SSA_WAGE_REDUCTION_FIELDS.any? do |field|
        BigDecimal(after.fetch(field, "0.00")) < BigDecimal(before.fetch(field, "0.00"))
      end
    end

    def self.form_8508_waiver_from(batch)
      raw = (batch.ssa_original_complete_metadata || {})["form_8508_waiver"]
      return nil unless raw.is_a?(Hash)

      reference = raw["reference"].to_s.strip.presence
      approved_on = parse_date(raw["approved_on"])
      return nil unless reference && approved_on && approved_on <= PayrollBusinessClock.today

      {
        "reference" => reference,
        "approved_on" => approved_on.iso8601,
        "notes" => raw["notes"].to_s.strip.presence,
        "recorded_by_id" => raw["recorded_by_id"],
        "recorded_at" => raw["recorded_at"]
      }.compact
    end

    def self.manual_ssa_review_from(batch)
      raw = (batch.ssa_original_complete_metadata || {})["manual_ssa_review"]
      return nil unless raw.is_a?(Hash) && raw["attested"] == true

      reviewed_on = parse_date(raw["reviewed_on"])
      proof = raw["exception_proof_reference"].to_s.strip.presence
      return nil unless reviewed_on && reviewed_on <= PayrollBusinessClock.today && proof

      {
        "attested" => true,
        "reviewed_on" => reviewed_on.iso8601,
        "exception_proof_reference" => proof,
        "reason_codes" => Array(raw["reason_codes"]).map(&:to_s).reject(&:empty?).uniq.sort,
        "notes" => raw["notes"].to_s.strip.presence,
        "reviewed_by_id" => raw["reviewed_by_id"],
        "reviewed_at" => raw["reviewed_at"]
      }.compact
    end

    def self.parse_date(value)
      return nil if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      nil
    end

    def initialize(batch, as_of: nil)
      @batch = batch
      @as_of = as_of || PayrollBusinessClock.today
    end

    def evaluate
      required_year = self.class.required_filing_year_for(@batch.tax_year)
      threshold = self.class.threshold_for_tax_year(@batch.tax_year)
      threshold_rule = required_year >= 2024 ? "2024_plus_10_aggregate" : "pre_2024_250_per_return_type"
      cutoff_date = self.class.wage_reduction_cutoff_date(@batch.tax_year)

      all_items = @batch.items.to_a
      ssa_items = all_items.select { |item| self.class.ssa_reportable_item?(item) }
      guam_only = all_items - ssa_items

      waiver = self.class.form_8508_waiver_from(@batch)
      waiver_documented = waiver.present?
      manual_review = self.class.manual_ssa_review_from(@batch)

      unless @batch.targets?("ssa")
        return build_result(
          targets_ssa: false,
          required_filing_year: required_year,
          threshold_applied: threshold,
          threshold_rule: threshold_rule,
          original_medium: nil,
          efile_required_for_original: nil,
          original_return_count: nil,
          ssa_reportable_items: ssa_items,
          guam_only_items: guam_only,
          recommended_channel: NOT_APPLICABLE_CHANNEL,
          selected_channel: @batch.ssa_submission_channel,
          effective_channel: NOT_APPLICABLE_CHANNEL,
          allowed_channels: [ NOT_APPLICABLE_CHANNEL ],
          blocked_channels: SSA_CHANNELS.index_with { "This batch targets Guam DRT only and is not submitted to SSA." },
          form_8508_waiver_documented: false,
          form_8508_waiver: nil,
          wage_reduction_cutoff_date: cutoff_date,
          wage_reduction_item_ids: [],
          wage_reduction_outside_window: false,
          manual_ssa_review_required: false,
          manual_ssa_review_reasons: [],
          manual_ssa_review_reason_codes: [],
          manual_ssa_review_attested: false,
          manual_ssa_review: nil,
          blockers: []
        )
      end

      original_medium, efile_required, original_return_count = resolve_original_filing_rules(threshold)
      wage_reduction_items = ssa_items.select { |item| self.class.wage_reduction_item?(item) }
      wage_reduction_outside_window = wage_reduction_items.any? && @as_of > cutoff_date

      allowed_channels = []
      blocked_channels = {}
      blockers = []
      manual_reasons = []
      manual_reason_codes = []

      if all_items.any? && ssa_items.empty?
        guam_only_msg = "Every employee in this batch only changes Guam territorial Boxes 1-2. Guam-only corrections are excluded from all SSA channels; switch target agencies to Guam DRT only or add a federal/FICA/SSN/name change."
        SSA_CHANNELS.each { |channel| blocked_channels[channel] = guam_only_msg }
        blockers << guam_only_msg
        recommended = NOT_APPLICABLE_CHANNEL
      elsif original_medium.nil? && efile_required.nil?
        missing_msg = "Link the SSA original (or record its filing medium and whether e-filing was required) to determine permitted SSA W-2c channels."
        SSA_CHANNELS.each { |channel| blocked_channels[channel] = missing_msg }
        blockers << missing_msg
        recommended = nil
      else
        allowed_channels, blocked_channels, recommended = evaluate_channels(
          efile_required: efile_required,
          original_medium: original_medium,
          ssa_count: ssa_items.size,
          required_year: required_year,
          threshold: threshold,
          waiver_documented: waiver_documented
        )
      end

      selected = @batch.ssa_submission_channel.presence
      effective = selected || recommended

      if effective.present? && !allowed_channels.include?(effective) && !(all_items.any? && ssa_items.empty?) && !(original_medium.nil? && efile_required.nil?)
        reason = blocked_channels[effective] || "Selected SSA submission channel '#{effective}' is not permitted for this batch."
        blockers << reason unless blockers.include?(reason)
      end

      if effective == "paper_ssa" && waiver_documented && (efile_required == true || original_medium == "electronic")
        manual_reason_codes << MANUAL_REASON_FORM_8508_WAIVER
        manual_reasons << "Paper SSA filing under an IRS Form 8508 corrections-only waiver (ref #{waiver['reference']}) requires reviewed manual SSA/CPA handling."
      end

      if wage_reduction_outside_window
        manual_reason_codes << MANUAL_REASON_WAGE_REDUCTION_WINDOW
        manual_reasons << "SSA wage reduction is outside SSA's 3-year, 3-month, 15-day statutory correction window (cutoff #{cutoff_date.iso8601}, Pub. 42-014 §3.1) and requires reviewed manual SSA/CPA handling with documented exception proof."
      end

      manual_reason_codes = manual_reason_codes.uniq.sort
      manual_required = manual_reason_codes.any?
      manual_attested = manual_required && manual_review.present? && (manual_reason_codes - Array(manual_review["reason_codes"])).empty?

      if manual_required && !manual_attested
        blockers << "Manual SSA/CPA review sign-off with documented exception proof is required before this batch can be marked ready to file."
      end

      build_result(
        targets_ssa: true,
        required_filing_year: required_year,
        threshold_applied: threshold,
        threshold_rule: threshold_rule,
        original_medium: original_medium,
        efile_required_for_original: efile_required,
        original_return_count: original_return_count,
        ssa_reportable_items: ssa_items,
        guam_only_items: guam_only,
        recommended_channel: recommended,
        selected_channel: selected,
        effective_channel: effective,
        allowed_channels: allowed_channels,
        blocked_channels: blocked_channels,
        form_8508_waiver_documented: waiver_documented,
        form_8508_waiver: waiver,
        wage_reduction_cutoff_date: cutoff_date,
        wage_reduction_item_ids: wage_reduction_items.map(&:id).compact,
        wage_reduction_outside_window: wage_reduction_outside_window,
        manual_ssa_review_required: manual_required,
        manual_ssa_review_reasons: manual_reasons,
        manual_ssa_review_reason_codes: manual_reason_codes,
        manual_ssa_review_attested: manual_attested,
        manual_ssa_review: manual_review,
        blockers: blockers.uniq
      )
    end

    private

    def build_result(**attrs)
      Result.new(**attrs)
    end

    def resolve_original_filing_rules(threshold)
      metadata = @batch.ssa_original_complete_metadata || {}
      return_count = parse_return_count(metadata["original_return_count"])

      if @batch.ssa_original_filing_record.present?
        record = @batch.ssa_original_filing_record
        medium = metadata["original_medium"].presence
        medium = "electronic" unless medium.in?(W2cCorrectionBatch::EXTERNAL_ORIGINAL_MEDIUMS)
        return_count ||= snapshot_return_count(record)
        efile_required = if [ true, false ].include?(metadata["efile_required_for_original"])
          metadata["efile_required_for_original"]
        elsif return_count
          return_count >= threshold
        else
          # In-app originals are filed electronically; when count is unknown,
          # treat as voluntary electronic (still requires electronic W-2c).
          false
        end
        [ medium, efile_required, return_count ]
      elsif @batch.ssa_external_original_reference.present?
        ref = @batch.ssa_external_original_reference
        medium = ref["original_medium"].presence
        medium = nil unless medium.in?(W2cCorrectionBatch::EXTERNAL_ORIGINAL_MEDIUMS)
        efile_required = if [ true, false ].include?(ref["efile_required_for_original"])
          ref["efile_required_for_original"]
        elsif return_count
          return_count >= threshold
        end
        [ medium, efile_required, return_count ]
      else
        [ nil, nil, return_count ]
      end
    end

    def evaluate_channels(efile_required:, original_medium:, ssa_count:, required_year:, threshold:, waiver_documented:)
      allowed = []
      blocked = {}
      threshold_note = "#{required_year} required filing year threshold: #{threshold} #{required_year >= 2024 ? 'aggregate information returns (T.D. 9972)' : 'returns per return type (pre-2024)'}"

      if efile_required == true
        allowed << "efw2c_upload"
        if ssa_count <= BSO_DIRECT_ENTRY_LIMIT
          allowed << "bso_direct_entry"
        else
          blocked["bso_direct_entry"] = "BSO Direct Entry allows at most #{BSO_DIRECT_ENTRY_LIMIT} SSA-reportable W-2c forms per submission (this batch has #{ssa_count}). Use EFW2C Upload."
        end
        if waiver_documented
          allowed << "paper_ssa"
        else
          blocked["paper_ssa"] = "Original return was required to be e-filed (#{threshold_note}). Paper W-2c is blocked unless a documented IRS Form 8508 corrections-only waiver is recorded."
        end
        [ allowed, blocked, "efw2c_upload" ]
      elsif original_medium == "electronic"
        allowed << "efw2c_upload"
        if ssa_count <= BSO_DIRECT_ENTRY_LIMIT
          allowed << "bso_direct_entry"
        else
          blocked["bso_direct_entry"] = "BSO Direct Entry allows at most #{BSO_DIRECT_ENTRY_LIMIT} SSA-reportable W-2c forms per submission (this batch has #{ssa_count}). Use EFW2C Upload."
        end
        if waiver_documented
          allowed << "paper_ssa"
        else
          blocked["paper_ssa"] = "Original return was filed electronically (voluntary e-file). Paper W-2c is blocked unless a documented IRS Form 8508 corrections-only waiver is recorded."
        end
        [ allowed, blocked, "efw2c_upload" ]
      elsif original_medium == "paper" && efile_required == false
        allowed << "paper_ssa"
        paper_only_msg = "Original return was a permitted paper filing (#{threshold_note}). Corrections to a permitted paper original must be filed on paper (Paper SSA); electronic W-2c routes are blocked."
        blocked["efw2c_upload"] = paper_only_msg
        blocked["bso_direct_entry"] = paper_only_msg
        [ allowed, blocked, "paper_ssa" ]
      else
        missing_msg = "Record both the SSA original filing medium and whether e-filing was required for the original."
        SSA_CHANNELS.each { |channel| blocked[channel] = missing_msg }
        [ allowed, blocked, nil ]
      end
    end

    def parse_return_count(raw)
      return nil if raw.nil? || raw == ""

      val = Integer(raw, exception: false)
      val && val >= 0 ? val : nil
    end

    def snapshot_return_count(record)
      snapshot = record.source_snapshot
      return nil unless snapshot.is_a?(Hash)

      parse_return_count(snapshot["employee_count"] || snapshot["w2_count"] || snapshot["return_count"])
    end
  end
end
