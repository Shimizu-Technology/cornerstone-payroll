# frozen_string_literal: true

require "prawn"
require "prawn/table"

# Generates a Transmittal Log PDF — the cover document listing everything
# being delivered to the client for a pay period.
# Layout mirrors the Excel transmittal template used by Cornerstone.
class TransmittalLogPdfGenerator
  HEADER_COLOR = "2B4090"
  TEXT_MUTED   = "666666"

  REPORT_LIST = [
    "Payroll Summary by Employee",
    "Deductions and Contributions Report",
    "Paycheck History",
    "Retirement Plans Report",
    "Employee Installment Loan Report"
  ].freeze

  def self.default_notes(pay_period, include_additional: true, legacy_label: false)
    items = pay_period.payroll_items.financially_reportable.reportable
    fit = include_additional ? items.sum { |item| item.total_income_tax_withheld } : items.sum(:withholding_tax)
    fica = items.sum(:social_security_tax) + items.sum(:employer_social_security_tax) +
      items.sum(:medicare_tax) + items.sum(:employer_medicare_tax)
    notes = []
    notes << "FICA Obligation (Social Security & Medicare): #{ActiveSupport::NumberHelper.number_to_currency(fica)}" if fica.positive?
    deposit_label = legacy_label ? "FIT Deposit Total" : "#{PayrollLabels::INCOME_TAX} deposit total"
    notes << "#{deposit_label}: #{ActiveSupport::NumberHelper.number_to_currency(fit)} — check to Treasurer of Guam for DRT" if fit.positive?
    notes
  end

  attr_reader :pay_period, :company, :options

  # @param pay_period [PayPeriod]
  # @param options [Hash] optional overrides:
  #   - preparer_name: "Dafne M Shimizu, CPA"
  #   - notes: ["EFTPS payment...", "401K upload..."]
  #   - report_list: ["Retirement Plans Report", ...]
  def initialize(pay_period, options = {})
    @pay_period = pay_period
    @company = pay_period.company
    @options = options
  end

  def generate
    pdf = PdfUnicodeFont.document(page_size: "LETTER", page_layout: :portrait, margin: [ 36, 50, 36, 50 ])
    render_document(pdf)
    DemoPdfFooter.draw_prawn_footer(pdf, company: company)
    pdf.render
  end

  def filename
    "transmittal_log_#{pay_period.start_date}_to_#{pay_period.end_date}.pdf"
  end

  private

  def render_document(pdf)
    render_header(pdf)
    render_dates(pdf)
    render_documents_provided(pdf)
    render_tax_obligations(pdf)
    render_notes(pdf)
  end

  def render_header(pdf)
    preparer = options[:preparer_name] || "Cornerstone Tax Services"

    y_start = pdf.cursor

    pdf.font_size(14) { pdf.text preparer, style: :bold, color: HEADER_COLOR }
    pdf.move_down 2
    pdf.font_size(12) { pdf.text "Transmittal", style: :bold }
    pdf.move_down 2
    pdf.font_size(11) { pdf.text company.name }
    left_bottom = pdf.cursor

    pdf.font_size(9) do
      pdf.bounding_box([ pdf.bounds.width - 200, y_start ], width: 200) do
        pdf.text "Received by: _____________________"
        pdf.move_down 6
        pdf.text "Date Rec'd: ______________________"
      end
    end
    pdf.move_cursor_to(left_bottom - 12)
  end

  def render_dates(pdf)
    pdf.font_size(10) do
      label_width = 80
      pdf.text_box "Date:", at: [ 0, pdf.cursor ], width: label_width
      pdf.text_box transmittal_date.strftime("%m/%d/%Y"), at: [ label_width, pdf.cursor ]
      pdf.move_down 16
      pdf.text_box "Pay Day:", at: [ 0, pdf.cursor ], width: label_width
      pdf.text_box pay_period.pay_date.strftime("%m/%d/%Y"), at: [ label_width, pdf.cursor ]
      pdf.move_down 16
      pdf.text_box "Work Period:", at: [ 0, pdf.cursor ], width: label_width
      pdf.text_box DateRangeLabel.join(pay_period.start_date.strftime("%m/%d/%Y"), pay_period.end_date.strftime("%m/%d/%Y")), at: [ label_width, pdf.cursor ]
      pdf.move_down 16
    end
    pdf.move_down 10
  end

  def payroll_check_numbers
    if options.key?(:payroll_check_numbers)
      return Array(options[:payroll_check_numbers]).map(&:to_s).map(&:strip).reject(&:blank?)
    end

    pay_period.payroll_items
      .not_voided.reportable
      .where.not(check_number: nil)
      .pluck(:check_number)
      .map(&:to_s)
      .sort_by { |number| [ number.match?(/\A\d+\z/) ? 0 : 1, number.to_i, number ] }
  end

  def format_check_type(value)
    text = value.to_s
    return "GRT" if text.casecmp("grt").zero?

    text.titleize
  end

  def transmittal_date
    value = options[:transmittal_date]
    return value if value.is_a?(Date)
    return Date.iso8601(value.to_s) if value.present?

    Date.current
  rescue ArgumentError
    Date.current
  end

  def render_documents_provided(pdf)
    pdf.font_size(11) { pdf.text "Documents Provided to Client:", style: :bold }
    pdf.move_down 8

    item_num = 0
    ne_check_overrides = options[:non_employee_check_numbers] || {}

    # 1) Payroll checks
    check_numbers = payroll_check_numbers

    if check_numbers.any?
      formatted_numbers = CheckNumberRangeFormatter.format(check_numbers)

      item_num += 1
      pdf.font_size(10) do
        pdf.text "#{item_num})  Payroll Checks", style: :bold
        pdf.indent(30) do
          pdf.text "Number of Checks:  #{check_numbers.size}"
          pdf.text "Checks #:  #{formatted_numbers}"
        end
      end
      pdf.move_down 8
    end

    # 2+) Non-employee checks
    # Unnumbered drafts aren't handed over until a number is confirmed;
    # checks recorded through the paper-check catch-up aren't handed over.
    ne_checks = pay_period.non_employee_checks.active.without_unnumbered_drafts.without_catch_ups.order(:id)
    ne_checks.each do |check|
      item_num += 1
      # A paper check paid without a number keeps its blank number: a cover
      # override would print a number no check carries.
      overridden_num = ne_check_overrides[check.id] unless check.paid_without_number?
      check_label = overridden_num.present? ? overridden_num : (check.check_number.present? ? check.check_number : "____")
      type_label = check.check_type.present? ? " (#{format_check_type(check.check_type)})" : ""

      pdf.font_size(10) do
        pdf.text "#{item_num})  Check for #{check.payable_to}#{type_label}", style: :bold
        pdf.indent(30) do
          pdf.text "Check #:  #{check_label}"
          pdf.text "Payable to:  #{check.payable_to}"
          pdf.text "Amount:  #{fmt(check.amount)}"
          pdf.text "For:  #{check.memo}" if check.memo.present?
          pdf.text "Description/Memo:  #{check.description}" if check.description.present?
        end
      end
      pdf.move_down 6
    end

    # Custom manual entries (e.g., hand-written checks, other documents)
    custom_entries = options[:custom_entries] || []
    custom_entries.each do |entry|
      entry = entry.stringify_keys if entry.respond_to?(:stringify_keys)
      next unless entry["title"].present?

      item_num += 1
      title = entry["title"]
      details = Array(entry["details"])

      pdf.font_size(10) do
        pdf.text "#{item_num})  #{title}", style: :bold
        if details.any?
          pdf.indent(30) do
            details.each do |detail|
              pdf.text detail.to_s if detail.present?
            end
          end
        end
      end
      pdf.move_down 6
    end

    # Reports section
    reports = options.key?(:report_list) ? options[:report_list] : default_report_list
    if reports.any?
      item_num += 1
      pdf.font_size(10) do
        pdf.text "#{item_num})  Reports:", style: :bold
        pdf.indent(30) do
          reports.each_with_index do |report, idx|
            pdf.text "#{idx + 1}  #{report}"
          end
        end
      end
      pdf.move_down 8
    end
  end

  def render_tax_obligations(pdf)
    items = pay_period.payroll_items.financially_reportable.reportable
    total_fit  = items.sum { |item| item.total_income_tax_withheld }
    emp_ss     = items.sum(:social_security_tax)
    er_ss      = items.sum(:employer_social_security_tax)
    emp_med    = items.sum(:medicare_tax)
    er_med     = items.sum(:employer_medicare_tax)
    total_fica = emp_ss + er_ss + emp_med + er_med
    total_drt  = total_fit

    return unless total_drt > 0

    pdf.move_down 4
    pdf.stroke_horizontal_rule
    pdf.move_down 8

    pdf.font_size(11) { pdf.text "Employer Tax Obligations", style: :bold }
    pdf.font_size(8) { pdf.text "#{PayrollLabels::INCOME_TAX} deposit plus related FICA obligations for this pay period", color: TEXT_MUTED }
    pdf.move_down 6

    col_width = (pdf.bounds.width - 20) / 2

    pdf.font_size(9) do
      y_top = pdf.cursor

      # Left column: FIT
      pdf.bounding_box([ 0, y_top ], width: col_width) do
        pdf.text PayrollLabels::INCOME_TAX, style: :bold, size: 8
        pdf.move_down 4
        tax_row(pdf, PayrollLabels::INCOME_TAX_WITHHELD, fmt(total_fit))
        pdf.move_down 3
        pdf.stroke_horizontal_rule
        pdf.move_down 3
        tax_row(pdf, "#{PayrollLabels::INCOME_TAX} subtotal", fmt(total_fit), bold: true)
      end

      # Right column: FICA
      pdf.bounding_box([ col_width + 20, y_top ], width: col_width) do
        pdf.text "SOCIAL SECURITY & MEDICARE (FICA)", style: :bold, size: 8
        pdf.move_down 4
        tax_row(pdf, "Employee Social Security (6.2%)", fmt(emp_ss))
        tax_row(pdf, "Employer Social Security (6.2%)", fmt(er_ss))
        tax_row(pdf, "Employee Medicare (1.45%)", fmt(emp_med))
        tax_row(pdf, "Employer Medicare (1.45%)", fmt(er_med))
        pdf.move_down 3
        pdf.stroke_horizontal_rule
        pdf.move_down 3
        tax_row(pdf, "FICA Subtotal", fmt(total_fica), bold: true)
      end
    end

    pdf.move_down 10
    pdf.font_size(11) { pdf.text "Total DRT Deposit", style: :bold }
    pdf.font_size(8) { pdf.text "#{PayrollLabels::INCOME_TAX} only", color: TEXT_MUTED }
    pdf.move_down 2
    pdf.font_size(14) { pdf.text fmt(total_drt), style: :bold, color: "B45309" }
    pdf.move_down 8
  end

  def tax_row(pdf, label, amount, bold: false)
    style = bold ? :bold : :normal
    label_w = pdf.bounds.width - 70
    pdf.text_box label, at: [ 0, pdf.cursor ], width: label_w, style: style
    pdf.text_box amount, at: [ label_w, pdf.cursor ], width: 70, align: :right, style: style
    pdf.move_down 12
  end

  def render_notes(pdf)
    notes = options.key?(:notes) ? options[:notes] : self.class.default_notes(pay_period)
    return if notes.blank?

    pdf.stroke_horizontal_rule
    pdf.move_down 8

    pdf.font_size(10) do
      pdf.text "Notes:", style: :bold
      pdf.move_down 4
      Array(notes).each_with_index do |note, idx|
        pdf.text "#{idx + 1})  #{note}"
        pdf.move_down 2
      end
    end
    pdf.move_down 4
  end

  def default_report_list
    REPORT_LIST
  end

  def fmt(value)
    number = format("%.2f", value.to_f)
    parts = number.split(".")
    parts[0] = parts[0].reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
    "$#{parts.join('.')}"
  end
end
