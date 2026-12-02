# frozen_string_literal: true

# Guam Tax Calculator V2
#
# Uses the new AnnualTaxConfig, FilingStatusConfig, and TaxBracket models
# instead of the legacy TaxTable model.
#
# Key features:
# - Database-driven tax tables via normalized schema
# - SS wage base cap - stops withholding after cap
# - Additional Medicare Tax (0.9% on wages over threshold)
# - IRS Publication 15-T Worksheet 1A for approved annual configurations
#
class GuamTaxCalculatorV2
  # Pay frequency to periods per year mapping
  PAY_FREQUENCIES = {
    "biweekly" => 26,
    "weekly" => 52,
    "semimonthly" => 24,
    "monthly" => 12
  }.freeze

  attr_reader :annual_config, :filing_status_config, :pay_frequency, :periods_per_year, :allowances,
              :w4_step2_multiple_jobs, :w4_step4a_other_income, :w4_step4b_deductions, :withholding_exempt

  def initialize(tax_year:, filing_status:, pay_frequency:, allowances: 0,
                 w4_step2_multiple_jobs: false, w4_step4a_other_income: 0, w4_step4b_deductions: 0,
                 w4_form_version: 2020, rule_snapshot: nil, withholding_exempt: false)
    @source_rule_snapshot = rule_snapshot&.deep_stringify_keys
    if @source_rule_snapshot.present?
      build_config_from_snapshot!
    else
      @annual_config = AnnualTaxConfig.current(tax_year, lock: true) ||
                       raise(AnnualTaxConfig::UnverifiedTaxYearError, AnnualTaxConfig.unverified_message(tax_year))
      normalized_filing_status = FilingStatusConfig.normalize(filing_status)
      @filing_status_config = @annual_config.config_for(normalized_filing_status) ||
                              raise(ArgumentError, "No filing status config found for #{filing_status}")
      if @annual_config.worksheet_1a_year?
        @withholding_method = Worksheet1a::METHOD
        @worksheet_evidence = @annual_config.worksheet_evidence(@filing_status_config.filing_status)
        @rules_digest = Worksheet1a.digest(@worksheet_evidence)
      else
        @rules_digest = @annual_config.rules_digest(@filing_status_config.filing_status)
        @withholding_method = @annual_config.official_2026_withholding_config?(@filing_status_config) ?
          "irs_pub_15_t_worksheet_1a_2026" : "legacy_progressive"
      end
    end
    if w4_form_version.to_i < Employee::MIN_SUPPORTED_W4_FORM_VERSION
      raise ArgumentError, "Pre-2020 Form W-4 calculations are not supported by the annual tax configuration engine"
    end
    @pay_frequency = pay_frequency
    @periods_per_year = PAY_FREQUENCIES[pay_frequency] ||
                        raise(ArgumentError, "Unknown pay frequency: #{pay_frequency}")
    @allowances = allowances
    @w4_step2_multiple_jobs = w4_step2_multiple_jobs
    @w4_step4a_other_income = worksheet_1a? ? w4_step4a_other_income.to_d : w4_step4a_other_income.to_f
    @w4_step4b_deductions = worksheet_1a? ? w4_step4b_deductions.to_d : w4_step4b_deductions.to_f
    @withholding_exempt = withholding_exempt == true
  end

  def worksheet_1a?
    @withholding_method == Worksheet1a::METHOD
  end

  # Calculate all taxes for a pay period
  #
  # @param gross_pay [Decimal] Gross pay for this pay period
  # @param ytd_gross [Decimal] Year-to-date gross pay BEFORE this pay period
  # @param ytd_ss_tax [Decimal] Year-to-date Social Security tax withheld (optional)
  # @return [Hash] { withholding:, social_security:, medicare: }
  def calculate(gross_pay:, ytd_gross: 0, ytd_ss_tax: 0, withholding_gross: nil, w4_dependent_credit: 0,
                reported_tips: 0, ytd_ss_taxable_wages: nil, ytd_medicare_wages: nil)
    unless @source_rule_snapshot.present?
      current = AnnualTaxConfig.current(annual_config.tax_year, lock: true)
      raise AnnualTaxConfig::UnverifiedTaxYearError, AnnualTaxConfig.unverified_message(annual_config.tax_year) unless current
      if current.verified_at != annual_config.verified_at || current.rules_digest(filing_status_config.filing_status) != @rules_digest
        raise ArgumentError, "#{annual_config.tax_year} tax verification changed. Calculate payroll again using the reviewed rules."
      end
    end
    withholding_wages = withholding_gross.nil? ? gross_pay : withholding_gross
    bases = taxable_bases(
      gross_pay: gross_pay,
      reported_tips: reported_tips,
      ytd_ss_taxable_wages: ytd_ss_taxable_wages.nil? ? ytd_gross : ytd_ss_taxable_wages,
      ytd_medicare_wages: ytd_medicare_wages.nil? ? ytd_gross : ytd_medicare_wages
    )
    employee_ss = ((bases[:social_security_wages] + bases[:social_security_tips]) * annual_config.ss_rate).round(2)
    base_medicare = (bases[:medicare_wages] * annual_config.medicare_rate).round(2)
    additional_medicare = (bases[:additional_medicare_wages] * annual_config.additional_medicare_rate).round(2)
    employee_medicare = (base_medicare + additional_medicare).round(2)

    {
      withholding: calculate_withholding(withholding_wages, w4_dependent_credit: w4_dependent_credit),
      social_security: employee_ss,
      medicare: employee_medicare,
      # Employer match — same rates, same wage base cap for SS
      employer_social_security: employee_ss,  # Same calculation (6.2% capped)
      employer_medicare: base_medicare,
      additional_medicare: additional_medicare,
      fit_taxable_wages: withholding_wages.round(2),
      social_security_taxable_wages: bases[:social_security_wages],
      social_security_taxable_tips: bases[:social_security_tips],
      medicare_taxable_wages: bases[:medicare_wages],
      additional_medicare_taxable_wages: bases[:additional_medicare_wages]
    }
  end

  def rule_snapshot
    return @source_rule_snapshot.deep_dup if @source_rule_snapshot.present?

    return worksheet_snapshot if worksheet_1a?

    snapshot = {
      "engine" => "annual_tax_config_v2",
      "annual_tax_config_id" => annual_config.id,
      "tax_year_verification_at" => annual_config.verified_at&.utc&.iso8601(6),
      "tax_year_rules_digest" => @rules_digest,
      "tax_year" => annual_config.tax_year,
      "annual_tax_config_updated_at" => annual_config.updated_at&.iso8601,
      "social_security_wage_base" => annual_config.ss_wage_base.to_f,
      "social_security_rate" => annual_config.ss_rate.to_f,
      "medicare_rate" => annual_config.medicare_rate.to_f,
      "additional_medicare_rate" => annual_config.additional_medicare_rate.to_f,
      "additional_medicare_threshold" => annual_config.additional_medicare_threshold.to_f,
      "withholding_method" => @withholding_method,
      "payroll_tax_source" => (annual_config.tax_year.to_i == 2026 ? AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAX_SOURCE : nil),
      "withholding_source" => (@withholding_method == "irs_pub_15_t_worksheet_1a_2026" ? AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING_SOURCE : nil),
      "filing_status_config_id" => filing_status_config.id,
      "filing_status" => filing_status_config.filing_status,
      "standard_deduction" => filing_status_config.standard_deduction.to_f,
      "brackets" => filing_status_config.tax_brackets.order(:bracket_order).map do |bracket|
        {
          "id" => bracket.id,
          "order" => bracket.bracket_order,
          "min_income" => bracket.min_income.to_f,
          "max_income" => bracket.max_income&.to_f,
          "rate" => bracket.rate.to_f
        }
      end
    }
    if @withholding_method == "irs_pub_15_t_worksheet_1a_2026"
      snapshot["step2_brackets"] = official_step2_brackets.map do |minimum, maximum, rate|
        { "min_income" => minimum.to_f, "max_income" => maximum&.to_f, "rate" => rate.to_f }
      end
    end
    snapshot
  end

  def taxable_bases(gross_pay:, reported_tips:, ytd_ss_taxable_wages:, ytd_medicare_wages:)
    gross = gross_pay.to_d
    reported_tip_amount = reported_tips.to_d

    if gross.negative? || reported_tip_amount.negative?
      # Correction rows store signed deltas. Preserve the signed wage/tip
      # components so annual and quarterly reports reverse the same buckets
      # as the original paycheck.
      tips = [ reported_tip_amount, 0.to_d ].min
      wages_only = gross - tips
      ss_wages = wages_only
      ss_tips = tips
    else
      tips = reported_tip_amount
      wages_only = [ gross - tips, 0.to_d ].max
      remaining_ss = [ annual_config.ss_wage_base.to_d - ytd_ss_taxable_wages.to_d, 0.to_d ].max
      ss_wages = [ wages_only, remaining_ss ].min
      remaining_after_wages = [ remaining_ss - ss_wages, 0.to_d ].max
      ss_tips = [ tips, remaining_after_wages ].min
    end

    prior_excess = [ ytd_medicare_wages.to_d - annual_config.additional_medicare_threshold.to_d, 0.to_d ].max
    current_excess = [ ytd_medicare_wages.to_d + gross - annual_config.additional_medicare_threshold.to_d, 0.to_d ].max

    {
      social_security_wages: ss_wages.round(2),
      social_security_tips: ss_tips.round(2),
      medicare_wages: gross.round(2),
      additional_medicare_wages: (current_excess - prior_excess).round(2)
    }
  end

  # Calculate Guam income tax withholding. Official 2026 seeded configurations
  # use IRS Publication 15-T Worksheet 1A. Older/custom configurations retain
  # their prior progressive-bracket behavior for deterministic snapshot replay.
  #
  # Per IRS Publication 15-T (2020+ W-4) methodology:
  # 1. Annualize the gross pay
  # 2. Add Step 4a other income (annualized)
  # 3. Subtract the Worksheet 1A adjustment when Step 2 is not checked
  # 4. Subtract Step 4b extra deductions
  # 5. Apply progressive tax brackets
  # 6. De-annualize to get per-period withholding
  # 7. Subtract per-period W-4 Step 3 dependent credit
  #
  # Step 2 (Multiple Jobs): Use Publication 15-T's separate Step 2 checkbox
  # schedule and do not subtract the Worksheet 1A adjustment.
  #
  # @param gross_pay [Decimal] Gross pay subject to withholding
  # An exempt W-4 withholds no income tax under any method. FICA and the
  # withholding wage base (W-2 Box 1) are calculated as usual.
  #
  # @param w4_dependent_credit [Decimal] Annual W-4 Step 3 credit (default 0)
  def calculate_withholding(gross_pay, w4_dependent_credit: 0)
    return 0.to_d if withholding_exempt
    return calculate_worksheet_1a(gross_pay, w4_dependent_credit:) if worksheet_1a?
    return calculate_pub_15_t_withholding(gross_pay, w4_dependent_credit:) if @withholding_method == "irs_pub_15_t_worksheet_1a_2026"

    calculate_legacy_withholding(gross_pay, w4_dependent_credit:)
  end

  def calculate_pub_15_t_withholding(gross_pay, w4_dependent_credit:)
    annual_gross = gross_pay * periods_per_year
    annual_gross += w4_step4a_other_income
    worksheet_adjustment = w4_step2_multiple_jobs ? 0.to_d : filing_status_config.standard_deduction.to_d
    adjusted_annual_wages = [ annual_gross.to_d - w4_step4b_deductions.to_d - worksheet_adjustment, 0.to_d ].max
    schedule = w4_step2_multiple_jobs ? official_step2_brackets : filing_status_config.tax_brackets.order(:bracket_order)
    annual_tax = progressive_tax_for(adjusted_annual_wages, schedule)
    per_period_tax = annual_tax / periods_per_year
    per_period_credit = w4_dependent_credit.to_d / periods_per_year
    [ per_period_tax - per_period_credit, 0.to_d ].max.round(2)
  end

  def calculate_legacy_withholding(gross_pay, w4_dependent_credit:)
    annual_gross = (gross_pay * periods_per_year) + w4_step4a_other_income
    standard_deduction = filing_status_config.standard_deduction
    effective_deduction = w4_step2_multiple_jobs ? (standard_deduction / 2.0) : standard_deduction
    annual_taxable = [ annual_gross - effective_deduction - w4_step4b_deductions, 0 ].max
    annual_tax = w4_step2_multiple_jobs ? calculate_progressive_tax_step2(annual_taxable) : calculate_progressive_tax(annual_taxable)
    annual_tax_after_credit = [ annual_tax - w4_dependent_credit.to_f, 0 ].max
    (annual_tax_after_credit / periods_per_year).round(2)
  end

  # Calculate Social Security tax (OASDI)
  #
  # Key: Check wage base cap!
  # Once YTD wages reach the cap, stop withholding.
  def calculate_social_security(gross_pay, ytd_gross)
    ss_wage_base = annual_config.ss_wage_base
    ss_rate = annual_config.ss_rate

    # Calculate how much room is left under the wage base cap
    remaining_taxable = [ ss_wage_base - ytd_gross, 0 ].max

    # Only tax up to the remaining room under the cap
    taxable_wages = [ gross_pay, remaining_taxable ].min

    # Apply SS rate
    (taxable_wages * ss_rate).round(2)
  end

  # Calculate Medicare tax
  #
  # Key: Additional Medicare Tax!
  # Base rate on all wages
  # Additional rate on wages over threshold
  def calculate_medicare(gross_pay, ytd_gross)
    medicare_rate = annual_config.medicare_rate
    additional_rate = annual_config.additional_medicare_rate
    threshold = annual_config.additional_medicare_threshold

    # Base Medicare tax
    base_medicare = (gross_pay * medicare_rate).round(2)

    # Check for Additional Medicare Tax
    additional_medicare = 0.0

    if ytd_gross + gross_pay > threshold
      if ytd_gross >= threshold
        # All of this paycheck is over the threshold
        additional_medicare = (gross_pay * additional_rate).round(2)
      else
        # Only part of this paycheck is over the threshold
        amount_over_threshold = (ytd_gross + gross_pay) - threshold
        additional_medicare = (amount_over_threshold * additional_rate).round(2)
      end
    end

    base_medicare + additional_medicare
  end

  # Employer Medicare — flat 1.45% on ALL wages (no Additional Medicare Tax for employer)
  def calculate_employer_medicare(gross_pay)
    (gross_pay * annual_config.medicare_rate).round(2)
  end

  private

  WORKSHEET_FICA_SNAPSHOT_KEYS = {
    "ss_wage_base" => "social_security_wage_base",
    "ss_rate" => "social_security_rate",
    "medicare_rate" => "medicare_rate",
    "additional_medicare_rate" => "additional_medicare_rate",
    "additional_medicare_threshold" => "additional_medicare_threshold"
  }.freeze

  def worksheet_snapshot
    {
      "engine" => "annual_tax_config_v2",
      "annual_tax_config_id" => annual_config.id,
      "tax_year_verification_at" => annual_config.verified_at.utc.iso8601(6),
      "tax_year_rules_digest" => @rules_digest,
      "tax_year" => annual_config.tax_year,
      "annual_tax_config_updated_at" => annual_config.updated_at&.iso8601,
      "withholding_method" => Worksheet1a::METHOD,
      "filing_status_config_id" => filing_status_config.id,
      "filing_status" => filing_status_config.filing_status,
      "worksheet_inputs" => @worksheet_evidence.deep_dup
    }.merge(WORKSHEET_FICA_SNAPSHOT_KEYS.values.zip(@worksheet_evidence.fetch("fica").values_at(*WORKSHEET_FICA_SNAPSHOT_KEYS.keys)).to_h)
  end

  def self.valid_worksheet_snapshot?(snapshot)
    evidence = snapshot["worksheet_inputs"]
    return false unless evidence.is_a?(Hash) && evidence["filings"].is_a?(Array) && evidence["filings"].one? && evidence["fica"].is_a?(Hash)

    filing = evidence["filings"].first
    evidence["withholding_method"] == Worksheet1a::METHOD && snapshot["withholding_method"] == Worksheet1a::METHOD &&
      evidence["rounding"] == Worksheet1a::ROUNDING && evidence["tax_year"] == snapshot["tax_year"] &&
      filing.is_a?(Hash) && filing["filing_status"] == snapshot["filing_status"] &&
      Worksheet1a.complete_filing?(filing) &&
      WORKSHEET_FICA_SNAPSHOT_KEYS.all? { |field, key| evidence.dig("fica", field) == snapshot[key] && Worksheet1a.decimal(snapshot[key]) } &&
      Worksheet1a.digest(evidence) == snapshot["tax_year_rules_digest"]
  end

  def calculate_worksheet_1a(gross_pay, w4_dependent_credit:)
    filing = @worksheet_evidence.fetch("filings").first
    schedule = w4_step2_multiple_jobs ? "step2" : "standard"
    adjustment = w4_step2_multiple_jobs ? 0.to_d : filing.fetch("standard_deduction").to_d
    adjusted = [ gross_pay.to_d * periods_per_year + w4_step4a_other_income - w4_step4b_deductions - adjustment, 0.to_d ].max
    annual_tax = Worksheet1a.tentative_annual_tax(adjusted, filing.fetch("schedules").fetch(schedule))

    # The existing payroll layer applies Step 4(c) separately in whole cents,
    # including overrides and available-pay caps.
    [ annual_tax - w4_dependent_credit.to_d, 0.to_d ].max.div(periods_per_year, 32).round(2, BigDecimal::ROUND_HALF_UP)
  end

  SnapshotAnnualConfig = Struct.new(
    :id,
    :tax_year,
    :ss_wage_base,
    :ss_rate,
    :medicare_rate,
    :additional_medicare_rate,
    :additional_medicare_threshold,
    keyword_init: true
  )
  SnapshotFilingStatusConfig = Struct.new(:id, :filing_status, :standard_deduction, :tax_brackets, keyword_init: true)
  SnapshotBracket = Struct.new(:id, :bracket_order, :min_income, :max_income, :rate, keyword_init: true)
  class SnapshotBrackets < Array
    def order(*)
      self
    end
  end

  def build_config_from_snapshot!
    snapshot = @source_rule_snapshot
    raise ArgumentError, "Invalid annual tax-rule snapshot" unless snapshot["engine"] == "annual_tax_config_v2"

    @annual_config = SnapshotAnnualConfig.new(
      id: snapshot["annual_tax_config_id"],
      tax_year: snapshot["tax_year"],
      ss_wage_base: snapshot.fetch("social_security_wage_base").to_d,
      ss_rate: snapshot.fetch("social_security_rate").to_d,
      medicare_rate: snapshot.fetch("medicare_rate").to_d,
      additional_medicare_rate: snapshot.fetch("additional_medicare_rate").to_d,
      additional_medicare_threshold: snapshot.fetch("additional_medicare_threshold").to_d
    )
    @withholding_method = snapshot.fetch("withholding_method", "legacy_progressive")
    case @withholding_method
    when Worksheet1a::METHOD
      raise ArgumentError, "Worksheet 1A schedule or digest mismatch" unless self.class.valid_worksheet_snapshot?(snapshot)

      @worksheet_evidence = snapshot.fetch("worksheet_inputs")
      @filing_status_config = SnapshotFilingStatusConfig.new(
        id: snapshot["filing_status_config_id"], filing_status: snapshot["filing_status"],
        standard_deduction: @worksheet_evidence["filings"].first["standard_deduction"].to_d
      )
      return
    when "irs_pub_15_t_worksheet_1a_2026", "legacy_progressive"
      raise ArgumentError, "Worksheet 1A method mismatch" if snapshot.key?("worksheet_inputs")
    else
      raise ArgumentError, "Unsupported withholding method"
    end

    brackets = SnapshotBrackets.new(Array(snapshot["brackets"]).map do |bracket|
      SnapshotBracket.new(
        id: bracket["id"],
        bracket_order: bracket["order"],
        min_income: bracket.fetch("min_income").to_d,
        max_income: bracket["max_income"]&.to_d,
        rate: bracket.fetch("rate").to_d
      )
    end)
    @filing_status_config = SnapshotFilingStatusConfig.new(
      id: snapshot["filing_status_config_id"],
      filing_status: snapshot["filing_status"],
      standard_deduction: snapshot.fetch("standard_deduction").to_d,
      tax_brackets: brackets
    )
    @snapshot_step2_brackets = Array(snapshot["step2_brackets"]).map do |bracket|
      SnapshotBracket.new(
        min_income: bracket.fetch("min_income").to_d,
        max_income: bracket["max_income"]&.to_d,
        rate: bracket.fetch("rate").to_d
      )
    end
  rescue KeyError, ArgumentError => e
    raise ArgumentError, "Invalid annual tax-rule snapshot: #{e.message}"
  end

  # Calculate progressive tax using the tax brackets
  # This applies each bracket's rate only to the income within that bracket
  def calculate_progressive_tax(taxable_income)
    return 0 if taxable_income <= 0

    total_tax = 0.0
    brackets = filing_status_config.tax_brackets.order(:bracket_order)

    brackets.each do |bracket|
      bracket_min = bracket.min_income
      bracket_max = bracket.max_income || Float::INFINITY

      break if taxable_income < bracket_min

      income_in_bracket = [ taxable_income, bracket_max ].min - bracket_min
      income_in_bracket = [ income_in_bracket, 0 ].max

      total_tax += income_in_bracket * bracket.rate
    end

    total_tax.round(2)
  end

  def progressive_tax_for(taxable_income, brackets)
    return 0.to_d if taxable_income <= 0

    brackets.sum(0.to_d) do |bracket|
      minimum, maximum, rate = if bracket.respond_to?(:min_income)
        [ bracket.min_income.to_d, bracket.max_income&.to_d, bracket.rate.to_d ]
      else
        [ bracket.fetch(0).to_d, bracket[1]&.to_d, bracket.fetch(2).to_d ]
      end
      next 0.to_d if taxable_income <= minimum

      ([ taxable_income, maximum || taxable_income ].min - minimum) * rate
    end.round(2)
  end

  def official_step2_brackets
    return @snapshot_step2_brackets if @source_rule_snapshot.present?

    AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch(filing_status_config.filing_status).fetch(:step2)
  end

  # Step 2 "higher withholding rate" schedule per Pub 15-T:
  # Standard deduction is halved (done in calculate_withholding) and bracket
  # boundaries are halved. The tax is NOT doubled — the compressed brackets
  # alone produce the correct higher withholding for employees with multiple
  # income sources.
  def calculate_progressive_tax_step2(taxable_income)
    return 0 if taxable_income <= 0

    total_tax = 0.0
    brackets = filing_status_config.tax_brackets.order(:bracket_order)

    brackets.each do |bracket|
      bracket_min = bracket.min_income / 2.0
      bracket_max = bracket.max_income ? (bracket.max_income / 2.0) : Float::INFINITY

      break if taxable_income < bracket_min

      income_in_bracket = [ taxable_income, bracket_max ].min - bracket_min
      income_in_bracket = [ income_in_bracket, 0 ].max

      total_tax += income_in_bracket * bracket.rate
    end

    total_tax.round(2)
  end
end
