# frozen_string_literal: true

require "csv"

# PayrollRegisterCsvExporter
#
# Converts payroll_register report data into a CSV string suitable for download.
# Includes one row per employee plus a SUMMARY footer row.
#
# Usage:
#   report_data = build_payroll_register_data(pay_period)
#   exporter    = PayrollRegisterCsvExporter.new(report_data)
#   send_data exporter.generate, filename: exporter.filename, type: "text/csv; charset=utf-8", disposition: "attachment"
#
class PayrollRegisterCsvExporter
  HEADERS = [
    "Last Name",
    "First Name",
    "Employee Name",
    "Department",
    "Employment Type",
    "Pay Rate",
    "Regular Hours",
    "Overtime Hours",
    "Holiday Hours",
    "PTO Hours",
    "Reported Tips",
    "Tips Paid Out",
    "Bonus",
    "Custom Earnings",
    "Non-Taxable Pay",
    "Gross Pay",
    "Base #{PayrollLabels::INCOME_TAX_WITHHELD}",
    PayrollLabels::ADDITIONAL_WITHHOLDING,
    "Social Security Tax",
    "Medicare Tax",
    "Employer Social Security",
    "Employer Medicare",
    "401(k)",
    "Roth 401(k)",
    "Employer Match",
    "Employer Roth Match",
    "Straight Loan (One-Time)",
    "Installment Loan (Recurring)",
    "Employer Contributions",
    "Employer Payroll Cost",
    "Insurance",
    "Custom Deductions",
    "Total Deductions",
    "Net Pay",
    "Check Number",
    "Rate Basis",
    "Total #{PayrollLabels::INCOME_TAX_WITHHELD}",
    "Combined Hours",
    "Non-Taxable Additions (Total)"
  ].freeze

  attr_reader :report

  def initialize(report_data)
    @report = report_data
  end

  def generate
    CSV.generate(headers: true, force_quotes: false) do |csv|
      csv << (headers + [ "Approval" ])
      approval = ("Override" if report.dig(:pay_period, :approval_marker) == "Override")
      payroll_rows.each { |emp| csv << (employee_row(emp) + [ approval ]) }

      csv << (summary_row + [ approval ])
    end
  end

  # Suggested filename for Content-Disposition
  def filename
    pp = report[:pay_period] || {}
    company_slug = report.dig(:meta, :company_name).to_s.parameterize.presence
    start_d = pp[:start_date].to_s.gsub(/[^0-9\-]/, "")
    end_d   = pp[:end_date].to_s.gsub(/[^0-9\-]/, "")
    source_prefix = report.dig(:source, :system) == "quickbooks_online" ? "quickbooks_payroll_register" : "payroll_register"
    prefix = [ ("test_only" if provisional?), source_prefix, company_slug ].compact.join("_")
    if start_d.present? && end_d.present?
      "#{prefix}_#{start_d}_to_#{end_d}.csv"
    else
      "#{prefix}_unknown_period.csv"
    end
  end

  private

  def headers
    (provisional? ? [ "Payroll Status" ] : []) + HEADERS + historical_loan_headers + payroll_adjustment_export.headers +
      payroll_field_columns.map { |column| payroll_field_header(column) }
  end

  def historical_loan_headers
    historical_loans_column? ? [ "Previous Provider Loans (Type Not Recorded)" ] : []
  end

  def historical_loans_column?
    payroll_rows.any? { |worker| worker.key?(:historical_loan_deductions_unclassified) }
  end

  def payroll_rows
    Array(report.dig(:employees)) + Array(report.dig(:contractors))
  end

  def payroll_field_columns
    @payroll_field_columns ||= payroll_rows.flat_map { |employee| active_payroll_field_entries(employee) }
      .group_by { |entry| payroll_field_key(entry) }
      .map do |key, entries|
        entry = entries.first
        {
          key: key,
          label: entry[:label].to_s,
          tax_treatment: entry[:tax_treatment].to_s,
          group: payroll_field_group(entry)
        }
      end
      .sort_by { |column| [ payroll_field_group_order(column[:group]), column[:tax_treatment], column[:label] ] }
  end

  def payroll_field_amount(emp, column)
    matching = active_payroll_field_entries(emp).select { |entry| payroll_field_key(entry) == column[:key] }
    return nil if matching.empty?

    matching.sum(0.to_d) { |entry| entry[:amount].to_d }
  end

  def active_payroll_field_entries(employee)
    Array(employee[:payroll_field_entries]).reject { |entry| entry[:active] == false }
  end

  def payroll_field_key(entry)
    if entry[:payroll_field_definition_id].present?
      [ :definition, entry[:payroll_field_definition_id] ]
    elsif entry[:id].present? || entry[:payroll_item_id].present?
      [ :entry, entry[:id] || entry[:payroll_item_id] ]
    else
      [ :legacy, entry[:label].to_s, entry[:kind].to_s, entry[:tax_treatment].to_s, entry[:employee_paid] == true, entry[:employer_paid] == true ]
    end
  end

  def payroll_field_group(entry)
    treatment = entry[:tax_treatment].to_s
    return :employer if treatment == "employer_contribution" || (entry[:employer_paid] == true && entry[:employee_paid] != true)
    return :deduction if entry[:kind].to_s == "deduction" || %w[pre_tax_deduction post_tax_deduction].include?(treatment)

    :addition
  end

  def payroll_field_group_order(group)
    { addition: 0, deduction: 1, employer: 2 }.fetch(group, 3)
  end

  def payroll_field_header(column)
    effect = { addition: "in gross", deduction: "in deductions", employer: "employer only" }.fetch(column[:group])
    identity = case column[:key][0]
    when :definition then "; field ##{column[:key][1]}"
    when :entry then "; entry ##{column[:key][1]}"
    else ""
    end
    "Payroll Field - #{column[:label]} (#{column[:tax_treatment].humanize}; #{effect}#{identity})"
  end

  def provisional?
    report.dig(:meta, :provisional) == true
  end

  def payroll_adjustment_export
    @payroll_adjustment_export ||= PayrollAdjustmentExport.new(payroll_rows)
  end

  def employee_row(emp)
    base_row = [
      sanitize_csv_field(emp[:employee_last_name]),
      sanitize_csv_field(emp[:employee_first_name]),
      sanitize_csv_field(emp[:employee_name]),
      sanitize_csv_field(emp[:department_name]),
      sanitize_csv_field(emp[:employment_type]),
      emp[:pay_rate].nil? ? "" : format_currency(emp[:pay_rate]),
      emp[:hours_worked].to_f,
      emp[:overtime_hours].to_f,
      emp[:holiday_hours].to_f,
      emp[:pto_hours].to_f,
      format_currency(emp[:reported_tips]),
      format_currency(emp[:tips_paid_out]),
      format_currency(emp[:bonus]),
      format_currency(emp[:custom_earnings_total]),
      format_currency(emp[:non_taxable_pay]),
      format_currency(emp[:gross_pay]),
      format_currency(emp[:withholding_tax]),
      format_currency(emp[:additional_withholding]),
      format_currency(emp[:social_security_tax]),
      format_currency(emp[:medicare_tax]),
      format_currency(emp[:employer_social_security_tax]),
      format_currency(emp[:employer_medicare_tax]),
      format_currency(PayrollRegisterReconciliation.traditional_retirement(emp)),
      format_currency(PayrollRegisterReconciliation.roth_retirement(emp)),
      format_currency(emp[:employer_retirement_match]),
      format_currency(emp[:employer_roth_retirement_match]),
      format_currency(emp[:straight_loan_deduction]),
      format_currency(emp[:installment_loan_payment]),
      format_currency(emp[:employer_contributions_total]),
      format_currency(emp[:employer_payroll_cost]),
      format_currency(emp[:insurance_payment]),
      format_currency(emp[:custom_deductions_total]),
      format_currency(emp[:total_deductions]),
      format_currency(emp[:net_pay]),
      sanitize_csv_field(emp[:check_number]),
      rate_basis(emp),
      format_currency(emp[:withholding_tax].to_d + emp[:additional_withholding].to_d),
      combined_hours(emp).to_s("F"),
      format_currency(PayrollRegisterReconciliation.non_taxable_additions(emp))
    ]
    (provisional? ? [ sanitize_csv_field(report.dig(:meta, :payroll_status_note)) ] : []) + base_row + (historical_loans_column? ? [ format_currency(emp[:historical_loan_deductions_unclassified]) ] : []) + payroll_adjustment_export.values_for(emp).map do |amount|
      amount.nil? ? "" : format_currency(amount)
    end + payroll_field_columns.map do |column|
      amount = payroll_field_amount(emp, column)
      amount.nil? ? "" : format_currency(amount)
    end
  end

  def summary_row
    s = report[:summary] || {}

    (provisional? ? [ sanitize_csv_field(report.dig(:meta, :payroll_status_note)) ] : []) + [
      sanitize_csv_field(summary_label(s)),
      "",
      "",
      "",
      "",
      "",
      total_for(:hours_worked).to_s("F"),
      total_for(:overtime_hours).to_s("F"),
      total_for(:holiday_hours).to_s("F"),
      total_for(:pto_hours).to_s("F"),
      format_currency(total_for(:reported_tips)),
      format_currency(total_for(:tips_paid_out)),
      format_currency(total_for(:bonus)),
      format_currency(total_for(:custom_earnings_total)),
      format_currency(total_for(:non_taxable_pay)),
      format_currency(total_for(:gross_pay)),
      format_currency(total_for(:withholding_tax)),
      format_currency(total_for(:additional_withholding)),
      format_currency(total_for(:social_security_tax)),
      format_currency(total_for(:medicare_tax)),
      format_currency(total_for(:employer_social_security_tax)),
      format_currency(total_for(:employer_medicare_tax)),
      format_currency(payroll_rows.sum(0.to_d) { |worker| PayrollRegisterReconciliation.traditional_retirement(worker) }),
      format_currency(payroll_rows.sum(0.to_d) { |worker| PayrollRegisterReconciliation.roth_retirement(worker) }),
      format_currency(total_for(:employer_retirement_match)),
      format_currency(total_for(:employer_roth_retirement_match)),
      format_currency(total_for(:straight_loan_deduction)),
      format_currency(total_for(:installment_loan_payment)),
      format_currency(total_for(:employer_contributions_total)),
      format_currency(total_for(:employer_payroll_cost)),
      "",
      format_currency(total_for(:custom_deductions_total)),
      format_currency(total_for(:total_deductions)),
      format_currency(total_for(:net_pay)),
      "", "",
      format_currency(total_for(:withholding_tax) + total_for(:additional_withholding)),
      payroll_rows.sum(0.to_d) { |row| combined_hours(row) }.to_s("F"),
      format_currency(payroll_rows.sum(0.to_d) { |worker| PayrollRegisterReconciliation.non_taxable_additions(worker) })
    ] + (historical_loans_column? ? [ format_currency(total_for(:historical_loan_deductions_unclassified)) ] : []) + payroll_adjustment_export.column_totals.map { |total| format_currency(total) } +
      payroll_field_columns.map { |column| format_currency(payroll_rows.sum(0.to_d) { |emp| payroll_field_amount(emp, column).to_d }) }
  end

  def rate_basis(employee)
    PayrollRateBasis.describe(employee)
  end

  def summary_label(summary)
    employee_count = summary[:employee_count] || Array(report.dig(:employees)).size
    contractor_count = summary[:contractor_count] || Array(report.dig(:contractors)).size
    label = "TOTALS (#{employee_count} employees"
    label += ", #{contractor_count} contractors" if contractor_count.to_i.positive?
    "#{label})"
  end

  def total_for(key)
    payroll_rows.sum(0.to_d) { |row| row[key].to_d }
  end

  def combined_hours(emp)
    emp[:combined_hours].present? ? emp[:combined_hours].to_d : %i[hours_worked overtime_hours holiday_hours pto_hours].sum(0.to_d) { |key| emp[key].to_d }
  end

  def format_currency(value)
    format("%.2f", value.to_d)
  end

  # Mitigates CSV formula injection when opened in spreadsheet apps.
  def sanitize_csv_field(value)
    str = value.to_s
    str.start_with?("=", "+", "-", "@", "\t", "\r") ? "'#{str}" : str
  end
end
