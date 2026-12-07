# frozen_string_literal: true

# W2GuAggregator
#
# Produces annual W-2GU summary data from committed payroll for a company.
# This is a filing-prep dataset (JSON-first) for review/export.
class W2GuAggregator
  class MissingWageBase < ArgumentError; end

  SS_WAGE_BASE_BY_YEAR = {
    2020 => 137_700.00,
    2021 => 142_800.00,
    2022 => 147_000.00,
    2023 => 160_200.00,
    2024 => 168_600.00,
    2025 => 176_100.00,
    2026 => 184_500.00,
    2027 => 192_300.00
  }.freeze
  # Box 14b holds two Treasury tipped occupation codes; "000" marks tips
  # from a nonqualifying occupation.
  BOX14B_CODE_LIMIT = 2
  NONQUALIFYING_OCCUPATION_CODE = "000"

  attr_reader :company, :year, :include_historical

  # The year-keyed Social Security wage base: the tax year's AnnualTaxConfig, else the table above.
  def self.ss_wage_base_for(year)
    year = year.to_i
    AnnualTaxConfig.historical_ss_wage_base(year)&.to_d || SS_WAGE_BASE_BY_YEAR.fetch(year).to_d
  rescue KeyError
    raise MissingWageBase, "SS wage base not configured for #{year}"
  end

  def initialize(company, year, include_historical: nil)
    @company = company
    @year = year.to_i
    @include_historical = include_historical.nil? ? locked_historical_imports? : include_historical
  end

  def generate
    # Fail fast on unsupported years so operators don't file with wrong caps.
    ss_wage_base
    historical_source.validate!(range: year_range) if include_historical

    rows = employees.map { |employee| employee_row(employee) }

    report = {
      meta: {
        report_type: "w2_gu",
        company_id: company.id,
        company_name: company.name,
        year: year,
        ss_wage_base: ss_wage_base,
        generated_at: Time.current.iso8601,
        # W-2GU count reflects only employees with committed payroll in year.
        employee_count: rows.length,
        source_summary: source_summary,
        caveats: [
          "This report is a preparation summary and should be reviewed before filing.",
          "Employees missing an SSN are flagged in the compliance issues.",
          "Box labels map to W-2GU concepts but final filing format/export is separate.",
          "Box 1 excludes pre-tax deductions. Boxes 3 and 5 exclude FICA-exempt pre-tax benefits, but include 401(k) deferrals.",
          "Box 12 codes: D = 401(k) elective deferrals, AA = Roth 401(k) contributions.",
          "For 2026+, Box 12 code TP reports cash tips and code TT reports qualified overtime compensation; Box 14b reports Treasury tipped occupation codes.",
          "Box 13 Retirement plan checkbox is set when recorded employee 401(k) contributions or an employee retirement contribution rate are present.",
          "Saved taxable wages are checked against saved paycheck components. Missing or inconsistent bases use the documented year-end fallback.",
          "If payroll items were committed before tips were included in gross pay, Box 1/Box 5 may understate total compensation for those periods. Verify transition-year rows manually.",
          *historical_caveats
        ]
      },
      employer: {
        name: company.name,
        ein: company.ein,
        address: company.full_address
      },
      totals: {
        box1_wages_tips_other_comp: rows.sum(0.to_d) { |r| r[:box1_wages_tips_other_comp].to_d }.round(2),
        box2_federal_income_tax_withheld: rows.sum(0.to_d) { |r| r[:box2_federal_income_tax_withheld].to_d }.round(2),
        box3_social_security_wages: rows.sum(0.to_d) { |r| r[:box3_social_security_wages].to_d }.round(2),
        box4_social_security_tax_withheld: rows.sum(0.to_d) { |r| r[:box4_social_security_tax_withheld].to_d }.round(2),
        box5_medicare_wages_tips: rows.sum(0.to_d) { |r| r[:box5_medicare_wages_tips].to_d }.round(2),
        box6_medicare_tax_withheld: rows.sum(0.to_d) { |r| r[:box6_medicare_tax_withheld].to_d }.round(2),
        box7_social_security_tips: rows.sum(0.to_d) { |r| r[:box7_social_security_tips].to_d }.round(2),
        reported_tips_total: rows.sum(0.to_d) { |r| r[:reported_tips_total].to_d }.round(2),
        box12_code_d_total: rows.sum(0.to_d) { |r| (r[:box12] || []).select { |e| e[:code] == "D" }.sum(0.to_d) { |e| e[:amount].to_d } }.round(2),
        box12_code_aa_total: rows.sum(0.to_d) { |r| (r[:box12] || []).select { |e| e[:code] == "AA" }.sum(0.to_d) { |e| e[:amount].to_d } }.round(2),
        box12_code_tp_total: rows.sum(0.to_d) { |r| (r[:box12] || []).select { |e| e[:code] == "TP" }.sum(0.to_d) { |e| e[:amount].to_d } }.round(2),
        box12_code_tt_total: rows.sum(0.to_d) { |r| (r[:box12] || []).select { |e| e[:code] == "TT" }.sum(0.to_d) { |e| e[:amount].to_d } }.round(2),
        retirement_plan_participants: rows.count { |r| r[:box13_retirement_plan] }
      },
      employee_completeness: FilingEmployeeCompleteness.for(employees),
      review_warnings: component_review_warnings,
      compliance_issues: compliance_issues(rows) + component_review_warnings.map { |warning| warning[:message] }.uniq,
      employees: rows
    }
    serialize_money(report)
  end

  private

  # Keep decimal arithmetic through final rounding, then preserve the report
  # API's existing JSON-number contract at the serialization boundary.
  def serialize_money(value)
    case value
    when BigDecimal then value.to_f
    when Hash then value.transform_values { |entry| serialize_money(entry) }
    when Array then value.map { |entry| serialize_money(entry) }
    else value
    end
  end

  def year_range
    Date.new(year, 1, 1)..Date.new(year, 12, 31)
  end

  def live_items
    @live_items ||= YearEnd::W2PayrollItems.scope(company.id, year, include_historical: include_historical)
  end

  # Pre-aggregate payroll sums by employee to avoid N+1 SUM queries.
  def aggregated_items
    @aggregated_items ||= live_items.group(:employee_id)
      .select(
        :employee_id,
        "SUM(gross_pay) AS gross_pay",
        "SUM(reported_tips) AS reported_tips",
        "SUM(withholding_tax) AS withholding_tax",
        "SUM(COALESCE(additional_withholding, 0)) AS additional_withholding",
        "SUM(social_security_tax) AS ss_tax",
        "SUM(medicare_tax) AS medicare_tax",
        "SUM(COALESCE(non_taxable_pay, 0)) AS non_taxable_total",
        "SUM(COALESCE(cash_tips_reported, reported_tips)) AS cash_tips_total",
        "SUM(COALESCE(qualified_overtime_compensation, 0)) AS qualified_overtime_total",
        "COUNT(*) AS payroll_item_count",
        "COUNT(*) FILTER (WHERE #{YearEnd::W2PayrollItems::MISSING_TAX_BASE}) AS missing_tax_base_count",
        "COUNT(*) FILTER (WHERE reported_tips <> 0 AND cash_tips_reported IS NULL) AS missing_tip_classification_count",
        "COUNT(*) FILTER (WHERE overtime_hours <> 0 AND qualified_overtime_compensation IS NULL) AS missing_qualified_overtime_count"
      )
      .index_by(&:employee_id)
  end

  def component_review_warnings
    @component_review_warnings ||= PayrollReportComponentReview.for_items(live_items.includes(
      :pay_period, { payroll_item_field_entries: :payroll_field_definition }, payroll_item_deductions: :deduction_type
    ))
  end

  def loaded_live_items
    @loaded_live_items ||= live_items.includes(:employee, :pay_period,
      { payroll_item_field_entries: :payroll_field_definition }, payroll_item_deductions: :deduction_type).to_a
  end

  def live_items_by_employee
    @live_items_by_employee ||= loaded_live_items.group_by(&:employee_id)
  end

  def year_end_wages
    @year_end_wages ||= loaded_live_items.each_with_object({}) do |item, totals|
      values = W2GuTaxableWages.for_item(item)
      employee_totals = totals[item.employee_id] ||= Hash.new(0.to_d)
      values.each { |key, value| employee_totals[key] += value }
    end
  end

  def box12_classifications
    @box12_classifications ||= year >= 2026 ? YearEndBox12Classification.for_company_year(company.id, year).to_a : []
  end

  def native_classifications_by_item_id
    @native_classifications_by_item_id ||= box12_classifications
      .select { |entry| entry.source_scope == "payroll_item" }
      .index_by(&:payroll_item_id)
  end

  def balance_classifications_by_balance_id
    @balance_classifications_by_balance_id ||= box12_classifications
      .select { |entry| entry.source_scope == "historical_balance" }
      .index_by(&:historical_employee_ytd_balance_id)
  end

  def paycheck_classifications_by_check_id
    @paycheck_classifications_by_check_id ||= box12_classifications
      .select { |entry| entry.source_scope == "historical_paycheck" }
      .index_by(&:historical_paycheck_id)
  end

  def bridge_batch_ids
    @bridge_batch_ids ||= if historical_balances.empty?
      {}
    else
      HistoricalYtdBridge.where(id: historical_balances.map(&:historical_ytd_bridge_id).uniq)
        .pluck(:id, :historical_import_batch_id).to_h
    end
  end

  def historical_paychecks_by_employee_batch
    @historical_paychecks_by_employee_batch ||= if year < 2026 || !include_historical || bridge_batch_ids.empty?
      {}
    else
      HistoricalPaycheck.includes(:historical_pay_period).where(
        company_id: company.id,
        historical_import_batch_id: bridge_batch_ids.values.uniq,
        employee_id: historical_balances_by_employee.keys,
        pay_date: year_range
      ).order(:pay_date, :id).to_a.group_by { |check| [ check.employee_id, check.historical_import_batch_id ] }
    end
  end

  def historical_adjustments_by_employee_batch
    @historical_adjustments_by_employee_batch ||= if year < 2026 || !include_historical || bridge_batch_ids.empty?
      {}
    else
      HistoricalPaycheckAdjustment
        .joins(:historical_paycheck)
        .where(
          company_id: company.id,
          effective_pay_date: year_range,
          historical_paychecks: {
            historical_import_batch_id: bridge_batch_ids.values.uniq,
            employee_id: historical_balances_by_employee.keys
          }
        )
        .select(
          "historical_paycheck_adjustments.*",
          "historical_paychecks.employee_id AS ledger_employee_id",
          "historical_paychecks.historical_import_batch_id AS ledger_batch_id"
        )
        .chronological
        .to_a
        .group_by { |adj| [ adj.ledger_employee_id, adj.ledger_batch_id ] }
    end
  end

  # Precedence for 2026+ Box 12 TP (cash tips) and TT (qualified overtime):
  # 1. Native original + corrective supplemental items are reconciled as one
  #    correction lineage (never double-counted when baselines differ).
  # 2. Fresh reviewed classifications fill missing native fields (preserving NULL vs reviewed 0.00).
  # 3. Missing native cash_tips_reported falls back to reported_tips ONLY as an unresolved preview value.
  # 4. Historical applied bridges use one shared coverage evaluator requiring complete
  #    coverage of the effective ledger (raw checks + signed adjustments + opening amounts).
  def resolve_box12_for(employee, historical)
    cash_tips_total = 0.to_d
    qualified_overtime_total = 0.to_d
    missing_tip_classification = false
    missing_qualified_overtime = false
    unresolved_tip_preview = false
    tip_wage_misclassification = false
    tipped_work_ranges = []

    lineages = YearEnd::Box12Classifications::NativeLineage.group_and_evaluate(
      items: live_items_by_employee.fetch(employee.id, []),
      classifications_by_item_id: native_classifications_by_item_id
    )
    lineages.each do |lineage|
      cash_tips_total += lineage.effective_tp
      qualified_overtime_total += lineage.effective_tt
      missing_tip_classification ||= lineage.missing_tip_classification
      missing_qualified_overtime ||= lineage.missing_qualified_overtime
      unresolved_tip_preview ||= lineage.uses_unresolved_tip_fallback
      tip_wage_misclassification ||= lineage.tip_wage_misclassification
      tipped_work_ranges.concat(lineage.tipped_work_ranges)
    end

    historical.each do |balance|
      batch_id = bridge_batch_ids[balance.historical_ytd_bridge_id]
      coverage = YearEnd::Box12Classifications::HistoricalCoverage.evaluate(
        balance: balance,
        batch_id: batch_id,
        checks: historical_paychecks_by_employee_batch.fetch([ employee.id, batch_id ], []),
        adjustments: historical_adjustments_by_employee_batch.fetch([ employee.id, batch_id ], []),
        balance_classification: balance_classifications_by_balance_id[balance.id],
        paycheck_classifications_by_check_id: paycheck_classifications_by_check_id
      )
      cash_tips_total += coverage.effective_tp
      qualified_overtime_total += coverage.effective_tt
      missing_tip_classification ||= coverage.missing_tip_classification
      missing_qualified_overtime ||= coverage.missing_qualified_overtime
      tip_wage_misclassification ||= coverage.tip_wage_misclassification
      tipped_work_ranges.concat(coverage.tipped_work_ranges)
    end

    {
      cash_tips_total: cash_tips_total.round(2),
      qualified_overtime_total: qualified_overtime_total.round(2),
      missing_tip_classification: missing_tip_classification,
      missing_qualified_overtime: missing_qualified_overtime,
      unresolved_tip_preview: unresolved_tip_preview,
      tip_wage_misclassification: tip_wage_misclassification,
      tipped_work_ranges: tipped_work_ranges
    }
  end

  def aggregated_retirement
    @aggregated_retirement ||= PayrollRetirementTotals.for_scope_by_employee(live_items, for_reporting: true)
  end

  def employees
    @employees ||= Employee
      .where(company_id: company.id, id: (aggregated_items.keys + historical_balances_by_employee.keys).uniq)
      .includes(:employee_tipped_occupations)
      .order(:last_name, :first_name)
  end

  def employee_row(employee)
    sums = aggregated_items[employee.id]
    historical = historical_balances_by_employee.fetch(employee.id, [])

    gross_pay = sums&.gross_pay.to_d + historical_sum(historical, :gross_pay)
    reported_tips = sums&.reported_tips.to_d + historical_sum(historical, :reported_tips)
    withholding_tax = sums&.withholding_tax.to_d + sums&.additional_withholding.to_d + historical_sum(historical, :federal_income_tax)
    ss_tax = sums&.ss_tax.to_d + historical_sum(historical, :social_security_tax)
    medicare_tax = sums&.medicare_tax.to_d + historical_sum(historical, :medicare_tax)
    retirement = aggregated_retirement.fetch(employee.id, {})
    current_balance_id = current_historical_balance_ids[employee.id] if include_historical
    reviewed_historical = historical.each_with_object({ retirement: 0.to_d, roth_retirement: 0.to_d }) do |balance, totals|
      review = balance.id == current_balance_id ? nil : {}
      projected = HistoricalRetirementProjection.new(employee: employee, tax_year: year, balance: balance, review: review).totals(strict: true)
      totals.each_key { |key| totals[key] += projected.fetch(key) }
    end
    retirement_total = retirement[:retirement].to_d + reviewed_historical[:retirement]
    roth_retirement_total = retirement[:roth_retirement].to_d + reviewed_historical[:roth_retirement]
    non_taxable_total = sums&.non_taxable_total.to_d + historical_sum(historical, :non_taxable_pay)
    wage_values = year_end_wages.fetch(employee.id, {})
    rebuild_ss = wage_values[:benefit_item_count].to_i.positive?
    ss_wages_base = wage_values[rebuild_ss ? :uncapped_ss_wages : :ss_wages].to_d + historical_sum(historical, :social_security_taxable_wages)
    ss_tips_base = wage_values[rebuild_ss ? :uncapped_ss_tips : :ss_tips].to_d + historical_sum(historical, :social_security_taxable_tips)
    medicare_wages_base = year_end_wages.dig(employee.id, :medicare).to_d + historical_sum(historical, :medicare_taxable_wages)
    box12_resolution = resolve_box12_for(employee, historical)
    cash_tips_total = box12_resolution[:cash_tips_total]
    qualified_overtime_total = box12_resolution[:qualified_overtime_total]

    if reported_tips > gross_pay
      Rails.logger.warn(
        "[W2GuAggregator] employee=#{employee.id} reported_tips=#{reported_tips} exceed gross_pay=#{gross_pay}; " \
        "clamping wages_only to zero for SS wage-base allocation"
      )
    end
    # Historical bridge wages already exclude pre-tax deductions and non-taxable pay.
    historical_box1 = historical.sum(0.to_d) do |balance|
      balance.fit_taxable_wages.to_d
    end
    box1 = (year_end_wages.fetch(employee.id, {}).fetch(:box1, 0.to_d) + historical_box1).round(2)

    # W-2 convention: allocate SS wage base to Box 3 (wages) first,
    # then Box 7 (tips) gets any remaining SS wage-base room.
    box3 = [ ss_wages_base, ss_wage_base ].min.round(2)
    remaining_ss_base = [ ss_wage_base - box3, 0.to_d ].max
    box7 = [ ss_tips_base, remaining_ss_base ].min.round(2)

    # Box 5 includes tips and 401(k), but excludes FICA-exempt benefits.
    box5 = medicare_wages_base.round(2)

    # Box 12: Coded entries for retirement contributions
    box12 = build_box12(retirement_total, roth_retirement_total, cash_tips_total, qualified_overtime_total)
    box14b_resolution = resolve_box14b_for(
      employee,
      tipped_work_ranges: box12_resolution[:tipped_work_ranges],
      has_tips: cash_tips_total.positive? || box12_resolution[:missing_tip_classification]
    )
    tipped_occupation_codes = box14b_resolution[:codes]

    # Box 13: Checkboxes
    has_retirement_plan = retirement_total.positive? || roth_retirement_total.positive? ||
      employee.retirement_rate.to_d > 0 || employee.roth_retirement_rate.to_d > 0

    {
      employee_id: employee.id,
      employee_name: employee.full_name,
      employee_ssn_last4: employee.ssn_last_four,
      employee_address: employee.full_address,

      box1_wages_tips_other_comp: box1,
      box2_federal_income_tax_withheld: withholding_tax.round(2),
      box3_social_security_wages: box3,
      box4_social_security_tax_withheld: ss_tax.round(2),
      box5_medicare_wages_tips: box5,
      box6_medicare_tax_withheld: medicare_tax.round(2),
      box7_social_security_tips: box7,
      reported_tips_total: reported_tips.round(2),
      box7_limited_by_wage_base: reported_tips.positive? && box7 < reported_tips,

      # Box 12: Coded amounts (D=401k, AA=Roth 401k)
      box12: box12,
      box14b_tipped_occupation_codes: self.class.box14b_codes(tipped_occupation_codes),
      excess_box14b_tipped_occupation_codes: tipped_occupation_codes.length > 2,
      missing_box14b_occupation_code: box14b_resolution[:missing],

      # Box 13: Checkboxes
      box13_retirement_plan: has_retirement_plan,
      box13_statutory_employee: false,
      box13_third_party_sick_pay: false,

      # Non-taxable pay (informational)
      non_taxable_total: non_taxable_total.round(2),

      source_summary: {
        cornerstone_payroll_item_count: sums&.payroll_item_count.to_i,
        quickbooks_bridge_balance_count: historical.length
      },

      rebuild_ss: rebuild_ss,
      missing_committed_tax_bases: sums&.missing_tax_base_count.to_i.positive?,
      inconsistent_fit_taxable_wages: year_end_wages.dig(employee.id, :inconsistent_fit_count).to_i.positive?,
      fica_withheld_on_section_125: year_end_wages.dig(employee.id, :fica_on_benefits_count).to_i.positive?,
      missing_tip_classification: box12_resolution[:missing_tip_classification],
      missing_qualified_overtime: box12_resolution[:missing_qualified_overtime],
      unresolved_tip_preview: box12_resolution[:unresolved_tip_preview],
      tip_wage_misclassification: box12_resolution[:tip_wage_misclassification],
      negative_box12_tp: cash_tips_total.negative?,
      negative_box12_tt: qualified_overtime_total.negative?,

      has_missing_ssn: !employee.valid_filing_ssn?,
      has_missing_address: missing_employee_address?(employee)
    }
  end

  def build_box12(retirement_total, roth_retirement_total, cash_tips_total, qualified_overtime_total)
    entries = []
    entries << { code: "D", description: "401(k) elective deferrals", amount: retirement_total.round(2) } if retirement_total > 0
    entries << { code: "AA", description: "Roth 401(k) contributions", amount: roth_retirement_total.round(2) } if roth_retirement_total > 0
    if year >= 2026
      # W-2 amount fields cannot report zero or negative annual values. Net-zero
      # totals require no entry; negative corrections are blocked by the
      # compliance issues below until the annual amount is corrected.
      entries << { code: "TP", description: "Cash tips reported to employer", amount: cash_tips_total.round(2) } if cash_tips_total.positive?
      entries << { code: "TT", description: "Qualified overtime compensation", amount: qualified_overtime_total.round(2) } if qualified_overtime_total.positive?
    end
    entries
  end

  def resolve_box14b_for(employee, tipped_work_ranges:, has_tips:)
    return { codes: [], missing: false } if year < 2026
    return { codes: self.class.tipped_occupation_codes(employee, year), missing: false } if tipped_work_ranges.empty? && !has_tips

    ranges = tipped_work_ranges.presence || [ year_range ]
    occupations = employee.employee_tipped_occupations.to_a
    codes = []
    uncovered = false

    ranges.each do |range|
      matching = occupations.select do |occupation|
        occupation.effective_from <= range.end && (occupation.effective_to.nil? || occupation.effective_to >= range.begin)
      end
      codes.concat(matching.map(&:occupation_code))
      uncovered = true unless self.class.range_covered_by_occupations?(matching, range)
    end

    unique_codes = codes.uniq.sort
    {
      codes: unique_codes,
      missing: uncovered || unique_codes.empty?
    }
  end

  def self.range_covered_by_occupations?(occupations, range)
    intervals = Array(occupations)
      .select { |occupation| occupation.effective_from <= range.end && (occupation.effective_to.nil? || occupation.effective_to >= range.begin) }
      .map { |occupation| [ [ occupation.effective_from, range.begin ].max, [ occupation.effective_to || range.end, range.end ].min ] }
      .sort_by(&:first)
    return false if intervals.empty? || intervals.first[0] > range.begin

    covered_through = intervals.first[1]
    intervals.drop(1).each do |start_date, end_date|
      return false if start_date > covered_through + 1.day

      covered_through = [ covered_through, end_date ].max
    end
    covered_through >= range.end
  end

  def tipped_occupation_codes_for(employee)
    self.class.tipped_occupation_codes(employee, year)
  end

  # The employee's Treasury tipped occupation codes in effect during year,
  # sorted. Box 14b prints two of them: see box14b_codes.
  def self.tipped_occupation_codes(employee, year)
    return [] if year < 2026

    range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
    employee.employee_tipped_occupations
            .select { |occupation| occupation.effective_from <= range.end && (occupation.effective_to.nil? || occupation.effective_to >= range.begin) }
            .map(&:occupation_code)
            .uniq
            .sort
  end

  # The two codes Box 14b shows. The IRS General Instructions for Forms W-2
  # and W-3 allow any two when tips came from more than two occupations, but
  # when any tips came from a nonqualifying occupation, "000" must be one of
  # them.
  def self.box14b_codes(codes)
    codes = Array(codes).uniq
    return codes if codes.length <= BOX14B_CODE_LIMIT
    return codes.first(BOX14B_CODE_LIMIT) unless codes.include?(NONQUALIFYING_OCCUPATION_CODE)

    [ NONQUALIFYING_OCCUPATION_CODE, *(codes - [ NONQUALIFYING_OCCUPATION_CODE ]).first(BOX14B_CODE_LIMIT - 1) ]
  end

  def compliance_issues(rows)
    issues = []
    issues << "Employer EIN is missing" if company.ein.blank?
    issues << "Employer address is missing" if missing_employer_address?

    missing_ssn = rows.select { |r| r[:has_missing_ssn] }
    issues << "#{missing_ssn.count} employee(s) missing SSN" if missing_ssn.any?

    missing_employee_address = rows.count { |r| r[:has_missing_address] }
    issues << "#{missing_employee_address} employee(s) missing address" if missing_employee_address.positive?

    missing_bases = rows.count { |r| r[:missing_committed_tax_bases] }
    issues << "#{missing_bases} employee(s) have legacy payroll rows without committed taxable wage bases" if missing_bases.positive?

    fica_on_benefits = rows.count { |row| row[:fica_withheld_on_section_125] }
    if fica_on_benefits.positive?
      issues << "#{fica_on_benefits} employee(s) had Social Security and Medicare withheld on Section 125 benefits. " \
                "Correct those paychecks (refund the employee and file a 941-X) before filing W-2s"
    end

    inconsistent_fit = rows.count { |row| row[:inconsistent_fit_taxable_wages] }
    issues << "#{inconsistent_fit} employee(s) have stored FIT wages inconsistent with saved paycheck components; year-end wages use saved components" if inconsistent_fit.positive?

    if year >= 2026
      missing_tip_classification = rows.count { |r| r[:missing_tip_classification] }
      issues << "#{missing_tip_classification} employee(s) have reported tips without 2026 cash-tip classification" if missing_tip_classification.positive?

      missing_qualified_overtime = rows.count { |r| r[:missing_qualified_overtime] }
      issues << "#{missing_qualified_overtime} employee(s) have overtime without stored qualified-overtime compensation" if missing_qualified_overtime.positive?

      tip_wage_misclassified = rows.count { |r| r[:tip_wage_misclassification] }
      if tip_wage_misclassified.positive?
        issues << "#{tip_wage_misclassified} employee(s) have amounts booked as tips (Box 7) that were reviewed as mandatory service charges or non-tip wages; wage vs tip correction needed before filing"
      end

      negative_tp = rows.count { |row| row[:negative_box12_tp] }
      issues << "#{negative_tp} employee(s) have negative annual cash tips; Box 12 TP is blocked pending correction review" if negative_tp.positive?

      negative_tt = rows.count { |row| row[:negative_box12_tt] }
      issues << "#{negative_tt} employee(s) have negative annual qualified overtime; Box 12 TT is blocked pending correction review" if negative_tt.positive?

      missing_occupation_codes = rows.count do |row|
        has_tp = Array(row[:box12]).any? { |entry| entry[:code] == "TP" && entry[:amount].to_d.positive? }
        row[:missing_box14b_occupation_code] || ((row[:reported_tips_total].to_d.positive? || has_tp) && row[:box14b_tipped_occupation_codes].blank?)
      end
      issues << "#{missing_occupation_codes} tipped employee(s) missing Treasury tipped occupation code" if missing_occupation_codes.positive?

      excess_occupation_codes = rows.count { |row| row[:excess_box14b_tipped_occupation_codes] }
      if excess_occupation_codes.positive?
        issues << "#{excess_occupation_codes} employee(s) received tips in more than two occupations; Box 14b shows two codes, as the IRS allows. Confirm them before filing"
      end
    end

    issues
  end

  def ss_wage_base
    @ss_wage_base ||= self.class.ss_wage_base_for(year)
  end

  def historical_source
    @historical_source ||= HistoricalPayrollFilingSource.new(company)
  end

  def locked_historical_imports?
    company.historical_import_batches
      .joins(:historical_paychecks)
      .where(status: "locked", historical_paychecks: { pay_date: year_range })
      .exists?
  end

  def historical_balances
    @historical_balances ||= include_historical ? historical_source.annual_balances(year) : []
  end

  def historical_balances_by_employee
    @historical_balances_by_employee ||= historical_balances.group_by(&:employee_id)
  end

  # Employee#applied_historical_ytd_balance for every employee with imported
  # history, in one query: the latest applied balance by through date, then
  # bridge applied time and id.
  def current_historical_balance_ids
    @current_historical_balance_ids ||= if historical_balances_by_employee.empty?
      {}
    else
      HistoricalEmployeeYtdBalance
        .joins(:historical_ytd_bridge)
        .where(employee_id: historical_balances_by_employee.keys, tax_year: year, historical_ytd_bridges: { status: "applied" })
        .order(
          "historical_employee_ytd_balances.employee_id",
          through_pay_date: :desc,
          "historical_ytd_bridges.applied_at" => :desc,
          "historical_ytd_bridges.id" => :desc,
          id: :desc
        )
        .pluck(Arel.sql("DISTINCT ON (historical_employee_ytd_balances.employee_id) historical_employee_ytd_balances.employee_id"),
          "historical_employee_ytd_balances.id")
        .to_h
    end
  end

  def historical_sum(balances, field)
    balances.sum(0.to_d) { |balance| balance.public_send(field).to_d }
  end

  def historical_overtime?(balances)
    balances.any? { |balance| YearEnd::Box12SourceEvidence.historical_balance_overtime?(balance) }
  end

  def source_summary
    systems = include_historical ? historical_source.source_systems(range: year_range) : []
    {
      mode: HistoricalPayrollFilingSource.summary_mode(include_historical, systems),
      **(systems.include?("prior_provider") ? { historical_source_systems: systems } : {}),
      cornerstone: {
        payroll_item_count: aggregated_items.values.sum { |item| item.payroll_item_count.to_i }
      },
      quickbooks: {
        included: include_historical,
        bridge_balance_count: historical_balances.length,
        opening_summary_count_included_via_bridge: include_historical ? historical_source.opening_summary_count(range: year_range) : 0
      }
    }
  end

  def historical_caveats
    return [] unless include_historical

    label = historical_source.source_systems(range: year_range).include?("prior_provider") ? "Historical" : "QuickBooks"
    [
      "#{label} values come from the latest applied historical YTD bridge for each locked import and are not recalculated by Cornerstone.",
      "Historical opening summaries and reviewed adjustments are included through the bridge exactly once; raw historical paychecks are not added again.",
      "QuickBooks history does not classify 2026 cash tips or qualified overtime for W-2 Box 12; affected employees remain flagged for review."
    ]
  end

  def missing_employer_address?
    company.address_line1.blank? || company.city.blank? || company.state.blank? || company.zip.blank?
  end

  def missing_employee_address?(employee)
    employee.address_line1.blank? || employee.city.blank? || employee.state.blank? || employee.zip.blank?
  end
end
