# frozen_string_literal: true

module Form941x
  # Validates Form 941-X Part 2 certifications (Adjustment Line 4, Claim Line 5,
  # and dedicated near-expiration protective Claim / Part 4 Line 43), Part 2
  # Line 3 CAWR W-2 / W-2c certification, and W-2c batch FICA alignment.
  class CertificationsValidator
    ADJUSTMENT_KEYS = %w[
      line_4a_repaid_or_reimbursed
      line_4b_employer_share_only
      line_4c_not_withheld
    ].freeze
    CLAIM_BOOL_KEYS = %w[
      line_5a_repaid_or_reimbursed
      line_5b_employee_consent_obtained
      line_5c_employer_share_only
      line_5d_not_withheld
      near_expiration_protective_claim
    ].freeze
    CLAIM_TEXT_KEYS = %w[line_43_protective_claim_explanation].freeze
    ALL_PART2_KEYS = (ADJUSTMENT_KEYS + CLAIM_BOOL_KEYS + CLAIM_TEXT_KEYS).freeze

    UNLINKED_CAWR_W2_STATUSES = %w[
      w2_not_yet_filed
      w2_already_accurate
      w2c_pending_preparation
      w2c_filed_outside_app
    ].freeze
    CAWR_W2_STATUSES = (%w[w2c_linked] + UNLINKED_CAWR_W2_STATUSES).freeze
    CAWR_NO_W2C_STATUSES = %w[w2_not_yet_filed w2_already_accurate].freeze
    CAWR_REQUIRES_W2C_STATUSES = %w[w2c_pending_preparation w2c_filed_outside_app].freeze
    CAWR_KEYS = %w[
      line_3_certified
      w2_status
      w2c_required
      explanation
      discrepancy_explanation
      reviewed_discrepancy_snapshot
    ].freeze
    DISCREPANCY_SNAPSHOT_ENTRY_KEYS = %w[form_941x_delta w2c_delta difference].freeze
    EXPLANATION_MAX_LENGTH = 2_000
    STRICT_TRUE_VALUES = [ true, "true", "1" ].freeze
    STRICT_FALSE_VALUES = [ false, "false", "0" ].freeze

    FICA_COMPARISON_LABELS = {
      "social_security_wages" => "Social security wages (Line 8 vs W-2c Box 3)",
      "social_security_tips" => "Social security tips (Line 11 vs W-2c Box 7)",
      "medicare_wages_tips" => "Medicare wages and tips (Line 12 vs W-2c Box 5)",
      "social_security_tax_withheld" => "Employee social security tax (Lines 8 & 11 vs W-2c Box 4)",
      "medicare_tax_withheld" => "Employee Medicare & Additional Medicare tax (Lines 12 & 13 vs W-2c Box 6)"
    }.freeze

    Result = Struct.new(
      :part2_certifications, :cawr_w2_certification, :cawr_comparison,
      :includes_employee_share, :within_protective_claim_window,
      :errors, :readiness_blockers, :warnings,
      keyword_init: true
    ) do
      def valid?
        errors.empty?
      end
    end

    def self.discrepancy_snapshot_for(comparison)
      return {} unless comparison && comparison[:discrepancies].present?

      comparison[:discrepancies].sort_by { |entry| entry[:field].to_s }.each_with_object({}) do |entry, acc|
        acc[entry[:field].to_s] = {
          "form_941x_delta" => Calculator.format_money(Calculator.money(entry[:form_941x_delta])),
          "w2c_delta" => Calculator.format_money(Calculator.money(entry[:w2c_delta])),
          "difference" => Calculator.format_money(Calculator.money(entry[:difference]))
        }
      end
    end

    def self.for(correction, result:, statute:, linked_w2c_batch: :lookup, w2_already_filed_in_app: :lookup,
      today: PayrollBusinessClock.today)
      batch = if linked_w2c_batch == :lookup
        if correction.linked_w2c_batch_id.present?
          W2cCorrectionBatch.includes(:items).find_by(id: correction.linked_w2c_batch_id, company_id: correction.company_id)
        end
      else
        linked_w2c_batch
      end

      w2_filed = if w2_already_filed_in_app == :lookup
        PayrollFilingRecord.originals
          .where(company_id: correction.company_id, filing_type: "w2_gu_w3_ss", tax_year: correction.tax_year)
          .where.not(status: "rejected")
          .exists?
      else
        w2_already_filed_in_app == true
      end

      new(
        tax_year: correction.tax_year,
        process_type: correction.process_type,
        line_values: result ? result.lines : correction.line_values.to_h.slice(*Calculator::LINE_KEYS),
        claim_bar_errors: result ? result.claim_bar_errors : [],
        statute: statute,
        part2_certifications: correction.part2_certifications,
        cawr_w2_certification: correction.cawr_w2_certification,
        linked_w2c_batch_id: correction.linked_w2c_batch_id,
        linked_w2c_batch: batch,
        w2_already_filed_in_app: w2_filed,
        today: today
      )
    end

    def initialize(tax_year:, process_type:, line_values:, claim_bar_errors:, statute:,
      part2_certifications:, cawr_w2_certification:, linked_w2c_batch_id: nil,
      linked_w2c_batch: nil, w2_already_filed_in_app: false, today: PayrollBusinessClock.today)
      @tax_year = tax_year.to_i
      @process_type = process_type.to_s
      @line_values = (line_values || {}).to_h.stringify_keys.slice(*Calculator::LINE_KEYS)
      @claim_bar_errors = Array(claim_bar_errors)
      @statute = statute
      @raw_part2 = part2_certifications
      @raw_cawr = cawr_w2_certification
      @linked_w2c_batch_id = linked_w2c_batch_id
      @linked_w2c_batch = linked_w2c_batch
      @w2_already_filed_in_app = w2_already_filed_in_app == true
      @today = today || PayrollBusinessClock.today
    end

    def call
      @errors = []
      @readiness_blockers = []
      @warnings = []

      part2 = parse_part2!
      cawr = parse_cawr!
      employee_share = includes_employee_share?
      actually_withheld = includes_actually_withheld_overreporting?
      protective_window = within_protective_claim_window?

      validate_part2!(
        part2,
        employee_share: employee_share,
        actually_withheld: actually_withheld,
        protective_window: protective_window
      )
      comparison = validate_cawr!(cawr)

      Result.new(
        part2_certifications: part2,
        cawr_w2_certification: cawr,
        cawr_comparison: comparison,
        includes_employee_share: employee_share,
        within_protective_claim_window: protective_window,
        errors: @errors.uniq,
        readiness_blockers: @readiness_blockers.uniq,
        warnings: @warnings.uniq
      )
    end

    private

    def parse_strict_boolean(raw, label, allow_blank: true)
      if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
        return nil if allow_blank

        @errors << "#{label} must be true or false."
        return nil
      end

      candidate = raw.is_a?(String) ? raw.strip.downcase : raw
      return true if STRICT_TRUE_VALUES.include?(candidate)
      return false if STRICT_FALSE_VALUES.include?(candidate)

      @errors << "#{label} must be true or false."
      nil
    end

    def parse_part2!
      return {} if @raw_part2.nil? || (@raw_part2.respond_to?(:empty?) && @raw_part2.empty?)

      hash = @raw_part2.respond_to?(:to_unsafe_h) ? @raw_part2.to_unsafe_h : @raw_part2
      unless hash.is_a?(Hash)
        @errors << "Part 2 certifications must be an object."
        return {}
      end

      stringified = hash.stringify_keys
      unknown = stringified.keys - ALL_PART2_KEYS
      @errors << "Part 2 certifications contain unsupported fields: #{unknown.sort.join(', ')}." if unknown.any?

      normalized = {}
      (ADJUSTMENT_KEYS + CLAIM_BOOL_KEYS).each do |key|
        next unless stringified.key?(key)

        parsed = parse_strict_boolean(stringified[key], "Part 2 #{key}")
        normalized[key] = true if parsed == true
      end
      CLAIM_TEXT_KEYS.each do |key|
        next unless stringified.key?(key)

        text = stringified[key].to_s.strip.presence
        if text && text.length > EXPLANATION_MAX_LENGTH
          @errors << "Line 43 protective Claim explanation is too long (maximum #{EXPLANATION_MAX_LENGTH} characters)."
        end
        normalized[key] = text if text
      end
      if @process_type == "overreported_claim" && normalized["near_expiration_protective_claim"] != true
        normalized.delete("line_43_protective_claim_explanation")
      end
      normalized
    end

    def parse_cawr!
      return {} if @raw_cawr.nil? || (@raw_cawr.respond_to?(:empty?) && @raw_cawr.empty?)

      hash = @raw_cawr.respond_to?(:to_unsafe_h) ? @raw_cawr.to_unsafe_h : @raw_cawr
      unless hash.is_a?(Hash)
        @errors << "Part 2 Line 3 CAWR certification must be an object."
        return {}
      end

      stringified = hash.stringify_keys
      unknown = stringified.keys - CAWR_KEYS
      @errors << "Part 2 Line 3 CAWR certification contains unsupported fields: #{unknown.sort.join(', ')}." if unknown.any?

      normalized = {}
      if stringified.key?("line_3_certified")
        parsed = parse_strict_boolean(stringified["line_3_certified"], "Part 2 Line 3 line_3_certified")
        normalized["line_3_certified"] = (parsed == true) unless parsed.nil?
      end
      if stringified.key?("w2_status")
        status = stringified["w2_status"].to_s.strip.presence
        if status && !CAWR_W2_STATUSES.include?(status)
          @errors << "Choose a valid Part 2 Line 3 W-2 / W-2c status."
        elsif status
          normalized["w2_status"] = status
        end
      end
      if stringified.key?("w2c_required")
        parsed_req = parse_strict_boolean(stringified["w2c_required"], "Part 2 Line 3 w2c_required")
        normalized["w2c_required"] = parsed_req unless parsed_req.nil?
      end
      %w[explanation discrepancy_explanation].each do |key|
        next unless stringified.key?(key)

        text = stringified[key].to_s.strip.presence
        if text && text.length > EXPLANATION_MAX_LENGTH
          @errors << "Part 2 Line 3 #{key.humanize(capitalize: false)} is too long (maximum #{EXPLANATION_MAX_LENGTH} characters)."
        end
        normalized[key] = text if text
      end
      if stringified.key?("reviewed_discrepancy_snapshot")
        snapshot = parse_discrepancy_snapshot!(stringified["reviewed_discrepancy_snapshot"])
        normalized["reviewed_discrepancy_snapshot"] = snapshot if snapshot.present?
      end
      if @linked_w2c_batch_id.blank? || normalized["discrepancy_explanation"].blank?
        normalized.delete("reviewed_discrepancy_snapshot")
      end
      normalized
    end

    def parse_discrepancy_snapshot!(raw)
      return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)

      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      unless hash.is_a?(Hash)
        @errors << "Part 2 Line 3 reviewed discrepancy snapshot must be an object."
        return nil
      end

      stringified = hash.stringify_keys
      unknown_fields = stringified.keys - FICA_COMPARISON_LABELS.keys
      if unknown_fields.any?
        @errors << "Part 2 Line 3 reviewed discrepancy snapshot contains unsupported fields: #{unknown_fields.sort.join(', ')}."
        return nil
      end

      stringified.keys.sort.each_with_object({}) do |field, acc|
        entry = stringified[field]
        entry_hash = entry.respond_to?(:to_unsafe_h) ? entry.to_unsafe_h : entry
        unless entry_hash.is_a?(Hash)
          @errors << "Part 2 Line 3 reviewed discrepancy snapshot entry for #{field} must be an object."
          next
        end
        entry_str = entry_hash.stringify_keys
        unknown_keys = entry_str.keys - DISCREPANCY_SNAPSHOT_ENTRY_KEYS
        if unknown_keys.any? || (DISCREPANCY_SNAPSHOT_ENTRY_KEYS - entry_str.keys).any?
          @errors << "Part 2 Line 3 reviewed discrepancy snapshot entry for #{field} must include form_941x_delta, w2c_delta, and difference."
          next
        end

        acc[field] = DISCREPANCY_SNAPSHOT_ENTRY_KEYS.each_with_object({}) do |key, entry_acc|
          amount = Calculator.money(entry_str[key], strict: true)
          entry_acc[key] = Calculator.format_money(amount)
        rescue ArgumentError, TypeError
          @errors << "Part 2 Line 3 reviewed discrepancy snapshot #{field}.#{key} #{Calculator::MONEY_FORMAT_MESSAGE}."
        end
      end
    end

    def validate_part2!(part2, employee_share:, actually_withheld:, protective_window:)
      has_line4 = ADJUSTMENT_KEYS.any? { |key| part2[key] == true }
      has_line5 = CLAIM_BOOL_KEYS.any? { |key| part2[key] == true } || part2["line_43_protective_claim_explanation"].present?

      case @process_type
      when "underreported"
        if has_line4 || has_line5
          @errors << "Part 2 Lines 4–5 overreporting certifications do not apply to an underreported Form 941-X."
        end
      when "overreported_adjustment"
        if has_line5
          @errors << "Part 2 Line 5 Claim certifications do not apply to an overreported Adjustment; use Line 4 certifications."
        end

        line_4a = part2["line_4a_repaid_or_reimbursed"] == true
        line_4b = part2["line_4b_employer_share_only"] == true
        line_4c = part2["line_4c_not_withheld"] == true

        unless line_4a || line_4b || line_4c
          @readiness_blockers << "Complete Part 2 Line 4 certification (Line 4a repaid or reimbursed employees, Line 4b " \
            "employer share only, or Line 4c tax not withheld from employees) before review."
          return
        end

        if line_4b && employee_share
          @readiness_blockers << "Part 2 Line 4b (employer share only) cannot be selected when this overreported " \
            "Adjustment includes the employee tax share. Certify Line 4a (repaid or reimbursed employees) or restrict " \
            "affected lines to employer share only."
        end

        if line_4c && actually_withheld
          @readiness_blockers << "Part 2 Line 4c (overreported tax not withheld from employees) cannot be selected " \
            "when any overreported line was marked actually withheld from employees. Certify Line 4a (repaid or " \
            "reimbursed employees) or correct the withholding error kind."
        end

        if employee_share && !line_4a && !(line_4c && !actually_withheld)
          @readiness_blockers << "This overreported Adjustment includes the employee tax share; certify Part 2 " \
            "Line 4a (repaid or reimbursed employees) — employee written consent applies only to a Claim — or restrict " \
            "affected lines to employer share only."
        end
      when "overreported_claim"
        if has_line4
          @errors << "Part 2 Line 4 Adjustment certifications do not apply to an overreported Claim; use Line 5 certifications."
        end

        line_5a = part2["line_5a_repaid_or_reimbursed"] == true
        line_5b = part2["line_5b_employee_consent_obtained"] == true
        line_5c = part2["line_5c_employer_share_only"] == true
        line_5d = part2["line_5d_not_withheld"] == true
        protective = part2["near_expiration_protective_claim"] == true

        if protective && @claim_bar_errors.any?
          @errors << "Near-expiration protective Claim cannot be used for taxes barred from the Claim process (Part 1 Line 2)."
        end

        unless line_5a || line_5b || line_5c || line_5d || protective
          @readiness_blockers << "Complete Part 2 Line 5 certification (Line 5a repaid/reimbursed, Line 5b written " \
            "employee consent, Line 5c employer share only, Line 5d tax not withheld, or near-expiration protective " \
            "Claim) before review."
          return
        end

        if line_5c && employee_share
          @readiness_blockers << "Part 2 Line 5c (employer share only) cannot be selected when this overreported Claim " \
            "includes the employee tax share. Certify Line 5a (repaid/reimbursed), Line 5b (written employee consent), " \
            "or a near-expiration protective Claim, or restrict affected lines to employer share only."
        end

        if line_5d && actually_withheld
          @readiness_blockers << "Part 2 Line 5d (overreported tax not withheld from employees) cannot be selected " \
            "when any overreported line was marked actually withheld from employees."
        end

        if employee_share && !line_5a && !line_5b && !protective && !(line_5d && !actually_withheld)
          @readiness_blockers << "This overreported Claim includes the employee tax share; certify Part 2 Line 5a " \
            "(repaid/reimbursed), Line 5b (written employee consent), or a near-expiration protective Claim, or restrict " \
            "affected lines to employer share only."
        end

        if protective
          unless protective_window
            @readiness_blockers << "Near-expiration protective Claim (pending employee consent or repayment) is only " \
              "permitted within 90 days of controlling refund statute expiration while the refund statute is still open."
          end
          if part2["line_43_protective_claim_explanation"].blank?
            @readiness_blockers << "Near-expiration protective Claim requires a Part 4 / Line 43 explanation detailing " \
              "why employee consent or repayment is still pending."
          end
        end
      end
    end

    def validate_cawr!(cawr)
      comparison = nil

      if @linked_w2c_batch_id.present?
        if cawr["w2c_required"] == false
          @errors << "A linked W-2c batch cannot be combined with w2c_required set to false."
        end
        if cawr["w2_status"].present? && cawr["w2_status"] != "w2c_linked"
          @errors << "A linked W-2c batch requires Part 2 Line 3 W-2 status to be w2c_linked (cannot use #{cawr['w2_status']})."
        end
        if cawr["w2c_required"] != false && (cawr["w2_status"].blank? || cawr["w2_status"] == "w2c_linked")
          cawr["w2c_required"] = true
          cawr["w2_status"] = "w2c_linked"
        end

        if @linked_w2c_batch.nil?
          @readiness_blockers << "The linked W-2c correction batch is no longer available. Link an active W-2c batch " \
            "or update Part 2 Line 3 CAWR certification."
        elsif @linked_w2c_batch.status == "voided"
          @readiness_blockers << "The linked W-2c batch (#{@linked_w2c_batch.display_name}) was voided. Link an active " \
            "W-2c batch or update Part 2 Line 3 CAWR certification."
        elsif @linked_w2c_batch.tax_year != @tax_year
          @readiness_blockers << "The linked W-2c batch (#{@linked_w2c_batch.display_name}) does not match tax year #{@tax_year}."
        elsif !@linked_w2c_batch.targets?("ssa")
          @readiness_blockers << "The linked W-2c batch (#{@linked_w2c_batch.display_name}) must target Social Security " \
            "Administration (SSA) for Form 941-X CAWR reconciliation."
        else
          comparison = compare_with_w2c_batch(@linked_w2c_batch)
          if !comparison[:aligned]
            summary = comparison[:discrepancies].map do |entry|
              "#{entry[:label]}: 941-X #{entry[:form_941x_delta]} vs W-2c #{entry[:w2c_delta]}"
            end.join("; ")
            @warnings << "Linked W-2c batch (#{@linked_w2c_batch.display_name}) FICA changes differ from this Form 941-X: #{summary}."
            live_snapshot = comparison[:discrepancy_snapshot]
            if cawr["discrepancy_explanation"].blank?
              @readiness_blockers << "Linked W-2c batch (#{@linked_w2c_batch.display_name}) FICA changes differ from " \
                "this Form 941-X (#{summary}). Reconcile the amounts or enter a reviewed discrepancy explanation " \
                "(for example, multi-quarter W-2c aggregation) before review."
            elsif cawr["reviewed_discrepancy_snapshot"] != live_snapshot
              @readiness_blockers << "Linked W-2c batch (#{@linked_w2c_batch.display_name}) FICA discrepancies " \
                "(#{summary}) changed after the discrepancy explanation was recorded. Review the updated FICA " \
                "differences and re-confirm the discrepancy explanation before review."
            end
          end
        end
      else
        status = cawr["w2_status"]
        required = cawr["w2c_required"]

        if status.blank?
          @readiness_blockers << "Choose a Part 2 Line 3 W-2 / W-2c status when no W-2c batch is linked."
        elsif status == "w2c_linked"
          @errors << "Part 2 Line 3 status w2c_linked requires a linked W-2c correction batch."
        elsif CAWR_REQUIRES_W2C_STATUSES.include?(status) && required == false
          @errors << "Part 2 Line 3 status #{status} requires w2c_required to be true."
        elsif CAWR_NO_W2C_STATUSES.include?(status) && required == true
          @errors << "Part 2 Line 3 status #{status} cannot be combined with w2c_required set to true."
        end

        if required.nil?
          @readiness_blockers << "Specify whether Forms W-2c are required (Part 2 Line 3 CAWR certification) when no " \
            "W-2c batch is linked."
        end
        if status == "w2_not_yet_filed" && @tax_year < @today.year
          @readiness_blockers << "Forms W-2 for prior tax year #{@tax_year} were already required to be filed; update " \
            "Part 2 Line 3 CAWR certification instead of selecting Forms W-2 not yet filed."
        elsif status == "w2_not_yet_filed" && @w2_already_filed_in_app
          @readiness_blockers << "Forms W-2 for #{@tax_year} were already filed in this app; update Part 2 Line 3 CAWR " \
            "certification to indicate whether Forms W-2c are required or already-filed W-2s accurately reported wages and taxes."
        end
        if cawr["explanation"].blank?
          @readiness_blockers << "Enter a reviewed Part 2 Line 3 CAWR explanation when no W-2c batch is linked (for " \
            "example, W-2s not yet filed for the current year, or already-filed W-2s accurately reported wages and taxes)."
        end
      end

      unless cawr["line_3_certified"] == true
        @readiness_blockers << "Certify Part 2 Line 3 (CAWR Forms W-2 / W-2c statement) before review."
      end

      comparison
    end

    def compare_with_w2c_batch(batch)
      w3c = W2c::W3cTotals.call(batch.items.to_a)
      expected = form_941x_fica_deltas
      boxes = w3c.fetch(:boxes)

      discrepancies = FICA_COMPARISON_LABELS.filter_map do |field, label|
        f941x_val = expected.fetch(field)
        w2c_val = BigDecimal(boxes.dig(field, :difference).to_s.presence || "0")
        diff = (f941x_val - w2c_val).round(2, BigDecimal::ROUND_HALF_UP)
        next if diff.zero?

        {
          field: field,
          label: label,
          form_941x_delta: Calculator.format_money(f941x_val),
          w2c_delta: Calculator.format_money(w2c_val),
          difference: Calculator.format_money(diff)
        }
      end

      result = {
        linked_batch: {
          id: batch.id,
          display_name: batch.display_name,
          tax_year: batch.tax_year,
          sequence_number: batch.sequence_number,
          status: batch.status,
          employee_count: w3c[:employee_count]
        },
        form_941x_fica_deltas: expected.transform_values { |val| Calculator.format_money(val) },
        w2c_fica_deltas: FICA_COMPARISON_LABELS.keys.index_with { |field| boxes.dig(field, :difference) || "0.00" },
        aligned: discrepancies.empty?,
        discrepancies: discrepancies
      }
      result[:discrepancy_snapshot] = self.class.discrepancy_snapshot_for(result)
      result
    end

    def form_941x_fica_deltas
      ss_wages_line = @line_values["line_8_ss_wages"].to_h
      ss_tips_line = @line_values["line_11_ss_tips"].to_h
      med_line = @line_values["line_12_medicare_wages_tips"].to_h
      add_med_line = @line_values["line_13_additional_medicare_wages"].to_h

      ss_wages_diff = money(ss_wages_line["difference"])
      ss_tips_diff = money(ss_tips_line["difference"])
      med_wages_diff = money(med_line["difference"])
      ss_rate = employee_ss_rate
      med_rate = employee_medicare_rate

      emp_ss_tax = (
        employee_share_wage_delta(ss_wages_line) * ss_rate +
        employee_share_wage_delta(ss_tips_line) * ss_rate
      ).round(2, BigDecimal::ROUND_HALF_UP)

      add_med_tax = if add_med_line["additional_medicare_wage_only"] == true
        BigDecimal("0")
      else
        money(add_med_line["tax_correction"])
      end

      emp_med_tax = (
        (employee_share_wage_delta(med_line) * med_rate).round(2, BigDecimal::ROUND_HALF_UP) +
        add_med_tax
      ).round(2, BigDecimal::ROUND_HALF_UP)

      {
        "social_security_wages" => ss_wages_diff,
        "social_security_tips" => ss_tips_diff,
        "medicare_wages_tips" => med_wages_diff,
        "social_security_tax_withheld" => emp_ss_tax,
        "medicare_tax_withheld" => emp_med_tax
      }
    end

    def employee_ss_rate
      annual = AnnualTaxConfig.for_year(@tax_year)
      return BigDecimal(annual.ss_rate.to_s) if annual&.ss_rate.present?

      BigDecimal(Calculator::LINE_DEFINITIONS.fetch("line_8_ss_wages")[:share_rate])
    end

    def employee_medicare_rate
      annual = AnnualTaxConfig.for_year(@tax_year)
      return BigDecimal(annual.medicare_rate.to_s) if annual&.medicare_rate.present?

      BigDecimal(Calculator::LINE_DEFINITIONS.fetch("line_12_medicare_wages_tips")[:share_rate])
    end

    def employee_share_wage_delta(line)
      diff = money(line["difference"])
      return BigDecimal("0") if diff.zero?

      case line["share_split"].to_s.presence || "both_shares"
      when "employer_only" then BigDecimal("0")
      when "mixed" then money(line["employee_share_wage_delta"])
      else diff
      end
    end

    def includes_employee_share?
      @line_values.any? do |key, line_hash|
        line = line_hash.to_h
        case key
        when "line_8_ss_wages", "line_11_ss_tips", "line_12_medicare_wages_tips"
          diff = money(line["difference"])
          next false unless diff.negative?

          employee_share_wage_delta(line).nonzero?
        when "line_7_fit_withheld", "line_13_additional_medicare_wages"
          tax = money(line["tax_correction"])
          tax.negative? && line["withholding_error_kind"] != "administrative_error"
        else
          false
        end
      end
    end

    def includes_actually_withheld_overreporting?
      Calculator::WITHHOLDING_LINE_KEYS.any? do |key|
        line = @line_values[key].to_h
        tax = money(line["tax_correction"])
        tax.negative? && line["withholding_error_kind"] != "administrative_error"
      end
    end

    def within_protective_claim_window?
      return false unless @statute&.remaining_refund_days
      return false if @statute.respond_to?(:refund_statute_expired) && @statute.refund_statute_expired

      @statute.remaining_refund_days >= 0 && @statute.remaining_refund_days <= StatuteEngine::ADJUSTMENT_WINDOW_DAYS
    end

    def money(raw)
      Calculator.money(raw)
    end
  end
end
