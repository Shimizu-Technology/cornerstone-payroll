# frozen_string_literal: true

require "ostruct"

# Normalizes pay-period payroll data into QuickBooks-style report buckets while
# preserving Cornerstone's richer payroll detail. This class only classifies
# flexible payroll fields/deductions into 401(k) buckets when an explicit
# reporting_group is present or the source is already retirement/401(k)-specific.
class QuickbooksPayrollReportData
  Line = Struct.new(:label, :amount, :hours, :source, keyword_init: true)
  DeductionContributionEntry = Struct.new(
    :item,
    :employee_name,
    :description,
    :type,
    :employee_amount,
    :company_amount,
    :bucket,
    :reporting_group,
    :source,
    :employee_loan_id,
    keyword_init: true
  )
  RetirementRow = Struct.new(:group, :employee_name, :employee_amount, :company_amount, keyword_init: true)

  attr_reader :pay_period, :company

  # A worksheet amount for a loan linked to a payroll field is withheld as its
  # own named-loan deduction row, and the calculator skips mirroring the field
  # entry. The entry still carries the overridden amount, so listing both shows
  # the repayment twice. True only for that superseded entry: one that is not
  # itself withheld (no deduction mirrors it) while a separate, non-mirror
  # deduction row withholds the same loan. Pass the item's mirror resolution
  # when it is already known; otherwise it is resolved only for an item with a
  # saved override for this entry's loan.
  def self.overridden_loan_field_entry?(item, entry, mirrors: nil)
    loan_id = overridden_field_loan_id(item, entry)
    return false unless loan_id

    loan_rows = item.payroll_item_deductions.select do |row|
      row.employee_loan_id == loan_id && !row.employer_contribution? && row.amount.to_d.nonzero?
    end
    return false if loan_rows.empty?

    mirrors ||= PayrollComponentMirrors.resolution(item, for_reporting: true)
    return false if mirrors.value?(entry)

    loan_rows.any? { |row| !mirrors.key?(row.deduction_type_id) }
  rescue PayrollComponentMirrors::AmbiguousHistoryError
    false
  end

  def self.field_entry_employee_loan_id(entry)
    loan_id = Integer(entry.metadata.to_h["employee_loan_id"], exception: false)
    loan_id if loan_id&.positive?
  end

  def self.overridden_field_loan_id(item, entry)
    return unless entry.active? && entry.tax_treatment.in?(%w[pre_tax_deduction post_tax_deduction]) && entry.amount.to_d.nonzero?

    loan_id = field_entry_employee_loan_id(entry)
    loan_id if loan_id && item.named_loan_payments.to_h.key?(loan_id.to_s)
  end
  private_class_method :overridden_field_loan_id

  def initialize(pay_period, for_reporting: true, client_view: false)
    @client_view = client_view
    @for_reporting = for_reporting
    @pay_period = pay_period
    @company = pay_period.company
  end

  def review_warnings(include_voided: false)
    return [] if @client_view

    PayrollReportComponentReview.for_items(items(include_voided: include_voided))
  end

  def review_warnings_for_item(item)
    return [] if @client_view

    PayrollReportComponentReview.for_item(item)
  end

  def items(include_voided: false)
    @items_by_voided ||= {}
    @items_by_voided[include_voided] ||= begin
      scope = pay_period.payroll_items.reportable
        .includes(:employee, :payroll_item_earnings, { payroll_item_field_entries: :payroll_field_definition }, payroll_item_deductions: :deduction_type)
      scope = scope.financially_reportable unless include_voided
      scope.to_a.sort_by { |item| employee_sort_key(item.employee) }
    end
  end

  def qb_employee_name(employee)
    return "Unknown" unless employee

    first_middle = [ employee.first_name, employee.middle_name ].compact_blank.join(" ")
    return employee.full_name if employee.last_name.blank?
    return employee.last_name if first_middle.blank?

    "#{employee.last_name}, #{first_middle}"
  end

  def pay_date_label
    format_date(pay_period.pay_date)
  end

  def pay_period_label
    DateRangeLabel.join(format_date(pay_period.start_date), format_date(pay_period.end_date))
  end

  def qb_date_range_label(include_locations: true)
    suffix = include_locations ? " for all employees from all locations" : " for all employees"
    "From #{format_long_date(pay_period.pay_date)} to #{format_long_date(pay_period.pay_date)}#{suffix}"
  end

  def generated_at_label
    Time.current.in_time_zone("Pacific/Guam").strftime("%b %d, %Y %I:%M %p ChST")
  end

  def earnings_lines_for(item)
    correction = SignedCorrectionEarnings.call(item)
    unless correction.nil?
      return [ Line.new(label: "Gross", amount: item.gross_pay.to_f, hours: item.total_hours.to_f) ] +
        correction.map { |line| Line.new(label: line.label, amount: line.amount, hours: line.hours, source: line.source) }
    end
    flexible = flexible_addition_lines(item, "taxable_addition")
    remaining = item.earnings_in_entry_order.reject { |earning| earning.category.in?(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES) }
    remove_mirrored_earnings!(remaining, flexible, category: "other")
    grouped = remaining.group_by { |earning| earning.label.presence || earning.category.to_s.titleize }
    lines = [ Line.new(label: "Gross", amount: item.gross_pay.to_f, hours: item.total_hours.to_f) ]
    grouped.each do |label, earnings|
      amount = earnings.sum { |earning| earning.amount.to_f }
      # A cash fringe row's hours, and a certified overtime premium row's, are
      # the units it was paid on, not hours worked, so they never add to a
      # group's hours (CALCULATION_DESIGN.md §4.1, §11.5).
      hours = earnings.reject { |earning| PayrollItemEarning.units_only?(earning, item) }.sum { |earning| earning.hours.to_f }
      next if amount.zero? && hours.zero?

      lines << Line.new(label: label, amount: amount, hours: hours.nonzero? ? hours : nil,
        source: earnings.all? { |earning| earning.category == "bonus" } ? "one_time" : "saved_earning")
    end
    categories = remaining.map(&:category)
    if item.bonus.to_f.nonzero? && !categories.include?("bonus")
      lines << Line.new(label: "Bonus", amount: item.bonus.to_f, source: "one_time")
    end
    if item.reported_tips.to_f.nonzero? && !categories.include?("tips")
      lines << Line.new(label: "Paycheck Tips", amount: item.reported_tips.to_f)
    end
    lines + flexible
  end

  def other_pay_lines_for(item)
    flexible = flexible_addition_lines(item, "non_taxable_addition")
    if item.non_taxable_pay.to_f.nonzero?
      flexible << Line.new(label: "Non-Taxable Pay", amount: item.non_taxable_pay.to_f, source: "manual")
    end
    remaining = item.earnings_in_entry_order.select { |earning| earning.category.in?(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES) }
    remove_mirrored_earnings!(remaining, flexible, category: PayrollEarningsRounding::NON_TAXABLE_CATEGORIES)
    remaining.map do |earning|
      Line.new(label: earning.label.presence || "Other Pay", amount: earning.amount.to_f, hours: earning.hours)
    end + flexible
  end

  def pre_tax_retirement_deduction_lines_for(item)
    deduction_contribution_entries_for_item(item)
      .select { |entry| entry.employee_amount.to_f.nonzero? && entry.bucket == "pre_tax" }
      .map { |entry| Line.new(label: entry.description, amount: entry.employee_amount.to_f) }
  end

  def after_tax_deduction_lines_for(item)
    deduction_contribution_entries_for_item(item)
      .select { |entry| entry.employee_amount.to_f.nonzero? && entry.bucket == "post_tax" }
      .map { |entry| Line.new(label: entry.description, amount: entry.employee_amount.to_f) }
  end

  def employee_tax_lines_for(item)
    [
      Line.new(label: PayrollLabels::INCOME_TAX, amount: item.withholding_tax.to_f),
      Line.new(label: "Social Security", amount: item.social_security_tax.to_f),
      Line.new(label: "Medicare", amount: item.medicare_tax.to_f),
      Line.new(label: PayrollLabels::ADDITIONAL_WITHHOLDING, amount: item.additional_withholding.to_f)
    ].select { |line| line.amount.to_f.nonzero? }
  end

  def employer_contribution_lines_for(item)
    entries = deduction_contribution_entries_for_item(item)
      .select { |entry| entry.company_amount.to_d.nonzero? }
      .map { |entry| Line.new(label: entry.description, amount: entry.company_amount.to_d) }

    entries
  end

  def employee_adjusted_gross(item)
    item.gross_pay.to_f - pre_tax_retirement_deduction_lines_for(item).sum { |line| line.amount.to_f }
  end

  def employee_tax_total(item)
    item.withholding_tax.to_f + item.social_security_tax.to_f + item.medicare_tax.to_f + item.additional_withholding.to_f
  end

  def employee_after_tax_total(item)
    after_tax_deduction_lines_for(item).sum { |line| line.amount.to_f }
  end

  def employer_tax_total(item)
    item.employer_social_security_tax.to_d + item.employer_medicare_tax.to_d
  end

  def employer_contribution_total(item)
    employer_contribution_lines_for(item).sum(0.to_d) { |line| line.amount.to_d }
  end

  def total_payroll_cost(item)
    PayrollCost.for_item(item).total
  rescue PayrollComponentMirrors::AmbiguousHistoryError
    raise unless @for_reporting

    # The payday page leaves the total blank when it can't confirm an old
    # contribution's history. Reports keep adding up the parts they list. A
    # payroll field in doubt also gets a review warning; an old built-in match
    # row doesn't.
    PayrollCost.for_item(item, employer_contributions: employer_contribution_total(item)).total
  end

  def total_summary
    active = items
    OpenStruct.new(
      name: "Total",
      total_hours: active.sum { |item| item.total_hours.to_f },
      gross_pay: active.sum { |item| item.gross_pay.to_f },
      other_pay: active.sum { |item| other_pay_lines_for(item).sum { |line| line.amount.to_f } },
      employee_taxes: active.sum { |item| employee_tax_total(item) },
      after_tax_deductions: active.sum { |item| employee_after_tax_total(item) },
      net_pay: active.sum { |item| item.net_pay.to_f },
      employer_taxes: active.sum { |item| employer_tax_total(item) },
      employer_contributions: active.sum { |item| employer_contribution_total(item) },
      total_payroll_cost: active.sum { |item| total_payroll_cost(item) }
    )
  end

  def aggregate_lines(lines)
    lines.group_by(&:label).map do |label, grouped|
      Line.new(
        label: label,
        amount: grouped.sum { |line| line.amount.to_f },
        hours: grouped.sum { |line| line.hours.to_f }.then { |hours| hours.nonzero? ? hours : nil }
      )
    end.sort_by(&:label)
  end

  def deduction_contribution_entries
    @deduction_contribution_entries ||= items.flat_map { |item| build_deduction_contribution_entries(item) }
  end

  def deduction_contribution_entries_for_item(item)
    @deduction_entries_by_item ||= {}
    @deduction_entries_by_item[item] ||= build_deduction_contribution_entries(item)
  end

  def aggregate_deduction_contribution_rows
    deduction_contribution_entries
      .group_by { |entry| [ entry.description, entry.type, entry.reporting_group ] }
      .map do |(description, type, reporting_group), grouped|
        DeductionContributionEntry.new(
          description: description,
          type: type,
          reporting_group: reporting_group,
          employee_amount: grouped.sum { |entry| entry.employee_amount.to_f },
          company_amount: grouped.sum { |entry| entry.company_amount.to_f },
          bucket: grouped.first&.bucket,
          source: "aggregate"
        )
      end
      .sort_by { |entry| [ deduction_sort_rank(entry), entry.description.to_s.downcase ] }
  end

  def retirement_rows
    deduction_contribution_entries
      .select { |entry| entry.reporting_group.present? && (entry.employee_amount.to_f.nonzero? || entry.company_amount.to_f.nonzero?) }
      .group_by { |entry| [ entry.reporting_group, entry.employee_name ] }
      .map do |(group, employee_name), grouped|
        RetirementRow.new(
          group: group,
          employee_name: employee_name,
          employee_amount: grouped.sum { |entry| entry.employee_amount.to_f },
          company_amount: grouped.sum { |entry| entry.company_amount.to_f }
        )
      end
      .sort_by { |row| [ retirement_group_rank(row.group), row.employee_name.to_s.downcase ] }
  end

  def tax_withholding_detail_rows
    items.map do |item|
      {
        employee_name: qb_employee_name(item.employee),
        fit: item.withholding_tax.to_f,
        social_security: item.social_security_tax.to_f,
        medicare: item.medicare_tax.to_f,
        additional_withholding: item.additional_withholding.to_f,
        total: employee_tax_total(item)
      }
    end
  end

  def paycheck_history_rows(include_voided: false)
    items(include_voided: include_voided).map do |item|
      {
        pay_date: item.check_date || pay_period.pay_date,
        employee_name: qb_employee_name(item.employee),
        total_pay: item.gross_pay.to_f + other_pay_lines_for(item).sum { |line| line.amount.to_f },
        gross_pay: item.gross_pay.to_f,
        net_pay: item.net_pay.to_f,
        pay_method: PayrollPaymentLabel.for(item),
        check_number: item.check_number,
        status: @client_view && !item.payroll_included? ? "voided" : (item.check_status || "—"),
        taxes: employee_tax_total(item),
        deductions: item.total_deductions.to_f,
        employer_cost: total_payroll_cost(item)
      }
    end
  end

  private

  # Calculators retain both source snapshots and materialized earning rows.
  # Consume one exact mirror per source row; equal amounts on distinct sources
  # must remain separate, and non-taxable rows must never appear in gross.
  def remove_mirrored_earnings!(earnings, lines, category:)
    lines.each do |line|
      index = earnings.index do |earning|
        Array(category).include?(earning.category) && earning.label.to_s.strip.casecmp?(line.label.to_s.strip) &&
          earning.amount.to_d.round(2) == line.amount.to_d.round(2)
      end
      earnings.delete_at(index) if index
    end
  end

  def flexible_addition_lines(item, treatment)
    lines = []
    if treatment == "taxable_addition"
      Array(item.custom_earnings).each do |entry|
        next unless entry["amount"].to_f.nonzero?

        lines << Line.new(label: entry["label"].presence || "Other Earning", amount: entry["amount"].to_f, source: "manual")
      end
    end
    payroll_field_entries_for(item, treatment).each do |entry|
      next unless entry.amount.to_f.nonzero?

      lines << Line.new(label: entry.label, amount: entry.amount.to_f, source: entry.source)
    end
    payroll_adjustments_for(item, treatment).each do |adjustment|
      lines << Line.new(label: adjustment.fetch("label"), amount: adjustment.fetch("amount").to_f, source: payroll_adjustment_source(item))
    end
    lines
  end

  def build_deduction_contribution_entries(item)
    mirrors = PayrollComponentMirrors.resolution(item, for_reporting: @for_reporting)
    independent = PayrollComponentMirrors.independent_type_ids(item)
    entries = []
    field_entries_by_treatment = {
      "pre_tax" => payroll_field_entries_for(item, "pre_tax_deduction"),
      "post_tax" => payroll_field_entries_for(item, "post_tax_deduction"),
      "employer_contribution" => payroll_field_entries_for(item, "employer_contribution")
    }

    item.payroll_item_deductions.each do |deduction|
      # A match saved as its own assignment is paid on top of the built-in one,
      # and the total counts it (PayrollEmployerContributions), so list it too.
      next if !independent.include?(deduction.deduction_type_id) &&
        PayrollRetirementTotals.built_in_employer_match_deduction?(item, deduction)
      next if mirrors.key?(deduction.deduction_type_id)

      group = reporting_group_for_deduction(deduction)
      description = group ? PayrollReportingGroups.label(group) : deduction.label
      type = group ? PayrollReportingGroups.type_label(group) : type_label_for_deduction(deduction)

      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: description,
        type: type,
        employee_amount: deduction.employer_contribution? ? 0.0 : deduction.amount.to_f,
        company_amount: deduction.employer_contribution? ? deduction.amount.to_f : 0.0,
        bucket: deduction.category,
        reporting_group: group,
        source: "deduction",
        employee_loan_id: deduction.employee_loan_id
      )
    end

    field_entries_by_treatment.values.flatten.each do |entry|
      next unless entry.amount.to_f.nonzero?
      next if self.class.overridden_loan_field_entry?(item, entry, mirrors: mirrors)

      group = reporting_group_for_field_entry(entry)
      description = group ? PayrollReportingGroups.label(group) : entry.label
      type = group ? PayrollReportingGroups.type_label(group) : type_label_for_field_entry(entry)
      employee_amount = entry.employer_contribution? ? 0.0 : entry.amount.to_f
      company_amount = entry.employer_contribution? ? entry.amount.to_f : 0.0

      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: description,
        type: type,
        employee_amount: employee_amount,
        company_amount: company_amount,
        bucket: entry.employer_contribution? ? "employer_contribution" : (entry.pre_tax_deduction? ? "pre_tax" : "post_tax"),
        reporting_group: group,
        source: "payroll_field",
        employee_loan_id: self.class.field_entry_employee_loan_id(entry)
      )
    end

    %w[pre_tax_deduction post_tax_deduction].each do |treatment|
      payroll_adjustments_for(item, treatment).each do |adjustment|
        entries << DeductionContributionEntry.new(
          item: item,
          employee_name: qb_employee_name(item.employee),
          description: adjustment.fetch("label"),
          type: payroll_adjustment_type(item),
          employee_amount: adjustment.fetch("amount").to_f,
          company_amount: 0.0,
          bucket: treatment == "pre_tax_deduction" ? "pre_tax" : "post_tax",
          source: payroll_adjustment_source(item)
        )
      end
    end

    entries.concat(legacy_retirement_entries(item))
    entries.concat(legacy_special_deduction_entries(item))
    entries.concat(custom_deduction_entries(item))

    entries
  end

  def legacy_retirement_entries(item)
    entries = []
    if item.retirement_payment.to_f.nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: PayrollReportingGroups.label(PayrollReportingGroups::GROUP_401K_PRE_TAX),
        type: PayrollReportingGroups.type_label(PayrollReportingGroups::GROUP_401K_PRE_TAX),
        employee_amount: item.retirement_payment.to_f,
        company_amount: 0.0,
        bucket: "pre_tax",
        reporting_group: PayrollReportingGroups::GROUP_401K_PRE_TAX,
        source: "legacy_retirement"
      )
    end

    if item.roth_retirement_payment.to_f.nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: PayrollReportingGroups.label(PayrollReportingGroups::GROUP_401K_AFTER_TAX),
        type: PayrollReportingGroups.type_label(PayrollReportingGroups::GROUP_401K_AFTER_TAX),
        employee_amount: item.roth_retirement_payment.to_f,
        company_amount: 0.0,
        bucket: "post_tax",
        reporting_group: PayrollReportingGroups::GROUP_401K_AFTER_TAX,
        source: "legacy_roth_retirement"
      )
    end

    if item.employer_retirement_match.to_f.nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: PayrollReportingGroups.label(PayrollReportingGroups::GROUP_401K_PRE_TAX),
        type: PayrollReportingGroups.type_label(PayrollReportingGroups::GROUP_401K_PRE_TAX),
        employee_amount: 0.0,
        company_amount: item.employer_retirement_match.to_f,
        bucket: "employer_contribution",
        reporting_group: PayrollReportingGroups::GROUP_401K_PRE_TAX,
        source: "legacy_employer_retirement"
      )
    end

    if item.employer_roth_retirement_match.to_f.nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: PayrollReportingGroups.label(PayrollReportingGroups::GROUP_401K_AFTER_TAX),
        type: PayrollReportingGroups.type_label(PayrollReportingGroups::GROUP_401K_AFTER_TAX),
        employee_amount: 0.0,
        company_amount: item.employer_roth_retirement_match.to_f,
        bucket: "employer_contribution",
        reporting_group: PayrollReportingGroups::GROUP_401K_AFTER_TAX,
        source: "legacy_employer_roth_retirement"
      )
    end

    entries
  end

  def legacy_special_deduction_entries(item)
    entries = []

    if visible_legacy_loan_payment(item).nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: "Loan",
        type: "Loan Repayment",
        employee_amount: visible_legacy_loan_payment(item),
        company_amount: 0.0,
        bucket: "post_tax",
        source: "legacy_loan"
      )
    end

    if visible_legacy_insurance_payment(item).nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: "Health Insurance",
        type: "Medical Insurance - Taxable",
        employee_amount: visible_legacy_insurance_payment(item),
        company_amount: 0.0,
        bucket: "post_tax",
        source: "legacy_insurance"
      )
    end

    if item.tips_paid_out.to_f.nonzero?
      entries << DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: "Tips Paid Out",
        type: "Other after tax deductions",
        employee_amount: item.tips_paid_out.to_f,
        company_amount: 0.0,
        bucket: "post_tax",
        source: "tips_paid_out"
      )
    end

    entries
  end

  def custom_deduction_entries(item)
    Array(item.custom_deductions).filter_map do |deduction|
      amount = deduction["amount"].to_f
      next unless amount.nonzero?

      DeductionContributionEntry.new(
        item: item,
        employee_name: qb_employee_name(item.employee),
        description: deduction["label"].presence || "Other Deduction",
        type: "Other after tax deductions",
        employee_amount: amount,
        company_amount: 0.0,
        bucket: "post_tax",
        source: "custom_deduction"
      )
    end
  end

  def payroll_field_entries_for(item, *treatments)
    item.payroll_item_field_entries.select { |entry| entry.active? && treatments.include?(entry.tax_treatment) }
  end

  def payroll_adjustments_for(item, *treatments)
    item.active_payroll_adjustments.select do |adjustment|
      treatments.include?(adjustment["treatment"]) && adjustment["amount"].to_f.nonzero?
    end
  end

  def payroll_adjustment_source(item)
    PayrollAdjustmentDisclosure.source_for(item)
  end

  def payroll_adjustment_type(item)
    case payroll_adjustment_source(item)
    when PayrollItem::EMPLOYEE_DEFAULT_ADJUSTMENTS_SOURCE
      "Recurring employee adjustment"
    when PayrollItem::MANUAL_ADJUSTMENTS_SOURCE
      "Manual pay-period adjustment"
    else
      "Payroll adjustment (legacy snapshot)"
    end
  end

  def reporting_group_for_deduction(deduction)
    PayrollReportingGroups.infer_retirement_group(
      explicit_group: deduction.reporting_group.presence || deduction.deduction_type&.reporting_group,
      label: deduction.label,
      category: deduction.deduction_type&.sub_category,
      deduction_category: deduction.category
    )
  end

  def reporting_group_for_field_entry(entry)
    PayrollReportingGroups.infer_retirement_group(
      explicit_group: entry.reporting_group.presence || entry.payroll_field_definition&.reporting_group,
      label: entry.label,
      category: entry.category,
      tax_treatment: entry.tax_treatment
    )
  end

  def visible_legacy_loan_payment(item)
    return item.loan_deduction.to_d if item.loan_deduction.to_d.nonzero?
    return 0.to_d if item.payroll_item_deductions.any? { |deduction| deduction.deduction_type&.loan? }

    item.loan_payment.to_d
  end

  def visible_legacy_insurance_payment(item)
    return 0.0 if item.payroll_item_deductions.any? { |deduction| deduction.deduction_type&.sub_category == "insurance" }

    item.insurance_payment.to_f
  end

  def type_label_for_deduction(deduction)
    case deduction.deduction_type&.sub_category
    when "loan"
      "Loan Repayment"
    when "insurance"
      "Medical Insurance - Taxable"
    when "child_support", "garnishment"
      "Child/Spousal Support Order"
    when "rent", "phone", "allotment", "reimbursement", "benefit", "other", nil
      deduction.post_tax? ? "Other after tax deductions" : "Pre-tax deductions"
    else
      deduction.deduction_type&.sub_category.to_s.titleize
    end
  end

  def type_label_for_field_entry(entry)
    group = reporting_group_for_field_entry(entry)
    return PayrollReportingGroups.type_label(group) if group

    case entry.category
    when "loan"
      "Loan Repayment"
    when "insurance"
      "Medical Insurance - Taxable"
    when "child_support", "garnishment"
      "Child/Spousal Support Order"
    when "retirement"
      "Retirement Plan"
    else
      entry.tax_treatment == "pre_tax_deduction" ? "Pre-tax deductions" : "Other after tax deductions"
    end
  end

  def deduction_sort_rank(entry)
    return retirement_group_rank(entry.reporting_group) if entry.reporting_group.present?

    case entry.type
    when /Child\/Spousal/
      20
    when /Loan/
      30
    when /Insurance/
      40
    else
      50
    end
  end

  def retirement_group_rank(group)
    case group
    when PayrollReportingGroups::GROUP_401K_PRE_TAX
      0
    when PayrollReportingGroups::GROUP_401K_AFTER_TAX
      1
    when PayrollReportingGroups::GROUP_RETIREMENT_OTHER
      2
    else
      99
    end
  end

  def employee_sort_key(employee)
    [ employee&.last_name.to_s.downcase, employee&.first_name.to_s.downcase, employee&.id.to_i ]
  end

  def format_date(date)
    date&.strftime("%m/%d/%Y") || "—"
  end

  def format_long_date(date)
    date&.strftime("%b %d, %Y") || "—"
  end
end
