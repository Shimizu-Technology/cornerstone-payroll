# frozen_string_literal: true

module Form941x
  # Guam-adjusted Form 941-X line math (Column 1 corrected, Column 2
  # previously reported, Column 3 difference, Column 4 tax correction).
  #
  # Money is BigDecimal rounded half-up to cents. Lines 6-7 (U.S. income tax
  # withholding) are skipped for Guam employers unless the form explicitly
  # opts in; Guam wage withholding belongs on the Guam W-1 / Form 500 track.
  #
  # The calculator is pure: it never reads the database. Errors block saving,
  # readiness blockers block review and ready-to-file, and CPA review reasons
  # route the form to manual handling. Tax years outside the built-in FICA
  # rate and wage-base table always route to manual CPA review.
  class Calculator
    SHARE_SPLITS = %w[both_shares employer_only mixed].freeze
    WITHHOLDING_ERROR_KINDS = %w[actually_withheld administrative_error].freeze
    # IRS Form 941-X instructions: Lines 9-10 cover qualified sick and family
    # leave taken after March 31, 2020, so Q2 2020 is the first eligible
    # quarter; the credits ended after 2023.
    LEAVE_LINES_FIRST_TAX_YEAR = 2020
    LEAVE_LINES_FIRST_QUARTER = 2
    LEAVE_LINES_LAST_TAX_YEAR = 2023
    # decimal(14,2) columns hold at most 999,999,999,999.99.
    MAX_MONEY = BigDecimal("999999999999.99")
    MONEY_PATTERN = /\A-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\z/
    MONEY_FORMAT_MESSAGE = "must be a dollar amount such as 1,000.00 or 1000.00, up to 999,999,999,999.99"

    LINE_DEFINITIONS = {
      "line_6_fit_wages" => { number: 6, label: "Wages, tips, and other compensation (U.S. income tax)", kind: :fit_wages },
      "line_7_fit_withheld" => { number: 7, label: "U.S. federal income tax withheld", kind: :fit_withheld },
      "line_8_ss_wages" => { number: 8, label: "Taxable social security wages", kind: :fica, rate: "0.124", share_rate: "0.062" },
      "line_9_qualified_sick_leave" => { number: 9, label: "Qualified sick leave wages", kind: :leave, rate: "0.062" },
      "line_10_qualified_family_leave" => { number: 10, label: "Qualified family leave wages", kind: :leave, rate: "0.062" },
      "line_11_ss_tips" => { number: 11, label: "Taxable social security tips", kind: :fica, rate: "0.124", share_rate: "0.062" },
      "line_12_medicare_wages_tips" => { number: 12, label: "Taxable Medicare wages and tips", kind: :fica, rate: "0.029", share_rate: "0.0145" },
      "line_13_additional_medicare_wages" => { number: 13, label: "Wages and tips subject to Additional Medicare Tax", kind: :additional_medicare, rate: "0.009" }
    }.freeze
    LINE_KEYS = LINE_DEFINITIONS.keys.freeze
    FIT_LINE_KEYS = %w[line_6_fit_wages line_7_fit_withheld].freeze
    WITHHOLDING_LINE_KEYS = %w[line_7_fit_withheld line_13_additional_medicare_wages].freeze
    GUAM_W1_GUIDANCE = "Guam employers skip Form 941-X Lines 6-7 unless employees are subject to U.S. federal income tax " \
      "withholding. Correct Guam territorial income tax withholding on the Guam W-1 / Form 500 track instead."
    MIXED_ERRORS_GUIDANCE = "Mixed underreported and overreported errors must be split into a paired Adjustment and Claim " \
      "correction group."
    FORM_941SS_FIT_MESSAGE = "Form 941-X Lines 6-7 do not apply to a Form 941-SS original. Turn off U.S. income tax " \
      "withholding for this correction."
    MIXED_SHARE_GUIDANCE = "IRS Form 941-X instructions: for an overreported decrease, the employer share covers the " \
      "entire decrease, and the employee share covers only the part repaid to employees or that they consented to " \
      "have refunded or credited."
    MIXED_RECOVERY_REASON = "Paid recovery versus unpaid abatement is mixed or uncertain; route to manual CPA review"

    Result = Struct.new(:lines, :totals, :errors, :readiness_blockers, :warnings, :cpa_review_reasons, :claim_bar_errors,
      :mixed_errors_detected, keyword_init: true) do
      def valid?
        errors.empty?
      end

      def total_tax_correction
        totals.fetch("line_23_total_tax_correction")
      end

      def line_values
        lines.merge("totals" => totals.transform_values { |value| Calculator.format_money(value) })
      end
    end

    # Staff-entered strings must use valid comma grouping and at most two
    # decimals; numbers from payroll totals are rounded half-up to cents.
    # strict: staff-entered numbers must already be whole cents within
    # decimal(14,2), checked before any rounding.
    def self.money(value, strict: false)
      return BigDecimal("0") if value.nil? || (value.is_a?(String) && value.strip.empty?)

      decimal = case value
      when BigDecimal then value
      when Integer then BigDecimal(value)
      when Float then BigDecimal(value.to_s)
      when String
        text = value.strip
        raise ArgumentError, "invalid money format" unless text.match?(MONEY_PATTERN)

        BigDecimal(text.delete(","))
      else
        raise ArgumentError, "invalid money value"
      end
      raise ArgumentError, "not finite" unless decimal.finite?
      if strict
        raise ArgumentError, "more than two decimal places" unless decimal == decimal.round(2)
        raise ArgumentError, "out of range" if decimal.abs > MAX_MONEY
      end

      rounded = decimal.round(2, BigDecimal::ROUND_HALF_UP)
      raise ArgumentError, "out of range" if rounded.abs > MAX_MONEY

      rounded
    end

    # Before the Lines 6-7 opt-in, all-zero U.S. income tax lines are empty
    # placeholders, so they are dropped rather than frozen as $0.00.
    def self.without_fit_placeholders(lines, includes_us_fit_withholding)
      return lines if includes_us_fit_withholding

      lines.reject do |key, line|
        values = line.respond_to?(:to_h) ? line.to_h.stringify_keys : {}
        FIT_LINE_KEYS.include?(key.to_s) && %w[corrected previously_reported].all? { |column| zero_or_blank?(values[column]) }
      end
    end

    def self.zero_or_blank?(value)
      money(value, strict: true).zero?
    rescue ArgumentError, TypeError
      false
    end

    # A $0.00 Adjustment recovers nothing, so no recovery kind applies.
    def self.recovery_not_applicable?(process_type, line_27_total)
      process_type.to_s == "overreported_adjustment" && line_27_total.zero?
    end

    # Formats from integer cents so large amounts never pass through a Float.
    def self.format_money(value)
      decimal = value.is_a?(BigDecimal) ? value : BigDecimal(value.to_s)
      cents = (decimal.round(2, BigDecimal::ROUND_HALF_UP) * 100).to_i
      "#{'-' if cents.negative?}#{cents.abs / 100}.#{format('%02d', cents.abs % 100)}"
    end

    def initialize(tax_year:, process_type:, line_values:, includes_us_fit_withholding: false, irc_3509_applicable: false,
      overreporting_recovery_kind: nil, unpaid_assessment_reference: nil, original_form_variant: nil, quarter: nil,
      today: PayrollBusinessClock.today)
      @tax_year = tax_year.to_i
      @quarter = quarter&.to_i
      @process_type = process_type.to_s
      @includes_us_fit_withholding = ActiveModel::Type::Boolean.new.cast(includes_us_fit_withholding) == true
      @raw_lines = self.class.without_fit_placeholders((line_values || {}).to_h.stringify_keys.slice(*LINE_KEYS),
        @includes_us_fit_withholding)
      @form_941ss = original_form_variant.to_s == "941_ss"
      @irc_3509_applicable = ActiveModel::Type::Boolean.new.cast(irc_3509_applicable) == true
      @overreporting_recovery_kind = overreporting_recovery_kind.presence
      @unpaid_assessment_reference = unpaid_assessment_reference.to_s.strip.presence
      @today = today
    end

    def call
      @errors = []
      @readiness_blockers = []
      @warnings = []
      @cpa_review_reasons = []
      @mixed_errors_detected = false

      lines = LINE_KEYS.each_with_object({}) do |key, acc|
        next unless @raw_lines.key?(key)

        computed = compute_line(key, @raw_lines[key].to_h.stringify_keys)
        acc[key] = computed if computed
      end

      totals = compute_totals(lines)
      validate_form!(lines, totals)

      Result.new(
        lines: lines.transform_values { |line| serialize_line(line) },
        totals: totals,
        errors: @errors.uniq,
        readiness_blockers: @readiness_blockers.uniq,
        warnings: @warnings.uniq,
        cpa_review_reasons: @cpa_review_reasons.uniq,
        claim_bar_errors: claim_bar_errors(lines),
        mixed_errors_detected: @mixed_errors_detected
      )
    end

    private

    def prior_year?
      @tax_year < @today.year
    end

    def compute_line(key, input)
      definition = LINE_DEFINITIONS.fetch(key)
      # A blank Column 2 is not a $0.00 filed amount: staff enter 0.00 when
      # the filed return left the line blank, so nothing freezes by default.
      if input["previously_reported"].nil? || input["previously_reported"].to_s.strip.empty?
        @errors << "Line #{definition[:number]}: enter Column 2 (Previously reported) from the filed return. " \
          "Enter 0.00 if the filed return left this line blank."
        return nil
      end

      # Column 1 is never defaulted either: a cleared suggestion must not
      # save as a full reduction to $0.00.
      if input["corrected"].nil? || input["corrected"].to_s.strip.empty?
        @errors << "Line #{definition[:number]}: enter Column 1 (Corrected). Enter 0.00 if the corrected amount is zero."
        return nil
      end

      corrected = parse_money(input["corrected"], key, "Column 1")
      previously_reported = parse_money(input["previously_reported"], key, "Column 2")
      return nil if corrected.nil? || previously_reported.nil?

      if corrected.negative? || previously_reported.negative?
        @errors << "Line #{definition[:number]}: amounts cannot be negative"
        return nil
      end

      difference = corrected - previously_reported
      line = {
        key: key,
        definition: definition,
        corrected: corrected,
        previously_reported: previously_reported,
        difference: difference,
        tax_correction: BigDecimal("0")
      }

      case definition[:kind]
      when :fit_wages then compute_fit_wages(line)
      when :fit_withheld then compute_fit_withheld(line, input)
      when :fica then compute_fica(line, input)
      when :leave then compute_leave(line)
      when :additional_medicare then compute_additional_medicare(line, input)
      end
      line
    end

    def compute_fit_wages(line)
      require_fit_opt_in!(line)
    end

    def compute_fit_withheld(line, input)
      require_fit_opt_in!(line)
      line[:withholding_error_kind] = withholding_error_kind(line, input)
      line[:tax_correction] = line[:difference]
    end

    # IRS Form 941-X instructions: Lines 6-7 are excluded for Form 941-SS.
    def require_fit_opt_in!(line)
      blank = line[:corrected].zero? && line[:previously_reported].zero?
      if @form_941ss
        @errors << "Line #{line[:definition][:number]}: #{FORM_941SS_FIT_MESSAGE}" unless blank
        return
      end
      return if @includes_us_fit_withholding || blank

      @errors << "Line #{line[:definition][:number]}: U.S. income tax withholding lines must stay blank unless you opt in. #{GUAM_W1_GUIDANCE}"
    end

    def compute_fica(line, input)
      definition = line[:definition]
      split = input["share_split"].to_s.presence || "both_shares"
      unless SHARE_SPLITS.include?(split)
        @errors << "Line #{definition[:number]}: choose Both shares, Employer only, or Mixed"
        return
      end

      # IRS Form 941-X instructions: an underreported wage increase corrects
      # both shares; one-share corrections apply only to overreported
      # decreases. IRC 3509 rates go to manual CPA review instead.
      if split != "both_shares" && line[:difference].positive? && !@irc_3509_applicable
        rate_percent = (BigDecimal(definition[:rate]) * 100).to_s("F")
        @errors << "Line #{definition[:number]}: Employer only and Mixed apply only to overreported decreases. An " \
          "underreported increase corrects both shares (#{rate_percent}%); choose Both shares."
        return
      end

      line[:share_split] = split
      share_rate = BigDecimal(definition[:share_rate])
      line[:tax_correction] = case split
      when "both_shares" then round_money(line[:difference] * BigDecimal(definition[:rate]))
      when "employer_only" then round_money(line[:difference] * share_rate)
      when "mixed" then mixed_tax(line, input, share_rate)
      end
    end

    def mixed_tax(line, input, share_rate)
      number = line[:definition][:number]
      employee = parse_money(input["employee_share_wage_delta"], line[:key], "employee share")
      employer = parse_money(input["employer_share_wage_delta"], line[:key], "employer share")
      return BigDecimal("0") if employee.nil? || employer.nil?

      if input["employee_share_wage_delta"].to_s.strip.empty? || input["employer_share_wage_delta"].to_s.strip.empty?
        @errors << "Line #{number}: Mixed share split needs both the employee-share and employer-share amounts"
        return BigDecimal("0")
      end

      difference = line[:difference]
      if difference.zero?
        @errors << "Line #{number}: the share amounts must be 0.00 when Column 3 is 0.00" unless employee.zero? && employer.zero?
      else
        column3 = self.class.format_money(difference)
        if employer != difference
          @errors << "Line #{number}: the employer-share amount must equal the full Column 3 difference (#{column3}). " \
            "#{MIXED_SHARE_GUIDANCE}"
        end
        if employee.nonzero? && (employee.positive? != difference.positive? || employee.abs > difference.abs)
          @errors << "Line #{number}: the employee-share amount must be between #{column3} and 0.00. #{MIXED_SHARE_GUIDANCE}"
        end
      end

      line[:employee_share_wage_delta] = employee
      line[:employer_share_wage_delta] = employer
      round_money((employee * share_rate) + (employer * share_rate))
    end

    def compute_leave(line)
      number = line[:definition][:number]
      changed = line[:corrected].nonzero? || line[:previously_reported].nonzero?
      if changed && @tax_year > LEAVE_LINES_LAST_TAX_YEAR
        @errors << "Line #{number}: qualified sick and family leave wage credits ended after #{LEAVE_LINES_LAST_TAX_YEAR}; " \
          "Line #{number} cannot carry amounts for #{@tax_year}"
        return
      end
      if changed && !leave_quarter_eligible?
        period = @quarter ? "Q#{@quarter} #{@tax_year}" : @tax_year.to_s
        @errors << "Line #{number}: qualified sick and family leave wages apply only to leave taken after March 31, 2020 " \
          "(Q2 2020 onward); Line #{number} cannot carry amounts for #{period}"
        return
      end
      line[:tax_correction] = round_money(line[:difference] * BigDecimal(line[:definition][:rate]))
    end

    def leave_quarter_eligible?
      return false if @tax_year < LEAVE_LINES_FIRST_TAX_YEAR
      return true if @tax_year > LEAVE_LINES_FIRST_TAX_YEAR

      @quarter.nil? || @quarter >= LEAVE_LINES_FIRST_QUARTER
    end

    def compute_additional_medicare(line, input)
      line[:withholding_error_kind] = withholding_error_kind(line, input)
      wage_only = ActiveModel::Type::Boolean.new.cast(input["additional_medicare_wage_only"]) == true
      line[:additional_medicare_wage_only] = wage_only

      if wage_only
        if !prior_year?
          @errors << "Line 13: wage-only Additional Medicare corrections apply only to prior-year errors"
        elsif line[:withholding_error_kind] == "administrative_error"
          @errors << "Line 13: administrative errors correct the tax itself; turn off wage-only"
        end
        line[:tax_correction] = BigDecimal("0")
        return
      end

      line[:tax_correction] = round_money(line[:difference] * BigDecimal(line[:definition][:rate]))
    end

    def withholding_error_kind(line, input)
      raw = input["withholding_error_kind"].to_s.presence
      if raw && !WITHHOLDING_ERROR_KINDS.include?(raw)
        @errors << "Line #{line[:definition][:number]}: choose Actually withheld or Administrative error"
        return "actually_withheld"
      end
      raw || "actually_withheld"
    end

    def compute_totals(lines)
      total = lines.values.sum(BigDecimal("0")) { |line| line[:tax_correction] }
      {
        "line_23_total_tax_correction" => total,
        "line_27_total_tax_correction" => total
      }
    end

    def validate_form!(lines, totals)
      unless Form941xCorrection::PROCESS_TYPES.include?(@process_type)
        @errors << "Choose underreported, overreported Adjustment, or overreported Claim"
        return
      end

      all_zero = lines.values.all? { |line| line[:difference].zero? && line[:tax_correction].zero? }
      @errors << "This Form 941-X changes nothing. Enter at least one corrected amount that differs from what was reported." if all_zero

      if totals.fetch("line_23_total_tax_correction").abs > MAX_MONEY
        @errors << "Line 27 exceeds the supported range of 999,999,999,999.99."
      end

      validate_direction!(lines)
      validate_zero_tax_route!(lines, totals)
      validate_claim_eligibility!(lines, totals)
      validate_prior_year_withholding!(lines)
      validate_recovery_kind!(totals)
      @errors << FORM_941SS_FIT_MESSAGE if @form_941ss && @includes_us_fit_withholding
      if @irc_3509_applicable
        @cpa_review_reasons << "IRC section 3509 reduced rates apply; route this correction to manual CPA review"
      end
      unless W2GuAggregator::SS_WAGE_BASE_BY_YEAR.key?(@tax_year)
        @cpa_review_reasons << "Tax year #{@tax_year} is outside the built-in FICA rate/wage-base table and requires " \
          "manual CPA review"
      end
      @warnings << GUAM_W1_GUIDANCE unless @includes_us_fit_withholding
      validate_ss_wage_base!(lines)
    end

    def validate_direction!(lines)
      positive = lines.values.select { |line| line[:tax_correction].positive? }
      negative = lines.values.select { |line| line[:tax_correction].negative? }
      @mixed_errors_detected = positive.any? && negative.any?

      if @process_type == "underreported" && negative.any?
        @errors << "Underreported corrections cannot include tax decreases (Lines #{line_numbers(negative)}). #{MIXED_ERRORS_GUIDANCE}"
      elsif @process_type != "underreported" && positive.any?
        @errors << "Overreported corrections cannot include tax increases (Lines #{line_numbers(positive)}). #{MIXED_ERRORS_GUIDANCE}"
      end
    end

    # IRS Form 941-X Part 1: a $0.00 Line 27 belongs on the Adjustment route
    # and only when every changed line carries no tax of its own (Line 6
    # wages, a prior-year Line 13 Additional Medicare wage-only change, or a
    # wage change whose tax rounds to $0.00). With no tax-bearing line, an
    # untaxed increase files as underreported and a decrease as overreported;
    # beside tax-bearing lines the tax direction sets the process.
    def validate_zero_tax_route!(lines, totals)
      if lines.values.none? { |line| line[:tax_correction].nonzero? }
        lines.each_value do |line|
          next unless untaxed_change?(line)

          number = line[:definition][:number]
          change = line[:additional_medicare_wage_only] ? "a wage-only" : "a wage change with $0.00 tax"
          if @process_type == "underreported" && line[:difference].negative?
            @errors << "Line #{number}: #{change} decrease files as Overreported (Adjustment), not Underreported."
          elsif @process_type == "overreported_adjustment" && line[:difference].positive?
            @errors << "Line #{number}: #{change} increase files as Underreported (Adjustment), not Overreported."
          end
        end
      end

      return if @process_type == "overreported_claim"
      return unless totals.fetch("line_23_total_tax_correction").zero?

      changed = lines.values.select { |line| line[:difference].nonzero? }
      untaxed = changed.all? { |line| line[:key] == "line_6_fit_wages" || untaxed_change?(line) }
      return if changed.empty? || untaxed

      @errors << "Line 27 is $0.00. Only Line 6 wages, a prior-year Line 13 Additional Medicare wage-only change, or a " \
        "wage change whose tax rounds to $0.00 may file with no tax correction; check Lines #{line_numbers(changed)}."
    end

    def untaxed_change?(line)
      line[:key] != "line_6_fit_wages" && line[:difference].nonzero? && line[:tax_correction].zero?
    end

    # IRS Form 941-X Part 1 Line 2: a Claim asks for a refund or abatement,
    # so Line 27 must be negative. It also cannot recover federal income tax
    # or Additional Medicare Tax actually withheld from employees, in any year.
    def validate_claim_eligibility!(lines, totals)
      return unless @process_type == "overreported_claim"

      unless totals.fetch("line_23_total_tax_correction").negative?
        @errors << "A Claim (Part 1 Line 2) needs a negative Line 27 tax correction. File wage-only changes " \
          "with a $0.00 Line 27 as an Adjustment instead."
      end

      @errors.concat(claim_bar_errors(lines))
    end

    # Computed for every process so the workspace can disable the Claim
    # process before staff pick it.
    def claim_bar_errors(lines)
      WITHHOLDING_LINE_KEYS.filter_map do |key|
        line = lines[key]
        next unless line && line[:tax_correction].negative? && line[:withholding_error_kind] != "administrative_error"

        tax_name = key == "line_7_fit_withheld" ? "federal income tax" : "Additional Medicare Tax"
        "Line #{line[:definition][:number]}: a Claim (Part 1 Line 2) cannot recover #{tax_name} actually withheld " \
          "from employees. Use an Adjustment after repaying employees in the same year, or mark it an administrative error " \
          "if the amount was reported but never withheld."
      end
    end

    def validate_prior_year_withholding!(lines)
      return unless prior_year?

      WITHHOLDING_LINE_KEYS.each do |key|
        line = lines[key]
        next unless line && (line[:difference].nonzero? || line[:tax_correction].nonzero?)
        next if line[:withholding_error_kind] == "administrative_error"
        next if line[:additional_medicare_wage_only] && line[:tax_correction].zero?

        @cpa_review_reasons << "Line #{line[:definition][:number]}: prior-year correction of tax actually withheld from employees " \
          "is limited to administrative errors; route to manual CPA review"
      end
    end

    def validate_recovery_kind!(totals)
      return if @process_type == "underreported"
      return if self.class.recovery_not_applicable?(@process_type, totals.fetch("line_27_total_tax_correction"))

      case @overreporting_recovery_kind
      when nil
        @readiness_blockers << "Choose whether this overreported correction recovers paid tax or abates unpaid tax"
      when "unpaid_abatement"
        # Part 1 Line 1 (Adjustment) credits a deposit; only Part 1 Line 2
        # (Claim) asks the IRS to abate unpaid assessed tax.
        if @process_type == "overreported_adjustment"
          @errors << "Abating unpaid assessed tax uses the Claim process (Part 1 Line 2). Choose Overreported (Claim), " \
            "or choose paid recovery for an Adjustment."
        end
        @readiness_blockers << "Add the unpaid assessment reference before review" unless @unpaid_assessment_reference
      when "mixed_or_uncertain"
        @cpa_review_reasons << MIXED_RECOVERY_REASON
      else
        @errors << "Unknown recovery kind" unless Form941xCorrection::RECOVERY_KINDS.include?(@overreporting_recovery_kind)
      end
    end

    def validate_ss_wage_base!(lines)
      base = W2GuAggregator::SS_WAGE_BASE_BY_YEAR[@tax_year]
      return unless base

      %w[line_8_ss_wages line_11_ss_tips].each do |key|
        line = lines[key]
        next unless line && line[:corrected] > base

        @warnings << "Line #{line[:definition][:number]}: Column 1 exceeds the #{@tax_year} social security wage base " \
          "(#{self.class.format_money(base)} per employee); confirm the per-employee cap was applied."
      end
    end

    def parse_money(value, key, column)
      self.class.money(value, strict: true)
    rescue ArgumentError, TypeError
      @errors << "Line #{LINE_DEFINITIONS.fetch(key)[:number]}: #{column} #{MONEY_FORMAT_MESSAGE}"
      nil
    end

    def round_money(value)
      value.round(2, BigDecimal::ROUND_HALF_UP)
    end

    def line_numbers(lines)
      lines.map { |line| line[:definition][:number] }.join(", ")
    end

    def serialize_line(line)
      {
        "line_number" => line[:definition][:number],
        "label" => line[:definition][:label],
        "corrected" => self.class.format_money(line[:corrected]),
        "previously_reported" => self.class.format_money(line[:previously_reported]),
        "difference" => self.class.format_money(line[:difference]),
        "tax_correction" => self.class.format_money(line[:tax_correction]),
        "share_split" => line[:share_split],
        "employee_share_wage_delta" => line[:employee_share_wage_delta] && self.class.format_money(line[:employee_share_wage_delta]),
        "employer_share_wage_delta" => line[:employer_share_wage_delta] && self.class.format_money(line[:employer_share_wage_delta]),
        "withholding_error_kind" => line[:withholding_error_kind],
        "additional_medicare_wage_only" => line[:additional_medicare_wage_only]
      }.compact
    end
  end
end
