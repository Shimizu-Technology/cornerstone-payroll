# frozen_string_literal: true

require "date"

module Form941x
  # Pure IRS Form 941-X Schedule B applicability and penny-for-penny
  # reconciliation engine.
  #
  # Strictly decoupled from underpayment payment timing (underpayment_paid_on /
  # interest-free eligibility). Mode is driven SOLELY by:
  #   - depositor schedule (monthly vs semiweekly)
  #   - tax correction direction (underreported increase vs overreported decrease)
  #   - filing timeliness by the discovery-based return due date
  #   - applicable FTD penalty condition (distinguishing an FTD penalty caused
  #     specifically by an incorrect/incomplete/missing Schedule B from an
  #     unrelated FTD penalty, plus prior FTD abatements/interest-free history)
  class ScheduleBEngine
    DEPOSITOR_SCHEDULES = %w[monthly semiweekly].freeze
    MONTH_KEYS = %w[month_1 month_2 month_3].freeze
    BOOLEAN_INPUT_KEYS = %w[
      has_assessed_ftd_penalty
      ftd_penalty_caused_by_schedule_b_error
      prior_ftd_abatement_or_interest_free
      schedule_b_contested_or_uncertain
    ].freeze
    MONEY_INPUT_KEYS = %w[original_line_12_total_tax target_total_liability].freeze
    ALLOWED_INPUT_KEYS = (
      %w[depositor_schedule daily_liabilities month_totals quarter_total resolved_target_total_liability] +
      BOOLEAN_INPUT_KEYS +
      MONEY_INPUT_KEYS
    ).freeze

    MODE_LABELS = {
      "not_applicable_monthly" => "Not applicable (monthly depositor)",
      "omitted_timely_increase" => "Omitted — timely underreported increase",
      "omitted_decrease_no_ftd_penalty" => "Omitted — tax decrease without assessed FTD penalty",
      "reconciled_amended_schedule_b" => "Reconciled Amended Schedule B required",
      "manual_cpa_schedule_b" => "Manual CPA Schedule B required"
    }.freeze

    Result = Struct.new(
      :mode, :mode_label, :disposition_explanation, :depositor_schedule,
      :has_assessed_ftd_penalty, :ftd_penalty_caused_by_schedule_b_error,
      :prior_ftd_abatement_or_interest_free, :schedule_b_contested_or_uncertain,
      :original_line_12_total_tax, :target_total_liability, :resolved_target_total_liability,
      :daily_liabilities, :month_totals, :quarter_total, :reconciliation_difference,
      :reconciled, :month_metadata, :errors, :readiness_blockers, :warnings,
      :manual_cpa_review_reasons,
      keyword_init: true
    ) do
      def valid?
        errors.empty?
      end

      def manual_cpa_review_required
        manual_cpa_review_reasons.any?
      end

      # Canonical JSONB payload persisted in form_941x_corrections.amended_schedule_b.
      def persisted_payload
        return nil if blank_inputs?

        payload = {
          "depositor_schedule" => depositor_schedule,
          "has_assessed_ftd_penalty" => has_assessed_ftd_penalty,
          "ftd_penalty_caused_by_schedule_b_error" => ftd_penalty_caused_by_schedule_b_error,
          "prior_ftd_abatement_or_interest_free" => prior_ftd_abatement_or_interest_free,
          "schedule_b_contested_or_uncertain" => schedule_b_contested_or_uncertain
        }
        payload["original_line_12_total_tax"] = Calculator.format_money(original_line_12_total_tax) if original_line_12_total_tax
        payload["target_total_liability"] = Calculator.format_money(target_total_liability) if target_total_liability
        if daily_liabilities.values.any?(&:any?) || mode == "reconciled_amended_schedule_b"
          payload["daily_liabilities"] = daily_liabilities
          payload["month_totals"] = month_totals
          payload["quarter_total"] = Calculator.format_money(quarter_total)
        end
        payload.compact
      end

      def payload
        {
          mode: mode,
          mode_label: mode_label,
          disposition_explanation: disposition_explanation,
          depositor_schedule: depositor_schedule,
          has_assessed_ftd_penalty: has_assessed_ftd_penalty,
          ftd_penalty_caused_by_schedule_b_error: ftd_penalty_caused_by_schedule_b_error,
          prior_ftd_abatement_or_interest_free: prior_ftd_abatement_or_interest_free,
          schedule_b_contested_or_uncertain: schedule_b_contested_or_uncertain,
          original_line_12_total_tax: original_line_12_total_tax && Calculator.format_money(original_line_12_total_tax),
          target_total_liability: target_total_liability && Calculator.format_money(target_total_liability),
          resolved_target_total_liability: resolved_target_total_liability && Calculator.format_money(resolved_target_total_liability),
          daily_liabilities: daily_liabilities,
          month_totals: month_totals,
          quarter_total: Calculator.format_money(quarter_total),
          reconciliation_difference: reconciliation_difference && Calculator.format_money(reconciliation_difference),
          reconciled: reconciled,
          month_metadata: month_metadata,
          errors: errors,
          readiness_blockers: readiness_blockers,
          warnings: warnings,
          manual_cpa_review_reasons: manual_cpa_review_reasons,
          manual_cpa_review_required: manual_cpa_review_required
        }
      end

      private

      def blank_inputs?
        depositor_schedule.nil? &&
          !has_assessed_ftd_penalty &&
          !ftd_penalty_caused_by_schedule_b_error &&
          !prior_ftd_abatement_or_interest_free &&
          !schedule_b_contested_or_uncertain &&
          original_line_12_total_tax.nil? &&
          target_total_liability.nil? &&
          daily_liabilities.values.all?(&:empty?)
      end
    end

    def self.quarter_months(tax_year, quarter)
      year = tax_year.to_i
      q = quarter.to_i
      return [] unless year.between?(2000, 2100) && q.between?(1, 4)

      (1..3).map do |slot|
        month = ((q - 1) * 3) + slot
        days = Date.new(year, month, -1).day
        {
          key: "month_#{slot}",
          slot: slot,
          month: month,
          name: Date::MONTHNAMES[month],
          days_in_month: days
        }
      end
    end

    def self.for(correction, result:, statute:)
      new(
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        process_type: correction.process_type,
        total_tax_correction: result ? result.total_tax_correction : correction.total_tax_correction,
        discovery_date_present: correction.discovery_date.present?,
        timely_by_discovery_due_date: statute&.timely_by_discovery_due_date,
        amended_schedule_b: correction.amended_schedule_b
      )
    end

    def initialize(tax_year:, quarter:, process_type:, total_tax_correction:, discovery_date_present: false,
      timely_by_discovery_due_date: nil, amended_schedule_b: nil)
      @tax_year = tax_year.to_i
      @quarter = quarter.to_i
      @process_type = process_type.to_s
      @total_tax_correction = Calculator.money(total_tax_correction)
      @discovery_date_present = discovery_date_present == true
      @timely_by_discovery_due_date = timely_by_discovery_due_date
      @raw = amended_schedule_b
    end

    def call
      @errors = []
      @readiness_blockers = []
      @warnings = []
      @cpa_reasons = []
      @months = self.class.quarter_months(@tax_year, @quarter)

      parsed = parse_inputs!
      daily, month_totals, quarter_total = parse_daily_liabilities!(parsed[:daily_liabilities])
      mode = determine_mode!(parsed)
      resolved_target = resolve_target!(parsed[:original_line_12_total_tax], parsed[:target_total_liability], mode: mode)
      diff, reconciled = evaluate_reconciliation!(mode, quarter_total, resolved_target)

      Result.new(
        mode: mode,
        mode_label: MODE_LABELS[mode],
        disposition_explanation: disposition_explanation_for(mode, parsed),
        depositor_schedule: parsed[:depositor_schedule],
        has_assessed_ftd_penalty: parsed[:has_assessed_ftd_penalty],
        ftd_penalty_caused_by_schedule_b_error: parsed[:ftd_penalty_caused_by_schedule_b_error],
        prior_ftd_abatement_or_interest_free: parsed[:prior_ftd_abatement_or_interest_free],
        schedule_b_contested_or_uncertain: parsed[:schedule_b_contested_or_uncertain],
        original_line_12_total_tax: parsed[:original_line_12_total_tax],
        target_total_liability: parsed[:target_total_liability],
        resolved_target_total_liability: resolved_target,
        daily_liabilities: daily,
        month_totals: month_totals,
        quarter_total: quarter_total,
        reconciliation_difference: diff,
        reconciled: reconciled,
        month_metadata: @months,
        errors: @errors.uniq,
        readiness_blockers: @readiness_blockers.uniq,
        warnings: @warnings.uniq,
        manual_cpa_review_reasons: @cpa_reasons.uniq
      )
    end

    private

    def parse_inputs!
      defaults = {
        depositor_schedule: nil,
        has_assessed_ftd_penalty: false,
        ftd_penalty_caused_by_schedule_b_error: false,
        prior_ftd_abatement_or_interest_free: false,
        schedule_b_contested_or_uncertain: false,
        original_line_12_total_tax: nil,
        target_total_liability: nil,
        daily_liabilities: {}
      }
      return defaults if @raw.nil? || (@raw.respond_to?(:empty?) && @raw.empty?)

      hash = @raw.respond_to?(:to_unsafe_h) ? @raw.to_unsafe_h : @raw
      unless hash.is_a?(Hash)
        @errors << "Amended Schedule B must be an object."
        return defaults
      end

      stringified = hash.stringify_keys
      unknown = stringified.keys - ALLOWED_INPUT_KEYS
      @errors << "Amended Schedule B contains unsupported fields: #{unknown.sort.join(', ')}." if unknown.any?

      schedule = stringified["depositor_schedule"].to_s.strip.downcase.presence
      if schedule && !DEPOSITOR_SCHEDULES.include?(schedule)
        @errors << "Choose monthly or semiweekly for the federal depositor schedule."
        schedule = nil
      end

      flags = BOOLEAN_INPUT_KEYS.to_h do |key|
        [ key.to_sym, ActiveModel::Type::Boolean.new.cast(stringified[key]) == true ]
      end

      if flags[:ftd_penalty_caused_by_schedule_b_error] && !flags[:has_assessed_ftd_penalty]
        @errors << "FTD penalty caused by a Schedule B error cannot be selected unless an assessed FTD penalty is also selected."
      end

      original_line_12 = parse_non_negative_money(stringified["original_line_12_total_tax"], "Original Form 941 Line 12 total tax")
      target_total = parse_non_negative_money(stringified["target_total_liability"], "Amended Schedule B target total liability")

      defaults.merge(flags).merge(
        depositor_schedule: schedule,
        original_line_12_total_tax: original_line_12,
        target_total_liability: target_total,
        daily_liabilities: stringified["daily_liabilities"]
      )
    end

    def parse_daily_liabilities!(raw_daily)
      empty_daily = MONTH_KEYS.index_with { {} }
      empty_totals = MONTH_KEYS.index_with { "0.00" }
      return [ empty_daily, empty_totals, BigDecimal("0") ] if raw_daily.nil? || (raw_daily.respond_to?(:empty?) && raw_daily.empty?)

      hash = raw_daily.respond_to?(:to_unsafe_h) ? raw_daily.to_unsafe_h : raw_daily
      unless hash.is_a?(Hash)
        @errors << "Amended Schedule B daily liabilities must be an object grouped by month_1, month_2, and month_3."
        return [ empty_daily, empty_totals, BigDecimal("0") ]
      end

      stringified = hash.stringify_keys
      unknown_months = stringified.keys - MONTH_KEYS
      @errors << "Amended Schedule B daily liabilities must only use month_1, month_2, and month_3." if unknown_months.any?

      daily = {}
      month_totals = {}
      quarter_total = BigDecimal("0")

      @months.each do |meta|
        key = meta[:key]
        raw_month = stringified[key]
        if raw_month.nil? || (raw_month.respond_to?(:empty?) && raw_month.empty?)
          daily[key] = {}
          month_totals[key] = "0.00"
          next
        end

        month_hash = raw_month.respond_to?(:to_unsafe_h) ? raw_month.to_unsafe_h : raw_month
        unless month_hash.is_a?(Hash)
          @errors << "Amended Schedule B #{meta[:name]} entries must be an object mapping day numbers to dollar amounts."
          daily[key] = {}
          month_totals[key] = "0.00"
          next
        end

        entries = {}
        month_sum = BigDecimal("0")
        month_hash.each do |raw_day, raw_amount|
          day_str = raw_day.to_s.strip
          unless day_str.match?(/\A0?[1-9]\d?\z/)
            @errors << "Amended Schedule B #{meta[:name]} day #{day_str.inspect} is not a valid calendar day."
            next
          end
          day = day_str.to_i
          unless day.between?(1, meta[:days_in_month])
            @errors << "Amended Schedule B #{meta[:name]} day #{day} is not a valid calendar day for #{meta[:name]} #{@tax_year} (1–#{meta[:days_in_month]})."
            next
          end

          canonical_day = day.to_s
          if entries.key?(canonical_day)
            @errors << "Amended Schedule B #{meta[:name]} day #{day} was listed more than once."
            next
          end
          next if raw_amount.nil? || (raw_amount.is_a?(String) && raw_amount.strip.empty?)

          amount = parse_non_negative_money(raw_amount, "Amended Schedule B #{meta[:name]} day #{day}")
          next unless amount

          entries[canonical_day] = Calculator.format_money(amount)
          month_sum += amount
        end

        daily[key] = entries.sort_by { |day_key, _| day_key.to_i }.to_h
        month_totals[key] = Calculator.format_money(month_sum)
        quarter_total += month_sum
      end

      [ daily, month_totals, quarter_total ]
    end

    def resolve_target!(original_line_12, explicit_target, mode:)
      if original_line_12
        computed = (original_line_12 + @total_tax_correction).round(2, BigDecimal::ROUND_HALF_UP)
        if mode == "reconciled_amended_schedule_b" && explicit_target && explicit_target != computed
          @readiness_blockers << "Amended Schedule B target total liability (#{currency(explicit_target)}) must equal " \
            "original Form 941 Line 12 (#{currency(original_line_12)}) plus Line 27 tax correction " \
            "(#{signed_currency(@total_tax_correction)}) = #{currency(computed)}."
        end
        computed
      else
        explicit_target
      end
    end

    # Strictly driven by depositor schedule, tax direction, discovery-based
    # filing timeliness, and FTD-penalty condition — NEVER payment timing.
    def determine_mode!(parsed)
      schedule = parsed[:depositor_schedule]
      if schedule.nil?
        @readiness_blockers << "Choose the federal depositor schedule (monthly or semiweekly) to determine Schedule B handling."
        return nil
      end

      if schedule == "monthly"
        if parsed[:has_assessed_ftd_penalty] || parsed[:ftd_penalty_caused_by_schedule_b_error] ||
            parsed[:prior_ftd_abatement_or_interest_free] || parsed[:schedule_b_contested_or_uncertain]
          @cpa_reasons << "Schedule B requires manual CPA review: monthly depositor has an assessed FTD penalty, " \
            "prior FTD abatement, or contested deposit schedule."
          return "manual_cpa_schedule_b"
        end
        return "not_applicable_monthly"
      end

      # Semiweekly depositor rules
      if parsed[:prior_ftd_abatement_or_interest_free]
        @cpa_reasons << "Schedule B requires manual CPA preparation: prior FTD penalty abatements or prior " \
          "interest-free assessments affect Amended Schedule B reconciliation."
        return "manual_cpa_schedule_b"
      end

      if parsed[:schedule_b_contested_or_uncertain]
        @cpa_reasons << "Schedule B requires manual CPA preparation: Schedule B penalty basis or daily liability " \
          "allocation is contested or uncertain."
        return "manual_cpa_schedule_b"
      end

      if @process_type == "underreported"
        unless @discovery_date_present
          @readiness_blockers << "Enter the error discovery date to determine whether this semiweekly underreported " \
            "Form 941-X is timely or requires a reconciled Amended Schedule B."
          if parsed[:has_assessed_ftd_penalty] && parsed[:ftd_penalty_caused_by_schedule_b_error]
            @cpa_reasons << "Schedule B requires manual CPA preparation: an assessed FTD penalty caused by an " \
              "incorrect, incomplete, or missing Schedule B requires manual CPA handling."
            return "manual_cpa_schedule_b"
          end
          return nil
        end

        if @timely_by_discovery_due_date == true
          if parsed[:has_assessed_ftd_penalty] && parsed[:ftd_penalty_caused_by_schedule_b_error]
            @cpa_reasons << "Schedule B requires manual CPA preparation: an assessed FTD penalty caused by an " \
              "incorrect, incomplete, or missing Schedule B requires a corrected Schedule B that excludes the " \
              "timely underreported tax increase."
            return "manual_cpa_schedule_b"
          end
          return "omitted_timely_increase"
        end

        # Late underreported increase (filed after discovery-based return due date)
        return "reconciled_amended_schedule_b"
      end

      # Overreported decrease (Adjustment or Claim)
      if parsed[:has_assessed_ftd_penalty]
        return "reconciled_amended_schedule_b"
      end

      "omitted_decrease_no_ftd_penalty"
    end

    def evaluate_reconciliation!(mode, quarter_total, resolved_target)
      return [ nil, nil ] unless mode == "reconciled_amended_schedule_b"

      if resolved_target.nil?
        @readiness_blockers << "Enter the original Form 941 Line 12 total tax or verified corrected Line 12 target " \
          "total liability to reconcile Amended Schedule B."
        return [ nil, false ]
      end

      if resolved_target.negative?
        @readiness_blockers << "Corrected Form 941 Line 12 target total liability (#{currency(resolved_target)}) " \
          "cannot be negative."
        return [ quarter_total - resolved_target, false ]
      end

      diff = (quarter_total - resolved_target).round(2, BigDecimal::ROUND_HALF_UP)
      reconciled = diff.zero?
      unless reconciled
        @readiness_blockers << "Amended Schedule B total (#{currency(quarter_total)}) must reconcile penny-for-penny " \
          "to the corrected Form 941 Line 12 target (#{currency(resolved_target)}); difference is #{signed_currency(diff)}."
      end
      [ diff, reconciled ]
    end

    def disposition_explanation_for(mode, parsed)
      case mode
      when "not_applicable_monthly"
        "Schedule B is not applicable: employer is a monthly schedule depositor with no assessed FTD penalty or " \
          "contested deposit schedule."
      when "omitted_timely_increase"
        if parsed[:has_assessed_ftd_penalty]
          "Amended Schedule B is omitted: semiweekly underreported tax increase filed on or before the discovery-based " \
            "due date; the noted FTD penalty was not caused by an incorrect, incomplete, or missing Schedule B."
        else
          "Amended Schedule B is omitted: semiweekly underreported tax increase filed on or before the discovery-based " \
            "return due date (regardless of payment date)."
        end
      when "omitted_decrease_no_ftd_penalty"
        "Amended Schedule B is omitted: semiweekly overreported tax decrease with no assessed FTD penalty."
      when "reconciled_amended_schedule_b"
        if @process_type == "underreported"
          "Amended Schedule B is required: semiweekly underreported tax increase filed after the discovery-based due " \
            "date; daily tax liabilities must reconcile penny-for-penny to corrected Form 941 Line 12."
        else
          "Amended Schedule B is required: semiweekly tax decrease with an assessed FTD penalty; daily tax liabilities " \
            "must reconcile penny-for-penny to the reduced statutory Form 941 Line 12 liability."
        end
      when "manual_cpa_schedule_b"
        @cpa_reasons.join(" ")
      else
        "Select the depositor schedule and applicable filing facts to determine Schedule B handling."
      end
    end

    def parse_non_negative_money(value, label)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

      amount = Calculator.money(value, strict: true)
      raise ArgumentError, "negative" if amount.negative?

      amount
    rescue ArgumentError, TypeError
      @errors << "#{label} #{Calculator::MONEY_FORMAT_MESSAGE}, and cannot be negative."
      nil
    end

    def currency(amount)
      ActiveSupport::NumberHelper.number_to_currency(amount)
    end

    def signed_currency(amount)
      return "$0.00" if amount.zero?

      amount.positive? ? "+#{currency(amount)}" : currency(amount)
    end
  end
end
