# frozen_string_literal: true

# Base PayrollCalculator with Strategy Pattern
#
# Usage:
#   calculator = PayrollCalculator.for(employee, payroll_item)
#   calculator.calculate
#
# This is a port from the leon-tax-calculator codebase with enhancements:
# - Uses GuamTaxCalculatorV2 (annual tax config)
# - SS wage base cap
# - Additional Medicare Tax
# - Itemized deduction tracking (payroll_item_deductions)
# - Earnings breakdown (payroll_item_earnings)
# - Loan balance tracking (employee_loans)
# - Employer retirement match
#
class PayrollCalculator
  attr_reader :employee, :payroll_item
  # Scheduled-loan lines worked out by this calculation, saved by
  # PayrollItem#calculate! once the paycheck has an id (nil for a historical
  # recalculation, which never consults the schedule).
  attr_reader :loan_schedule_lines

  def self.for(employee, payroll_item, employment_type: nil, calculation_context: nil, annual_fica_context: nil, preserve_entered_pay_rates: false)
    AnnualTaxConfig.require_verified!(payroll_item.pay_period.pay_date.year, lock: true) if calculation_context.blank?
    TimeTracking::SourceEarningsConservation.validate!(payroll_item, employee: employee)
    employment_type ||= if calculation_context.present? || payroll_item.timekeeping_source == "correction_reference"
      PayrollCalculationContext.employee_value(calculation_context, :employment_type) || payroll_item.employment_type
    else
      employee.payroll_compensation_on(payroll_item.pay_period.end_date).employment_type
    end
    case employment_type
    when "hourly"
      HourlyPayrollCalculator.new(employee, payroll_item, calculation_context: calculation_context, annual_fica_context: annual_fica_context, preserve_entered_pay_rates: preserve_entered_pay_rates)
    when "salary"
      SalaryPayrollCalculator.new(employee, payroll_item, calculation_context: calculation_context, annual_fica_context: annual_fica_context, preserve_entered_pay_rates: preserve_entered_pay_rates)
    when "contractor"
      ContractorPayrollCalculator.new(employee, payroll_item, calculation_context: calculation_context, annual_fica_context: annual_fica_context, preserve_entered_pay_rates: preserve_entered_pay_rates)
    else
      raise ArgumentError, "Unknown employment type: #{employment_type}"
    end
  end

  def initialize(employee, payroll_item, calculation_context: nil, annual_fica_context: nil, preserve_entered_pay_rates: false)
    @employee = employee
    @payroll_item = payroll_item
    @calculation_context = calculation_context&.deep_stringify_keys
    @annual_fica_context = annual_fica_context
    @preserve_entered_pay_rates = preserve_entered_pay_rates == true
  end

  def calculate
    raise NotImplementedError, "Subclasses must implement #calculate"
  end

  # Certified lines worked out by this calculation, saved by
  # PayrollItem#calculate! (docs/certified-payroll/CALCULATION_DESIGN.md §1.7):
  # empty on a live calculation that didn't delegate, so old lines go; nil for
  # a historical recalculation, which never touches lines.
  def certified_lines
    return @certified_lines if defined?(@certified_lines)

    historical_calculation? ? nil : []
  end

  def certified_payroll
    @certified_payroll ||= CertifiedPayroll::PaycheckCalculation.new(calculator: self, payroll_item: payroll_item, employee: employee,
      historical: historical_calculation?)
  end

  # schedule_lines: { loan_id => saved line } that commit step 1 checked for
  # this paycheck (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5 steps 3-4).
  def apply_loan_payments!(actor: nil, schedule_lines: nil)
    PayrollLoanConfigurationGuard.validate!(employee: employee, payroll_item: payroll_item, schedule_lines: schedule_lines)
    ApplicationRecord.transaction { process_loan_payments(actor: actor, schedule_lines: schedule_lines) }
  end

  protected

  def tax_calculator
    @tax_calculator ||= begin
      if historical_calculation?
        return snapshotted_tax_calculator
      end

      AnnualTaxConfig.require_verified!(pay_period.pay_date.year)
      config = AnnualTaxConfig.current(pay_period.pay_date.year)

      if config.present?
        GuamTaxCalculatorV2.new(
          tax_year: pay_period.pay_date.year,
          filing_status: employee_value(:filing_status),
          pay_frequency: employee_value(:pay_frequency),
          allowances: employee_value(:allowances),
          w4_step2_multiple_jobs: employee_value(:w4_step2_multiple_jobs),
          w4_step4a_other_income: employee_value(:w4_step4a_other_income),
          w4_step4b_deductions: employee_value(:w4_step4b_deductions),
          w4_form_version: employee_value(:w4_form_version),
          withholding_exempt: w4_withholding_exempt?
        )
      else
        GuamTaxCalculator.new(
          tax_year: pay_period.pay_date.year,
          filing_status: employee_value(:filing_status),
          pay_frequency: employee_value(:pay_frequency),
          allowances: employee_value(:allowances),
          withholding_exempt: w4_withholding_exempt?
        )
      end
    end
  end

  def pay_period
    @pay_period ||= payroll_item.pay_period
  end

  # Tips already paid directly to the employee still have to be included in
  # taxable/reported tips before being offset from the paycheck. If an operator
  # enters only "tips paid out," promote that amount into reported_tips so gross
  # wages, FIT, FICA, W-2GU, and quarterly reports do not understate tips.
  def normalize_tips_paid_out_into_reported_tips!
    return if payroll_item.correction_entry?

    tips_paid_out = BigDecimal(payroll_item.tips_paid_out.to_s.presence || "0")
    reported_tips = BigDecimal(payroll_item.reported_tips.to_s.presence || "0")
    return unless tips_paid_out.positive? && reported_tips < tips_paid_out

    payroll_item.reported_tips = tips_paid_out.round(2)
  rescue ArgumentError
    nil
  end

  def ytd_gross_before
    ytd_before_totals[:gross_pay]
  end

  def ytd_ss_before
    ytd_before_totals[:social_security_tax]
  end

  def ytd_ss_taxable_wages_before
    ytd_before_totals[:social_security_taxable_total]
  end

  def ytd_medicare_wages_before
    ytd_before_totals[:medicare_taxable_wages]
  end

  def taxable_wages_for_withholding
    pre_tax_ded = pre_tax_employee_deductions_total
    if worksheet_1a_withholding?
      pre_tax_fields = payroll_item.pre_tax_payroll_field_entries_total.to_d.round(2)
      return worksheet_1a_taxable_wages(pre_tax_ded.to_d.round(2) + pre_tax_fields)
    end

    [
      payroll_item.gross_pay.to_f - payroll_item.retirement_payment.to_f - pre_tax_ded - pre_tax_payroll_adjustments_total - payroll_item.pre_tax_payroll_field_entries_total,
      0.0
    ].max
  end

  def worksheet_1a_withholding?
    pay_period.pay_date.year > AnnualTaxConfig::LAST_LEGACY_WITHHOLDING_YEAR &&
      tax_calculator.is_a?(GuamTaxCalculatorV2) && tax_calculator.worksheet_1a?
  end

  def worksheet_1a_taxable_wages(pre_tax_deductions)
    # Normalize Float-backed totals before subtracting, so binary rounding
    # cannot move exact half-cent withholding below the rounding boundary.
    taxable = payroll_item.gross_pay.to_d - payroll_item.retirement_payment.to_d - pre_tax_deductions -
      pre_tax_payroll_adjustments_total.to_d.round(2)
    [ taxable, 0.to_d ].max
  end

  def calculate_taxes(withholding_gross: payroll_item.gross_pay)
    tax_args = {
      gross_pay: payroll_item.gross_pay,
      ytd_gross: ytd_gross_before,
      ytd_ss_tax: ytd_ss_before,
      withholding_gross: withholding_gross,
      reported_tips: payroll_item.cash_tips_reported.to_f,
      ytd_ss_taxable_wages: ytd_ss_taxable_wages_before,
      ytd_medicare_wages: ytd_medicare_wages_before
    }
    if tax_calculator.method(:calculate).parameters.any? { |type, name| [ :key, :keyreq ].include?(type) && name == :w4_dependent_credit }
      credit = employee_value(:w4_dependent_credit)
      tax_args[:w4_dependent_credit] = tax_calculator.is_a?(GuamTaxCalculatorV2) && tax_calculator.worksheet_1a? ? credit.to_d : credit.to_f
    end

    taxes = tax_calculator.calculate(**tax_args)
    unless historical_calculation?
      taxes.merge!(annual_fica_context.increment(
        wages_delta: payroll_item.gross_pay, tips_delta: payroll_item.cash_tips_reported,
        rules: tax_calculator.rule_snapshot, current_item: payroll_item
      ).transform_keys { |key| { social_security_tax: :social_security,
        employer_social_security_tax: :employer_social_security, medicare_tax: :medicare,
        employer_medicare_tax: :employer_medicare, additional_medicare_tax: :additional_medicare }.fetch(key, key) })
    end

    calculated_withholding = taxes[:withholding].to_f
    @supplemental_withholding = supplemental_withholding_result(withholding_gross, tax_args[:w4_dependent_credit] || 0)
    calculated_withholding = @supplemental_withholding.withholding.to_f if @supplemental_withholding
    validate_exempt_withholding_inputs!
    if payroll_item.withholding_tax_override.present?
      payroll_item.withholding_tax = payroll_item.withholding_tax_override.to_f
    else
      payroll_item.withholding_tax = [ calculated_withholding + payroll_item.withholding_tax_adjustment.to_f, 0 ].max
    end
    validate_mandatory_supplemental_floor!
    payroll_item.social_security_tax = taxes[:social_security]
    payroll_item.medicare_tax = taxes[:medicare]

    payroll_item.employer_social_security_tax = taxes[:employer_social_security]
    payroll_item.employer_medicare_tax = taxes[:employer_medicare]
    payroll_item.additional_medicare_tax = taxes[:additional_medicare]
    payroll_item.fit_taxable_wages = taxes[:fit_taxable_wages]
    payroll_item.social_security_taxable_wages = taxes[:social_security_taxable_wages]
    payroll_item.social_security_taxable_tips = taxes[:social_security_taxable_tips]
    payroll_item.medicare_taxable_wages = taxes[:medicare_taxable_wages]
    payroll_item.additional_medicare_taxable_wages = taxes[:additional_medicare_taxable_wages]
    rule_snapshot = tax_calculator.rule_snapshot
    if historical_calculation?
      payroll_item.annual_tax_config_id = rule_snapshot["annual_tax_config_id"]
    else
      payroll_item.annual_tax_config = tax_calculator.respond_to?(:annual_config) ? tax_calculator.annual_config : nil
    end
    sync_additional_withholding_from_employee!
    payroll_item.tax_rule_snapshot = rule_snapshot.except(SupplementalWithholding::SNAPSHOT_KEY).merge(employee_w4_snapshot)
    payroll_item.tax_rule_snapshot["annual_fica_context"] = annual_fica_context.snapshot unless historical_calculation?
    payroll_item.tax_rule_snapshot[SupplementalWithholding::SNAPSHOT_KEY] = @supplemental_withholding.snapshot if @supplemental_withholding
  end

  # Bonus, commission, back-pay and off-cycle tips runs (and a regular-run
  # bonus over the $1M limit) use the supplemental wage rules. A historical
  # recalculation replays the saved method; one saved before those rules
  # keeps its original annualized withholding.
  def supplemental_withholding_result(withholding_gross, w4_dependent_credit)
    return unless tax_calculator.is_a?(GuamTaxCalculatorV2)

    saved = historical_calculation? ? SupplementalWithholding.snapshot_for(payroll_item) : nil
    SupplementalWithholding.new(
      payroll_item: payroll_item, employee: employee, pay_period: pay_period, tax_calculator: tax_calculator,
      withholding_wages: withholding_gross, w4_dependent_credit: w4_dependent_credit, exempt: w4_withholding_exempt?,
      historical_snapshot: saved, historical: historical_calculation?
    ).call
  end

  # Reg. 31.3402(g)-1(a)(2): withholding on supplemental wages over the
  # annual limit is mandatory, so an override or negative adjustment can't
  # take withholding below it.
  def validate_mandatory_supplemental_floor!
    floor = @supplemental_withholding&.mandatory_withholding.to_d
    return unless floor.positive?
    return if payroll_item.withholding_tax.to_d.round(2) >= floor

    raise ArgumentError, "#{employee.full_name}: income tax withholding can't be less than " \
      "#{ActiveSupport::NumberHelper.number_to_currency(floor)}, the mandatory withholding on supplemental wages over the annual limit. " \
      "Change the override or adjustment."
  end

  def capture_payroll_reporting_components!
    payroll_item.cash_tips_reported = payroll_item.reported_tips.to_d.round(2)
  end

  def calculate_retirement_contributions
    historical_snapshot = payroll_item.retirement_rule_snapshot.to_h.deep_symbolize_keys
    @retirement_engine = PayrollRetirementCalculation.new(
      employee: employee,
      payroll_item: payroll_item,
      ytd_before: ytd_before_totals,
      employee_deductions: employee_deductions_for_calculation,
      historical_election: historical_calculation? ? retirement_election_snapshot_for_historical_calculation : nil,
      historical_limit: historical_calculation? ? historical_snapshot[:annual_limit] : nil,
      historical_evidence: historical_calculation? ? historical_snapshot : nil,
      defer_additions: true,
      historical_mode: historical_calculation?,
      recurring_items_enabled: recurring_items_enabled?
    )
    @retirement_calculation = @retirement_engine.apply!
  end

  # Sum of pre-tax EmployeeDeduction amounts (e.g., fixed-dollar 401k contributions).
  # Called before tax calculation so these reduce the FIT withholding base.
  def calculate_base_gross_for_payroll_fields
    unless historical_calculation? || is_a?(ContractorPayrollCalculator) || !recurring_items_enabled?
      PayrollRetirementConfigurationGuard.new(employee: employee, payroll_item: payroll_item).validate!
    end
    @exclude_payroll_field_entry_totals = true
    calculate_gross_pay
  ensure
    @exclude_payroll_field_entry_totals = false
  end

  def sync_payroll_field_entries_after_base_gross
    restore_capped_payroll_field_entries!
    payroll_item.apply_default_payroll_field_entries_if_unset!(employee, assignments: payroll_field_assignments_for_calculation)
  end

  def sync_percentage_payroll_field_entries_after_final_gross
    payroll_item.refresh_percentage_payroll_field_entries_after_final_gross!(employee, assignments: payroll_field_assignments_for_calculation)
    apply_linked_loan_field_rules! unless historical_calculation?
  end

  def payroll_field_assignments_for_calculation
    @payroll_field_assignments_for_calculation ||= if historical_calculation?
      PayrollCalculationContext.payroll_field_assignments(@calculation_context)
    elsif recurring_items_enabled?
      payroll_item.active_payroll_field_assignments_for(employee).to_a
    else
      []
    end
  end

  def restore_capped_payroll_field_entries!
    payroll_item.payroll_field_entries_for_calculation.each do |entry|
      uncapped_amount = entry.metadata.is_a?(Hash) ? entry.metadata["uncapped_amount"] : nil
      next if uncapped_amount.blank?

      entry.amount = BigDecimal(uncapped_amount.to_s).round(2)
      entry.metadata = entry.metadata.except("uncapped_amount")
    rescue ArgumentError
      next
    end
  end

  def pre_tax_employee_deductions_total
    employee_deductions_for_calculation
      .reject { |ed| skip_employee_deduction?(ed.deduction_type) }
      .select { |ed| ed.deduction_type.active? && ed.deduction_type.pre_tax? }
      .sum { |ed| retirement_adjusted_deduction_amount(ed) }
  end

  # Apply all employee_deductions and record itemized PayrollItemDeduction records.
  # Also updates the aggregate fields (loan_payment, insurance_payment) for backward compat.
  def apply_employee_deductions
    # Restore the input before every calculation; capping only changes output.
    unless payroll_item.custom_columns_data.to_h.key?("requested_loan_deduction")
      payroll_item.loan_deduction = payroll_item.loan_deduction
    end
    payroll_item[:loan_deduction] = payroll_item.requested_loan_deduction
    payroll_item.payroll_item_deductions.clear
    payroll_item.floor_capped_loan_payments = {} unless historical_calculation?
    @built_in_employer_match_rows = {}

    aggregate_loan = 0.0
    aggregate_insurance = 0.0

    active_deductions = employee_deductions_for_calculation
    active_deductions.each do |ed|
      dt = ed.deduction_type
      next unless dt.active?
      next if skip_employee_deduction?(dt)

      amount = retirement_adjusted_deduction_amount(ed)
      loan = historical_calculation? ? nil : loan_for_deduction_type(dt.id)
      next if loan && payroll_item.named_loan_payments.key?(loan.id.to_s)
      if loan && LoanSchedules.applies?(loan)
        amount = loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: :scheduled,
          pay_period: pay_period, schedule_line: schedule_line_for(loan))
      elsif loan
        amount = loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: loan.payment_amount || amount)
      end
      next if amount.zero?

      payroll_item.payroll_item_deductions.build(
        company_id: pay_period.company_id,
        deduction_type: dt,
        employee_loan: loan,
        loan_schedule_snapshot: loan ? loan_schedule_snapshot(loan, default: true) : {},
        amount: amount,
        category: dt.category,
        label: dt.name,
        reporting_group: reporting_group_for_deduction_type(dt)
      )

      case dt.sub_category
      when "loan"
        aggregate_loan += amount
      when "insurance"
        aggregate_insurance += amount unless dt.employer_contribution?
      end
    end

    # Record employer retirement match as employer_contribution deductions
    if payroll_item.employer_retirement_match.to_f > 0
      @built_in_employer_match_rows[:employer_retirement_match] = record_employer_contribution(
        "401(k) Employer Match",
        payroll_item.employer_retirement_match,
        sub_category: "retirement",
        reporting_group: PayrollReportingGroups::GROUP_401K_PRE_TAX
      )
    end
    if payroll_item.employer_roth_retirement_match.to_f > 0
      @built_in_employer_match_rows[:employer_roth_retirement_match] = record_employer_contribution(
        "Roth 401(k) Employer Match",
        payroll_item.employer_roth_retirement_match,
        sub_category: "retirement",
        reporting_group: PayrollReportingGroups::GROUP_401K_AFTER_TAX
      )
    end

    record_payroll_field_employee_deductions
    apply_named_loan_repayments! unless historical_calculation?
    # Before the guard, so a collect run with a direct loan amount calculates (R2-S3).
    apply_scheduled_loan_collections! unless historical_calculation?
    unless historical_calculation?
      PayrollLoanConfigurationGuard.validate!(employee: employee, payroll_item: payroll_item, schedule_line_for: method(:schedule_line_for))
    end
    record_payroll_field_employer_contributions

    # Update aggregate fields for backward compatibility with existing code
    payroll_item.loan_payment = aggregate_loan
    payroll_item.insurance_payment = aggregate_insurance
  end

  # Process loan balance tracking for any loan-type deductions
  def process_loan_payments(actor: nil, schedule_lines: nil)
    recorded_loan_ids = Set.new
    payroll_item.payroll_item_deductions.select { |pid| pid.deduction_type&.loan? }.each do |pid|
      loan = pid.employee_loan || find_active_loan_for_deduction(pid)
      next unless loan
      raise ArgumentError, "A loan appears more than once on this paycheck; correct its repayment schedules and recalculate" unless recorded_loan_ids.add?(loan.id)

      payment = {
        amount: pid.amount,
        pay_period: pay_period,
        payroll_item: payroll_item,
        date: pay_period.pay_date,
        schedule_snapshot: pid.loan_schedule_snapshot,
        recorded_by: actor
      }
      payment[:schedule_line] = schedule_lines.to_h[loan.id] if LoanSchedules.applies?(loan)
      loan.record_payment!(**payment)
    end
  end

  def custom_earnings_total
    if line_rounded_earnings?
      total = Array(payroll_item.custom_earnings).sum(0.to_d) { |ce| PayrollEarningsRounding.line_amount(ce["amount"]) } +
        payroll_item.taxable_payroll_adjustments_total.to_d
      total += payroll_item.taxable_payroll_field_entries_total.to_d unless @exclude_payroll_field_entry_totals
      return total
    end
    total = Array(payroll_item.custom_earnings).sum { |ce| ce["amount"].to_f } +
      payroll_item.taxable_payroll_adjustments_total
    total += payroll_item.taxable_payroll_field_entries_total unless @exclude_payroll_field_entry_totals
    total
  end

  def custom_deductions_total
    payroll_item.custom_deductions_total + payroll_item.post_tax_payroll_adjustments_total
  end

  def pre_tax_payroll_adjustments_total
    payroll_item.pre_tax_payroll_adjustments_total
  end

  def non_taxable_additions_total
    payroll_item.non_taxable_pay.to_f +
      payroll_item.non_taxable_payroll_adjustments_total +
      payroll_item.non_taxable_payroll_field_entries_total
  end

  def record_payroll_field_employer_contributions
    payroll_item.payroll_field_entries_for_calculation.each do |entry|
      next unless entry.active? && entry.employer_contribution? && entry.amount.to_f.positive?

      deduction = payroll_item.payroll_item_deductions.build(
        company_id: pay_period.company_id,
        deduction_type: payroll_field_mirror_type(entry, "employer_contribution"), amount: entry.amount,
        category: "employer_contribution", label: entry.label, reporting_group: entry.reporting_group
      )
      PayrollComponentMirrors.record!(entry, deduction)
    end
  end

  def record_payroll_field_employee_deductions
    payroll_item.payroll_field_entries_for_calculation.each do |entry|
      next unless entry.active? && entry.kind == "deduction"
      unless entry.amount.to_f.positive? && !payroll_item.named_loan_payments.key?(entry.metadata.to_h["employee_loan_id"].to_s)
        forget_unmirrored_field_identity!(entry)
        next
      end
      next unless entry.tax_treatment.in?(%w[pre_tax_deduction post_tax_deduction])

      category = entry.tax_treatment == "pre_tax_deduction" ? "pre_tax" : "post_tax"
      deduction_type = payroll_field_mirror_type(entry, category)
      deduction = payroll_item.payroll_item_deductions.build(
        company_id: pay_period.company_id,
        deduction_type: deduction_type,
        amount: entry.amount,
        category: category,
        label: entry.label,
        reporting_group: entry.reporting_group,
        employee_loan_id: historical_calculation? ? nil : entry.metadata&.fetch("employee_loan_id", nil),
        loan_schedule_snapshot: historical_calculation? ? {} : (entry.metadata || {}).fetch("loan_schedule_snapshot", {})
      )
      PayrollComponentMirrors.record!(entry, deduction)
    end
  end

  # A field entry left unmirrored by this calculation (a named loan override
  # withholds its loan instead, or its amount is zero) must not keep the mirror
  # identity from an earlier pass: the deduction it names no longer exists, and
  # mirror resolution would treat the paycheck as ambiguous history. Historical
  # recalculations keep the saved identity, which they read to rebuild mirrors.
  def forget_unmirrored_field_identity!(entry)
    return if historical_calculation?
    return unless entry.metadata.to_h.key?(PayrollComponentMirrors::IDENTITY_KEY)

    entry.metadata = entry.metadata.except(PayrollComponentMirrors::IDENTITY_KEY)
  end

  def payroll_field_mirror_type(entry, category)
    identity = entry.metadata.to_h[PayrollComponentMirrors::IDENTITY_KEY]
    if historical_calculation? && identity&.fetch("version", nil) == 1
      return (payroll_item.company || pay_period.company).deduction_types.find(identity.fetch("deduction_type_id"))
    end
    label = entry.label
    shared_label = payroll_item.payroll_field_entries_for_calculation.count do |field|
      field.active? && field.label == entry.label && field.tax_treatment == entry.tax_treatment
    end > 1
    if shared_label
      source_id = entry.payroll_field_definition_id || Digest::SHA256.hexdigest(
        entry.attributes.slice("label", "kind", "tax_treatment", "category", "employee_paid", "employer_paid", "reporting_group", "source").to_json
      ).first(12)
      label = "#{label} [field #{source_id}]"
    end
    find_or_create_payroll_field_deduction_type(label, category: category, sub_category: entry.category,
      reporting_group: entry.reporting_group, entry: entry)
  end

  def apply_named_loan_repayments!
    NamedPayrollLoanInput.validate!(payroll_item, schedule_line_for: method(:schedule_line_for))
    payroll_item.named_loan_payments.each do |id, requested|
      loan = employee.employee_loans.find(id)
      amount = if LoanSchedules.applies?(loan)
        loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: requested, pay_period: pay_period,
          schedule_line: schedule_line_for(loan))
      else
        loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: requested)
      end
      next unless amount.positive?
      type = loan.deduction_type || find_or_create_payroll_field_deduction_type(loan.name,
        category: "post_tax", sub_category: "loan", reporting_group: nil)
      unless type.active? && type.post_tax? && type.loan?
        raise ArgumentError, "#{loan.name}: linked loan deduction must be active and post-tax"
      end
      payroll_item.payroll_item_deductions.build(company_id: pay_period.company_id, deduction_type: type, employee_loan: loan,
        amount: amount, category: "post_tax", label: loan.name,
        loan_schedule_snapshot: loan_schedule_snapshot(loan, default: false))
    end
  end

  # §5.3 step 3 (B1): on a run with "collect carried loan amounts", each
  # eligible scheduled loan with a carry and no row yet is collected the way a
  # worksheet amount is, even with recurring items off. An explicit worksheet
  # amount stays the override (lower it, or 0 to skip).
  def apply_scheduled_loan_collections!
    return if scheduled_loans.empty? || schedule_context.slot[:status] != "collect_only"

    explicit = payroll_item.named_loan_payments.to_h
    scheduled_loans.each do |loan|
      next if explicit.key?(loan.id.to_s)
      next if payroll_item.payroll_item_deductions.any? { |row| row.employee_loan_id == loan.id }

      line = schedule_line_for(loan)
      next unless line&.collect_only? && line.target.positive?

      type = loan.deduction_type || find_or_create_payroll_field_deduction_type(loan.name,
        category: "post_tax", sub_category: "loan", reporting_group: nil)
      unless type.active? && type.post_tax? && type.loan?
        raise ArgumentError, "#{loan.name}: linked loan deduction must be active and post-tax"
      end
      payroll_item.payroll_item_deductions.build(company_id: pay_period.company_id, deduction_type: type, employee_loan: loan,
        amount: line.target, category: "post_tax", label: loan.name,
        loan_schedule_snapshot: loan_schedule_snapshot(loan, default: true))
    end
  end

  def calculate_totals
    payroll_item.total_additions = (
      payroll_item.reported_tips.to_f +
      payroll_item.service_charge_wages.to_f +
      payroll_item.bonus.to_f +
      custom_earnings_total +
      non_taxable_additions_total
    ).round(2)

    itemized_pre_tax = 0.0
    itemized_post_tax = 0.0
    itemized_loan_payment = 0.0

    payroll_item.payroll_item_deductions.each do |deduction|
      amount = deduction.amount.to_f

      if deduction.post_tax?
        itemized_post_tax += amount
        itemized_loan_payment += amount if deduction.deduction_type&.loan?
      elsif deduction.pre_tax?
        itemized_pre_tax += amount
      end
    end

    direct_loan_payment = 0.0

    # The direct worksheet amount is a separate one-time deduction. Named loan
    # fields and employee deductions remain independently payable on this check.
    if payroll_item.loan_deduction.to_f > 0
      direct_loan_payment = payroll_item.loan_deduction.to_f
    end

    has_itemized_deductions = payroll_item.payroll_item_deductions.any?
    if direct_loan_payment.positive? || has_itemized_deductions
      payroll_item.loan_payment = (itemized_loan_payment + direct_loan_payment).round(2)
    end

    # Total deductions: taxes + pre-tax retirement + pre-tax deductions + post-tax deductions
    legacy_insurance_payment = has_itemized_deductions ? 0.0 : payroll_item.insurance_payment.to_f

    post_tax_deductions = if has_itemized_deductions
      itemized_post_tax + direct_loan_payment
    else
      payroll_item.loan_payment.to_f + legacy_insurance_payment
    end

    payroll_item.total_deductions = (
      payroll_item.withholding_tax.to_f +
      payroll_item.social_security_tax.to_f +
      payroll_item.medicare_tax.to_f +
      payroll_item.additional_withholding.to_f +
      payroll_item.retirement_payment.to_f +
      payroll_item.roth_retirement_payment.to_f +
      itemized_pre_tax +
      pre_tax_payroll_adjustments_total +
      post_tax_deductions +
      custom_deductions_total +
      payroll_item.tips_paid_out.to_f
    ).round(2)

    cap_additional_withholding_to_available_pay!
  end

  def calculate_net_pay
    @floor_cut_loan_amounts = {}
    reconcile_available_pay!
    record_floor_capped_loans! unless historical_calculation?
    @retirement_engine&.reconcile_final!
    sync_final_employer_match_rows!

    payroll_item.net_pay = (
      payroll_item.gross_pay -
      payroll_item.total_deductions +
      non_taxable_additions_total
    ).round(2)
    payroll_item.net_pay = 0.0 if payroll_item.net_pay.negative? && !payroll_item.correction_entry?
    collect_loan_schedule_lines! unless historical_calculation?
  end

  def reconcile_available_pay!
    return if payroll_item.correction_entry?

    32.times do
      available = (payroll_item.gross_pay.to_d + non_taxable_additions_total.to_d).round(2)
      break if payroll_item.total_deductions.to_d <= available

      before = payroll_item.total_deductions.to_d
      cap_deductions_to_available_pay!
      if @retirement_engine
        itemized_pre_tax = payroll_item.payroll_item_deductions.select(&:pre_tax?).sum { |row| row.amount.to_d }
        withholding_gross = if worksheet_1a_withholding?
          # The saved deduction rows already include mirrored payroll fields.
          worksheet_1a_taxable_wages(itemized_pre_tax)
        else
          [ payroll_item.gross_pay.to_d - payroll_item.retirement_payment.to_d -
            itemized_pre_tax - pre_tax_payroll_adjustments_total.to_d, 0.to_d ].max
        end
        calculate_taxes(withholding_gross: withholding_gross)
      end
      calculate_totals
      if payroll_item.total_deductions.to_d >= before && payroll_item.total_deductions.to_d > available
        raise ArgumentError, "Mandatory taxes and payments exceed the paycheck's available cash. Review the paycheck and any already-paid tips; taxes cannot be silently reduced."
      end
    end
    available = (payroll_item.gross_pay.to_d + non_taxable_additions_total.to_d).round(2)
    if payroll_item.total_deductions.to_d > available
      raise ArgumentError, "This paycheck could not reconcile deductions and withholding to available cash. Review the contribution and payment amounts before processing."
    end
  end

  def sync_final_employer_match_rows!
    # Labels are reusable payroll configuration, not source identities. Update
    # only the exact rows created for this calculator's built-in contributions.
    @built_in_employer_match_rows.to_h.each do |field, row|
      row.amount = payroll_item.public_send(field)
    end
  end

  def update_ytd_on_item
    ytd = ytd_before_totals
    retirement_totals = PayrollRetirementTotals.for_item(payroll_item)

    payroll_item.ytd_gross = ytd[:gross_pay].to_f + payroll_item.gross_pay.to_f
    payroll_item.ytd_net = ytd[:net_pay].to_f + payroll_item.net_pay.to_f
    payroll_item.ytd_withholding_tax = ytd[:withholding_tax].to_f + payroll_item.withholding_tax.to_f
    payroll_item.ytd_social_security_tax = ytd[:social_security_tax].to_f + payroll_item.social_security_tax.to_f
    payroll_item.ytd_medicare_tax = ytd[:medicare_tax].to_f + payroll_item.medicare_tax.to_f
    payroll_item.ytd_retirement = ytd[:retirement].to_d + retirement_totals[:retirement]
    payroll_item.ytd_roth_retirement = ytd[:roth_retirement].to_d + retirement_totals[:roth_retirement]
  end

  private

  def employee_w4_snapshot
    {
      "w4" => {
        "election_id" => w4_election_for_calculation&.id,
        "election_source" => w4_election_for_calculation&.source,
        "form_version" => employee_value(:w4_form_version),
        "effective_on" => employee_value(:w4_effective_on)&.to_date&.iso8601,
        "signed_on" => employee_value(:w4_signed_on)&.to_date&.iso8601,
        "source_reference" => employee_value(:w4_source_reference),
        "filing_status_entered" => employee_value(:filing_status),
        "filing_status_normalized" => FilingStatusConfig.normalize(employee_value(:filing_status)),
        "step2_multiple_jobs" => employee_value(:w4_step2_multiple_jobs),
        "step3_dependent_credit" => employee_value(:w4_dependent_credit).to_f,
        "step4a_other_income" => employee_value(:w4_step4a_other_income).to_f,
        "step4b_deductions" => employee_value(:w4_step4b_deductions).to_f,
        "step4c_extra_withholding" => payroll_item.additional_withholding.to_f,
        "step4c_configured_extra_withholding" => employee_value(:additional_withholding).to_f,
        "step4c_override" => payroll_item.additional_withholding_override&.to_f,
        "legacy_allowances" => employee_value(:allowances)
      }.merge(w4_engine_flags, w4_election_for_calculation&.derived_letter_provenance || {})
    }
  end

  # Recorded only when true, so elections that claim neither status keep
  # their existing snapshots and fingerprints.
  def w4_engine_flags
    if historical_calculation?
      EmployeeW4Election::ENGINE_FLAGS.select { |flag| PayrollCalculationContext.employee_value(@calculation_context, flag) == true }.index_with(true)
    else
      w4_election_for_calculation&.engine_flags || {}
    end
  end

  def w4_withholding_exempt?
    w4_engine_flags["withholding_exempt"] == true
  end

  # An exempt employee has no income tax withheld. An item amount that would
  # withhold some needs a new W-4 instead (digital W-4 plan, section 9).
  def validate_exempt_withholding_inputs!
    return unless w4_withholding_exempt?

    amounts = [ payroll_item.withholding_tax_override, payroll_item.withholding_tax_adjustment, payroll_item.additional_withholding_override ]
    return if amounts.all? { |amount| amount.blank? || amount.to_d.zero? }

    raise ArgumentError, "#{employee.full_name} claimed exempt. To withhold income tax they need a new W-4."
  end

  def annual_fica_context
    @annual_fica_context ||= EmployeeYearFicaContext.new(employee: employee, year: pay_period.pay_date.year,
      excluding_pay_period_id: pay_period.id)
  end

  def ytd_before_totals
    @ytd_before_totals ||= employee.ytd_totals_before(
      year: pay_period.pay_date.year,
      pay_date: pay_period.pay_date,
      pay_period_id: pay_period.id
    )
  end

  def find_or_create_payroll_field_deduction_type(label, category:, sub_category: "other", reporting_group: nil, entry: nil)
    company = payroll_item.company || pay_period.company
    sub_category = DeductionType::SUB_CATEGORIES.include?(sub_category.to_s) ? sub_category.to_s : "other"
    normalized_group = PayrollReportingGroups.normalize(reporting_group)
    name = payroll_field_deduction_type_name(label, category, company: company)
    existing = company.deduction_types.find_by(name: name, category: category)
    if existing
      existing.update!(reporting_group: normalized_group) if normalized_group.present? && existing.reporting_group.blank?
      return existing
    end

    attrs = {
      name: name,
      category: category,
      sub_category: sub_category
    }
    attrs[:reporting_group] = normalized_group if normalized_group.present?
    type = company.deduction_types.build(attrs)
    if category == "pre_tax" && entry
      if entry.restricted_pre_tax_deduction? && !entry.legacy_pre_tax_definition?
        raise ArgumentError, "#{entry.label}: #{Section125Configuration::MESSAGE}"
      end
      # Classify the field's label, without the identity suffix used to name the mirror.
      type.save!(context: :payroll_field_posting)
    else
      type.save!
    end
    type
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
    existing = company.deduction_types.find_by(name: name, category: category)
    return existing if existing

    raise e
  end

  def payroll_field_deduction_type_name(label, category, company: nil)
    category_label = category.to_s.tr("_", " ").split.map(&:capitalize).join(" ")
    base_name = "Payroll Field: #{label} (#{category_label})"
    return base_name unless company

    same_name = company.deduction_types.where(name: base_name)
    return base_name if same_name.blank? || same_name.exists?(category: category)

    "Payroll Field #{category_label}: #{label}"
  end

  def record_employer_contribution(label, amount, sub_category: "retirement", reporting_group: nil)
    return if amount.to_f.zero?

    sub_category = DeductionType::SUB_CATEGORIES.include?(sub_category.to_s) ? sub_category.to_s : "other"
    normalized_group = PayrollReportingGroups.normalize(reporting_group)

    # Employer contributions don't need a DeductionType row — use a virtual record
    payroll_item.payroll_item_deductions.build(
      company_id: pay_period.company_id,
      deduction_type_id: find_or_create_employer_deduction_type(label, sub_category: sub_category, reporting_group: normalized_group).id,
      amount: amount,
      category: "employer_contribution",
      label: label,
      reporting_group: normalized_group
    )
  end

  def find_or_create_employer_deduction_type(label, sub_category: "retirement", reporting_group: nil)
    company = payroll_item.company || pay_period.company
    sub_category = DeductionType::SUB_CATEGORIES.include?(sub_category.to_s) ? sub_category.to_s : "other"
    normalized_group = PayrollReportingGroups.normalize(reporting_group)
    existing = company.deduction_types.find_by(name: label, category: "employer_contribution")
    if existing
      existing.update!(reporting_group: normalized_group) if normalized_group.present? && existing.reporting_group.blank?
      return existing
    end

    if sub_category == "retirement"
      legacy = company.deduction_types.find_by(name: label, category: "pre_tax", sub_category: "retirement")
      return ensure_employer_contribution_type!(legacy, reporting_group: normalized_group) if legacy
    end

    attrs = {
      name: label,
      category: "employer_contribution",
      sub_category: sub_category
    }
    attrs[:reporting_group] = normalized_group if normalized_group.present?
    company.deduction_types.create!(**attrs)
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
    existing = company.deduction_types.find_by(name: label, category: "employer_contribution")
    return existing if existing

    raise e
  end

  def reporting_group_for_deduction_type(deduction_type)
    PayrollReportingGroups.infer_retirement_group(
      explicit_group: deduction_type&.reporting_group,
      label: deduction_type&.name,
      category: deduction_type&.sub_category,
      deduction_category: deduction_type&.category
    )
  end

  def skip_employee_deduction?(deduction_type)
    # New payrolls reject overlapping elections explicitly. Retain the legacy
    # precedence only when reproducing a saved historical calculation snapshot.
    return false unless historical_calculation?
    return false unless deduction_type&.sub_category == "retirement"
    return employee_value(:roth_retirement_rate).to_f.positive? if roth_retirement_deduction?(deduction_type)

    employee_value(:retirement_rate).to_f.positive?
  end

  def loan_schedule_snapshot(loan, default:)
    snapshot = {
      "default" => default,
      "tracking_mode" => loan.tracking_mode,
      "payment_amount" => loan.payment_amount.to_s,
      "first_deduction_date" => loan.first_deduction_date.to_s,
      "scheduled_request" => NamedPayrollLoanInput.scheduled_request(loan, pay_period.pay_date).to_d.to_s("F")
    }
    line = schedule_line_for(loan)
    return snapshot unless line

    # §5.4: scheduled loans only; every-payday rows keep the five keys above.
    snapshot.merge(
      "deduction_schedule" => loan.deduction_schedule,
      "slot" => { "month" => line.slot_month.iso8601, "status" => line.slot_status, "basis" => line.slot_basis,
        "decision_id" => line.decision_id },
      "scheduled_amount" => format("%.2f", line.scheduled_amount), "missed_amount" => format("%.2f", line.missed_amount),
      "carried_in" => format("%.2f", line.carried_in), "target" => format("%.2f", line.target),
      "switch_activation_id" => line.switch_activation_id
    )
  end

  def schedule_context
    @schedule_context ||= LoanSchedules::RunContext.new(pay_period)
  end

  # The calculation's line for a scheduled loan, or nil (every-payday loan,
  # ineligible loan, historical recalculation).
  def schedule_line_for(loan)
    return if historical_calculation? || !LoanSchedules.applies?(loan)

    @schedule_line_cache ||= {}
    return @schedule_line_cache[loan.id] if @schedule_line_cache.key?(loan.id)

    @schedule_line_cache[loan.id] = schedule_context.line_for(loan, payroll_item: payroll_item)
  end

  def scheduled_loans
    return [] if historical_calculation?

    @scheduled_loans ||= employee.employee_loans.select { |loan| LoanSchedules.applies?(loan) }
  end

  def scheduled_loan_amount_on_paycheck?
    ids = scheduled_loans.map(&:id)
    return false if ids.empty?

    payroll_item.payroll_item_deductions.any? { |row| ids.include?(row.employee_loan_id) && row.amount.to_d.positive? } ||
      payroll_item.payroll_field_entries_for_calculation.any? do |entry|
        entry.active? && entry.amount.to_d.positive? && ids.include?(entry.metadata.to_h["employee_loan_id"].to_i)
      end
  end

  def protected_field_entry?(entry)
    entry.tax_treatment == "pre_tax_deduction" || entry.category.in?(%w[garnishment child_support])
  end

  # A field's mirror row is protected by its source field: a child-support
  # field can mirror into a same-name type whose sub_category is "other".
  # A standalone row goes by its deduction type.
  def protected_deduction_row?(row)
    return true if row.pre_tax?

    source = mirror_source_entry(row)
    source ? protected_field_entry?(source) : row.deduction_type&.garnishment? == true
  end

  # The active field entry this calculation mirrored into row
  # (record_payroll_field_employee_deductions records the identity).
  def mirror_source_entry(row)
    treatment = row.category == "pre_tax" ? "pre_tax_deduction" : "post_tax_deduction"
    payroll_item.payroll_field_entries_for_calculation.find do |entry|
      entry.active? && entry.tax_treatment == treatment &&
        entry.metadata.to_h.dig(PayrollComponentMirrors::IDENTITY_KEY, "deduction_type_id").to_i == row.deduction_type_id
    end
  end

  # §5.3 step 6: one line per eligible scheduled loan, whatever its status;
  # taken is the final row amount after the net-pay floor.
  def collect_loan_schedule_lines!
    @loan_schedule_lines = scheduled_loans.filter_map do |loan|
      line = schedule_line_for(loan)
      next unless line

      taken = payroll_item.payroll_item_deductions.select { |row| row.employee_loan_id == loan.id && !row.employer_contribution? }
        .sum(0.to_d) { |row| row.amount.to_d }
      { line: line, taken: taken, requested: requested_schedule_amount(loan) }
    end
  end

  def requested_schedule_amount(loan)
    LoanSchedules.explicit_request(payroll_item, loan)
  end

  def loan_for_deduction_type(type_id)
    loans = employee.employee_loans.where(deduction_type_id: type_id).order(:id).to_a
    raise ArgumentError, "Multiple loan ledgers use this deduction; link a separate schedule to each ledger" if loans.size > 1

    loans.first
  end

  def apply_linked_loan_field_rules!
    employee.employee_payroll_fields.includes(:employee_loan).each do |assignment|
      loan = assignment.employee_loan
      next unless loan

      entry = payroll_item.payroll_field_entries_for_calculation.find { |candidate| candidate.payroll_field_definition_id == assignment.payroll_field_definition_id && candidate.active? }
      next unless entry

      requested = entry.source == "employee_default" ? (loan.payment_amount || entry.amount) : (entry.metadata || {}).fetch("loan_requested_amount", entry.amount)
      entry.metadata = entry.metadata.to_h.merge("loan_requested_amount" => requested.to_s)
      named = payroll_item.named_loan_payments.key?(loan.id.to_s)
      requested = payroll_item.named_loan_payments.fetch(loan.id.to_s, requested)
      eligible = assignment.active? && (assignment.start_date.blank? || assignment.start_date <= pay_period.pay_date) && (assignment.end_date.blank? || assignment.end_date >= pay_period.pay_date)
      entry.amount = if LoanSchedules.applies?(loan)
        scheduled_field_amount(loan, entry, requested, named: named, eligible: eligible)
      else
        eligible ? loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: requested) : 0.to_d
      end
      entry.metadata = (entry.metadata || {}).merge("employee_loan_id" => loan.id, "loan_schedule_snapshot" => loan_schedule_snapshot(loan, default: entry.source == "employee_default"))
    end
  end

  # §5.3 steps 1-2 for a payroll field linked to a scheduled loan: the
  # default asks for the target; a manual or import amount (and a worksheet
  # amount) may lower or skip it, never exceed it (R2-S4).
  def scheduled_field_amount(loan, entry, requested, named:, eligible:)
    return 0.to_d unless eligible

    line = schedule_line_for(loan)
    request = named || entry.source != "employee_default" ? requested.to_d : :scheduled
    if line && request != :scheduled && request.positive? && !named
      raise ArgumentError, LoanSchedules.not_scheduled_message(loan) if line.target.zero?
      raise ArgumentError, LoanSchedules.over_target_message(loan, line) if request > line.target
    end
    loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: request, pay_period: pay_period, schedule_line: line)
  end

  def find_active_loan_for_deduction(payroll_item_deduction)
    loan = loan_for_deduction_type(payroll_item_deduction.deduction_type_id)
    return loan if loan

    field_entry = payroll_item.payroll_field_entries_for_calculation.find do |entry|
      entry.active? && entry.category == "loan" && entry.label == payroll_item_deduction.label
    end
    return unless field_entry&.payroll_field_definition_id

    assignment = if employee.association(:employee_payroll_fields).loaded?
      employee.employee_payroll_fields.find do |candidate|
          candidate.active? &&
          candidate.payroll_field_definition_id == field_entry.payroll_field_definition_id &&
          candidate.employee_loan_id.present? &&
          (candidate.start_date.blank? || candidate.start_date <= pay_period.pay_date) &&
          (candidate.end_date.blank? || candidate.end_date >= pay_period.pay_date)
      end
    else
      employee.employee_payroll_fields.active
        .effective_on(pay_period.pay_date)
        .find_by(payroll_field_definition_id: field_entry.payroll_field_definition_id)
    end
    linked_loan = assignment&.employee_loan
    linked_loan
  end

  def roth_retirement_deduction?(deduction_type)
    deduction_type.category == "post_tax" || deduction_type.name.to_s.match?(/roth/i)
  end

  # Issue #1119: an every-payday loan row the floor cuts to $0 is removed, so
  # record what was asked and why. Scheduled loans carry the cut in their line.
  def record_floor_capped_loans!
    kept = payroll_item.payroll_item_deductions.map(&:employee_loan_id)
    cut = @floor_cut_loan_amounts.except(*kept)
    loans = cut.any? ? employee.employee_loans.where(id: cut.keys).reject { |loan| LoanSchedules.applies?(loan) } : []
    payroll_item.floor_capped_loan_payments = loans.to_h do |loan|
      [ loan.id.to_s, { "requested" => cut.fetch(loan.id).to_s("F"), "reason" => PayrollItem::NET_PAY_FLOOR_REASON } ]
    end
  end

  def remember_floor_cut_loan!(deduction)
    return unless deduction.employee_loan_id && deduction.amount.to_d.positive?

    @floor_cut_loan_amounts[deduction.employee_loan_id] ||= deduction.amount.to_d
  end

  def cap_additional_withholding_to_available_pay!
    return if payroll_item.correction_entry?
    return unless payroll_item.additional_withholding.to_f.positive?

    available_pay = payroll_item.gross_pay.to_f + non_taxable_additions_total
    excess = payroll_item.total_deductions.to_f - available_pay
    return unless excess.positive?

    reduction = [ excess, payroll_item.additional_withholding.to_f ].min
    payroll_item.additional_withholding = (payroll_item.additional_withholding.to_f - reduction).round(2)
    payroll_item.total_deductions = (payroll_item.total_deductions.to_f - reduction).round(2)
  end

  def cap_deductions_to_available_pay!
    return if payroll_item.correction_entry?

    available_pay = (payroll_item.gross_pay.to_f + non_taxable_additions_total).round(2)
    excess = (payroll_item.total_deductions.to_f - available_pay).round(2)
    return unless excess.positive?

    had_itemized_deductions = payroll_item.payroll_item_deductions.any?
    had_direct_loan_deduction = payroll_item.loan_deduction.to_f.positive?

    remaining = excess
    # B6: while a scheduled loan still has an amount on this paycheck,
    # garnishment, child-support and pre-tax rows wait until it is cut to 0.
    # A carried catch-up carries again when cut; they can't.
    if scheduled_loan_amount_on_paycheck?
      remaining = reduce_custom_deductions_by!(remaining)
      remaining = reduce_payroll_field_deductions_by!(remaining, skip: method(:protected_field_entry?))
      remaining = reduce_payroll_item_deductions_by!(remaining, skip: method(:protected_deduction_row?))
    end
    remaining = reduce_custom_deductions_by!(remaining)
    remaining = reduce_payroll_field_deductions_by!(remaining)
    remaining = reduce_payroll_item_deductions_by!(remaining)
    sync_aggregate_deductions_from_itemized! if had_itemized_deductions

    numeric_fields = [
      :additional_withholding,
      :roth_retirement_payment,
      :retirement_payment
    ]
    numeric_fields << :loan_deduction if had_direct_loan_deduction
    numeric_fields << :loan_payment if !had_direct_loan_deduction && !had_itemized_deductions
    numeric_fields.concat([
      :insurance_payment
    ])
    numeric_fields.each do |field|
      remaining = reduce_numeric_deduction_field_by!(field, remaining)
      break unless remaining.positive?
    end
    sync_aggregate_deductions_from_itemized! if had_itemized_deductions || had_direct_loan_deduction

    payroll_item.total_deductions = (payroll_item.total_deductions.to_f - (excess - remaining)).round(2)
  end

  def reduce_numeric_deduction_field_by!(field, amount)
    return amount unless amount.positive?

    current = payroll_item.public_send(field).to_f
    reduction = [ current, amount ].min
    if field == :loan_deduction
      payroll_item[field] = (current - reduction).round(2)
    else
      payroll_item.public_send("#{field}=", (current - reduction).round(2))
    end
    (amount - reduction).round(2)
  end

  def reduce_custom_deductions_by!(amount)
    return amount unless amount.positive?

    deductions = Array(payroll_item.custom_deductions).map(&:dup)
    deductions.reverse_each do |deduction|
      current = deduction["amount"].to_f
      reduction = [ current, amount ].min
      deduction["amount"] = (current - reduction).round(2)
      amount = (amount - reduction).round(2)
      break unless amount.positive?
    end

    payroll_item.custom_deductions = deductions.select { |deduction| deduction["amount"].to_f.positive? }
    amount
  end

  def reduce_payroll_field_deductions_by!(amount, skip: nil)
    return amount unless amount.positive?

    deductions = payroll_item.payroll_field_entries_for_calculation.select do |entry|
      entry.active? && entry.tax_treatment.in?(%w[pre_tax_deduction post_tax_deduction])
    end

    ActiveRecord::Associations::Preloader.new(records: payroll_item.payroll_item_deductions, associations: :deduction_type).call

    deductions.reverse_each do |entry|
      next if skip&.call(entry)

      current = entry.amount.to_f
      # A $0 entry (an ended linked loan field) has nothing to give back. Its
      # loan ID must not zero the named repayment row for the same loan; that
      # row is capped below with the other itemized deductions.
      next unless current.positive?

      reduction = [ current, amount ].min
      metadata = entry.metadata || {}
      entry.metadata = metadata.merge("uncapped_amount" => current.round(2)) if reduction.positive? && !metadata.key?("uncapped_amount")
      next_amount = (current - reduction).round(2)
      entry.amount = next_amount
      payroll_item.payroll_item_deductions.each do |deduction|
        deduction_category = entry.tax_treatment == "pre_tax_deduction" ? "pre_tax" : "post_tax"
        next unless deduction.category == deduction_category
        loan_id = entry.metadata.to_h["employee_loan_id"]
        same_loan = loan_id.present? && deduction.employee_loan_id == loan_id.to_i
        mirror_type_id = entry.metadata.to_h.dig(PayrollComponentMirrors::IDENTITY_KEY, "deduction_type_id")
        mirrored = if mirror_type_id.present?
          deduction.deduction_type_id == mirror_type_id.to_i
        else
          deduction.deduction_type&.name == payroll_field_deduction_type_name(entry.label, deduction_category, company: payroll_item.company || pay_period.company)
        end
        next unless same_loan || mirrored

        remember_floor_cut_loan!(deduction) if reduction.positive?
        deduction.amount = next_amount
      end
      amount = (amount - reduction).round(2)
      break unless amount.positive?
    end

    payroll_item.payroll_item_deductions.select { |deduction| deduction.amount.to_f.zero? }.each do |deduction|
      deduction.destroy! if deduction.persisted?
      payroll_item.payroll_item_deductions.target.delete(deduction)
    end

    amount
  end

  def reduce_payroll_item_deductions_by!(amount, skip: nil)
    return amount unless amount.positive?

    employee_deductions = payroll_item.payroll_item_deductions.select { |deduction| deduction.pre_tax? || deduction.post_tax? }
    employee_deductions = employee_deductions.reject { |deduction| skip.call(deduction) } if skip

    employee_deductions.reverse_each do |deduction|
      current = deduction.amount.to_f
      reduction = [ current, amount ].min
      remember_floor_cut_loan!(deduction) if reduction.positive?
      deduction.amount = (current - reduction).round(2)
      amount = (amount - reduction).round(2)
      break unless amount.positive?
    end

    employee_deductions.select { |deduction| deduction.amount.to_f.zero? }.each do |deduction|
      deduction.destroy! if deduction.persisted?
      payroll_item.payroll_item_deductions.target.delete(deduction)
    end

    amount
  end

  def sync_aggregate_deductions_from_itemized!
    itemized_loan_payment = payroll_item.payroll_item_deductions.sum do |deduction|
      deduction.deduction_type&.loan? ? deduction.amount.to_f : 0.0
    end
    payroll_item.loan_payment = (itemized_loan_payment + payroll_item.loan_deduction.to_f).round(2)
    payroll_item.insurance_payment = payroll_item.payroll_item_deductions.sum do |deduction|
      deduction.deduction_type&.sub_category == "insurance" && !deduction.employer_contribution? &&
        !PayrollComponentMirrors.field_for(payroll_item, deduction) ? deduction.amount.to_f : 0.0
    end.round(2)
  end

  def sync_additional_withholding_from_employee!
    # Rehydrate before every calculation so a previous zero-pay cap does not
    # suppress the employee's configured W-4 extra withholding on recalculation.
    payroll_item.additional_withholding =
      if payroll_item.additional_withholding_override.present?
        payroll_item.additional_withholding_override.to_f
      elsif !recurring_items_enabled? || @supplemental_withholding&.method_used.in?(SupplementalWithholding::NO_STEP_4C_METHODS)
        # The flat and mandatory rates ignore the W-4 except an exempt claim (Reg. (a)(2), (a)(7)).
        0
      else
        employee_value(:additional_withholding).to_f
      end
  end

  def employee_value(attribute)
    unless historical_calculation?
      if EmployeeW4Election::PROFILE_ATTRIBUTES.include?(attribute.to_sym) && employee.w2_employee?
        return w4_profile_for_calculation.fetch(attribute.to_sym)
      end

      if EmployeeCompensationChangeService::BASIS_ATTRIBUTES.include?(attribute.to_s) && payroll_item.timekeeping_source != "correction_reference"
        return employee.payroll_compensation_on(pay_period.end_date).public_send(attribute)
      end
      return employee.public_send(attribute)
    end

    PayrollCalculationContext.employee_value(@calculation_context, attribute)
  end

  def w4_election_for_calculation
    return nil if historical_calculation? || employee_value(:employment_type) == "contractor"

    return @w4_election_for_calculation if defined?(@w4_election_for_calculation)

    @w4_election_for_calculation = employee.w4_election_on(pay_period.pay_date)
  end

  def w4_profile_for_calculation
    return unless employee.w2_employee?

    w4_election_for_calculation&.profile_attributes || EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES
  end

  def employee_deductions_for_calculation
    @employee_deductions_for_calculation ||= if historical_calculation?
      PayrollCalculationContext.employee_deductions(@calculation_context)
    elsif recurring_items_enabled?
      employee.employee_deductions.active.includes(:deduction_type).to_a
    else
      []
    end
  end

  def recurring_items_enabled?
    historical_calculation? || pay_period.recurring_items_enabled?
  end

  def historical_calculation?
    @calculation_context.present?
  end

  def line_rounded_earnings?
    payroll_item.employment_type.in?(%w[hourly contractor]) &&
      (!historical_calculation? || @calculation_context["earnings_rounding"] == PayrollEarningsRounding::POLICY)
  end

  def wage_earning_amount(amount)
    line_rounded_earnings? ? PayrollEarningsRounding.line_amount(amount) : amount
  end

  def saved_earning_amount(amount)
    line_rounded_earnings? ? PayrollEarningsRounding.line_amount(amount) : amount.to_f.round(2)
  end

  def snapshotted_tax_calculator
    snapshot = payroll_item.tax_rule_snapshot.deep_stringify_keys
    args = {
      tax_year: pay_period.pay_date.year,
      filing_status: employee_value(:filing_status),
      pay_frequency: employee_value(:pay_frequency),
      allowances: employee_value(:allowances),
      rule_snapshot: snapshot
    }

    if snapshot["engine"] == "annual_tax_config_v2"
      GuamTaxCalculatorV2.new(
        **args,
        w4_step2_multiple_jobs: employee_value(:w4_step2_multiple_jobs),
        w4_step4a_other_income: employee_value(:w4_step4a_other_income),
        w4_step4b_deductions: employee_value(:w4_step4b_deductions),
        w4_form_version: employee_value(:w4_form_version),
        withholding_exempt: w4_withholding_exempt?
      )
    elsif snapshot["engine"] == "legacy_tax_table"
      GuamTaxCalculator.new(**args, withholding_exempt: w4_withholding_exempt?)
    else
      raise ArgumentError, "Original payroll item does not contain a supported tax-rule snapshot"
    end
  end

  def capture_calculation_context!
    if historical_calculation?
      payroll_item.calculation_context_snapshot = @calculation_context.deep_dup.merge(built_in_employer_match_identity)
      return
    end

    if payroll_item.tax_rule_snapshot["engine"] == "contractor_no_withholding"
      AnnualTaxConfig.require_verified!(pay_period.pay_date.year, lock: true)
      config = AnnualTaxConfig.current(pay_period.pay_date.year, lock: true)
      if config
        payroll_item.tax_rule_snapshot = payroll_item.tax_rule_snapshot.merge(
          "tax_year_verification_at" => config.verified_at&.utc&.iso8601(6),
          "tax_year_rules_digest" => config.rules_digest
        )
      end
    end

    payroll_item.calculation_context_snapshot = PayrollCalculationContext.capture(
      employee: employee,
      employee_deductions: employee_deductions_for_calculation,
      payroll_field_assignments: payroll_field_assignments_for_calculation,
      rates_on: pay_period.end_date,
      employee_basis: EmployeeCompensationChangeService::BASIS_ATTRIBUTES.index_with { |field| employee_value(field) }
        .merge("pay_rate" => payroll_item.pay_rate),
      w4_election: w4_election_for_calculation,
      w4_profile: w4_profile_for_calculation,
      retirement_election: retirement_election_for_calculation,
      pay_period: pay_period,
      payroll_item: payroll_item,
      preserve_entered_pay_rates: @preserve_entered_pay_rates
    ).merge(built_in_employer_match_identity)
    if line_rounded_earnings?
      payroll_item.calculation_context_snapshot = payroll_item.calculation_context_snapshot.merge("earnings_rounding" => PayrollEarningsRounding::POLICY)
    end
    if certified_lines.present?
      payroll_item.calculation_context_snapshot = payroll_item.calculation_context_snapshot.merge(
        CertifiedPayroll::PaycheckCalculation::CONTEXT_KEY => certified_payroll.context(certified_lines)
      )
    end
  end

  def built_in_employer_match_identity
    { "built_in_employer_match_mirrors" => { "version" => 1,
      "sources" => @built_in_employer_match_rows.to_h.transform_keys(&:to_s).transform_values(&:deduction_type_id) } }
  end

  def retirement_election_for_calculation
    return nil if historical_calculation? || employee_value(:employment_type) == "contractor"

    @retirement_election_for_calculation ||= employee.retirement_election_on(pay_period.pay_date)
  end

  def retirement_election_snapshot_for_historical_calculation
    PayrollCalculationContext.retirement_election(@calculation_context) || {
      election_id: nil,
      effective_on: nil,
      source: "legacy_calculation_snapshot",
      plan_name: "Legacy retirement setup",
      eligible: true,
      participating: true,
      traditional_contribution_type: "percentage",
      traditional_rate: employee_value(:retirement_rate),
      traditional_amount: 0,
      roth_contribution_type: "percentage",
      roth_rate: employee_value(:roth_retirement_rate),
      roth_amount: 0,
      eligible_compensation: "gross_wages",
      catch_up_enabled: false,
      limit_priority: "proportional",
      employer_match_mode: "legacy",
      legacy_employer_retirement_match_rate: employee_value(:employer_retirement_match_rate),
      legacy_employer_roth_match_rate: employee_value(:employer_roth_match_rate),
      employer_match_rate: 0,
      employer_match_ytd_before_system: 0,
      employer_match_destination: "traditional",
      true_up_policy: "none"
    }
  end

  def retirement_adjusted_deduction_amount(deduction)
    @retirement_calculation&.deduction_amounts&.fetch(deduction.object_id, nil) || deduction.calculate_amount(payroll_item.gross_pay)
  end

  def ensure_employer_contribution_type!(deduction_type, reporting_group: nil)
    normalized_group = PayrollReportingGroups.normalize(reporting_group)
    if deduction_type.employer_contribution?
      deduction_type.update!(reporting_group: normalized_group) if normalized_group.present? && deduction_type.reporting_group.blank?
      return deduction_type
    end

    if deduction_type.employee_deductions.exists?
      deduction_type.errors.add(:base, "#{deduction_type.name} is already used by employee deductions and cannot be repurposed as an employer contribution")
      raise ActiveRecord::RecordInvalid.new(deduction_type)
    end

    attrs = { category: "employer_contribution" }
    attrs[:reporting_group] = normalized_group if normalized_group.present?
    deduction_type.update!(attrs)
    deduction_type
  end
end
