# frozen_string_literal: true

require "prawn"
require "prawn/table"
require "active_support/number_helper"
require_relative "../../lib/number_to_words"

# Generates a 3-part letter-size PDF matching QuickBooks-style check stock.
#
# Layout (top-check, Cornerstone default):
#   Top section    : Check face (payee, date, amount, pay period)
#   Middle section : Stub 1 (4-quadrant earnings/taxes/deductions with YTD)
#   Bottom section : Stub 2 (duplicate of stub 1)
#
# Stub 4-quadrant layout:
#   ┌────────────────────────────────┬──────────────────────────┐
#   │ Employee Name  PAY H R Cur YTD │ TAXES        Current YTD │
#   ├────────────────────────────────┤──────────────────────────┤
#   │ Company        OTHER PAY C YTD │ DEDUCTIONS   Current YTD │
#   ├────────────────────────────────┤──────────────────────────┤
#   │ Period / Date / Memo           │ ┌SUMMARY    Cur    YTD┐ │
#   │                                │ │rows only            │ │
#   │                                │ NET PAY:    $xxx.xx    │
#   │                                │ └─────────────────────┘ │
#   └────────────────────────────────┴──────────────────────────┘
#
class CheckGenerator
  PAGE_WIDTH     = 612.0
  PAGE_HEIGHT    = 792.0
  MARGIN         = 0.0
  SECTION_HEIGHT = PAGE_HEIGHT / 3.0  # ~264 pts / 3.667"
  M              = 16.0               # inner margin for all sections
  MIN_SUMMARY_BOX_WIDTH = 230.0
  DEFAULT_LAYOUT = {
    check_face: {
      date:         { x: 474.0, y: 216.0, width: 112.0, font_size: 10.0 },
      payee:        { x: 64.0,  y: 168.0, width: 320.0, font_size: 10.0 },
      payee_address: { x: 64.0,  y: 102.0, width: 240.0, font_size: 9.0 },
      amount:       { x: 467.0, y: 182.0, width: 120.0, font_size: 10.0 },
      amount_words: { x: 52.0,  y: 136.0, width: 492.0, font_size: 9.0 },
      memo:         { x: 22.0,  y: 64.0,  width: 260.0, font_size: 7.5 },
      signature:    { x: 322.0, y: 10.0,  width: 246.0 }
    },
    stub: {
      left: 16.0,
      right: 16.0,
      y: 0.0,
      left_ratio: 0.56,
      row1_y: 252.0,
      row2_y: 176.0,
      row3_y: 118.0,
      pay_table_y_offset: -10.0,
      other_pay_x_offset: 100.0,
      other_pay_y_offset: -10.0,
      memo_y_offset: -36.0,
      summary_x_offset: 0.0,
      summary_y_offset: 0.0,
      table_height: 56.0,
      table_padding_y: 1.0,
      table_padding_x: 2.0,
      summary_box_h: 48.0,
      summary_padding_y: 1.5,
      summary_padding_x: 2.0
    }
  }.freeze

  attr_reader :payroll_item, :employee, :pay_period, :company

  def self.default_layout_config
    stringify_layout(DEFAULT_LAYOUT)
  end

  def self.resolved_layout_for(company)
    deep_merge(default_layout_config, stringify_layout(company.check_layout_config || {}))
  end

  def self.page_layout_metadata(company)
    top_check = company.check_stock_type != "bottom_check"
    {
      width: PAGE_WIDTH,
      height: PAGE_HEIGHT,
      section_height: SECTION_HEIGHT,
      check_section_bottom: top_check ? (SECTION_HEIGHT * 2) : 0,
      stub1_section_bottom: top_check ? SECTION_HEIGHT : (SECTION_HEIGHT * 2),
      stub2_section_bottom: top_check ? 0 : SECTION_HEIGHT,
      offset_x_points: (company.check_offset_x.to_f * 72).round(1),
      offset_y_points: (company.check_offset_y.to_f * 72).round(1)
    }
  end

  def initialize(payroll_item, company: nil, preview: false)
    @preview = preview
    @payroll_item = payroll_item
    @employee     = payroll_item.employee
    @pay_period   = payroll_item.pay_period
    @company      = company || pay_period.company
  end

  def generate
    render_document(voided: false)
  end

  def generate_voided
    render_document(voided: true)
  end

  def generate_rehearsal_preview
    render_document(rehearsal_preview: true)
  end

  # Keep font subsets and transparency resources in one document. Merging
  # independently rendered previews can discard later pages' VOID glyphs.
  def self.generate_rehearsal_batch(items, company:)
    preload_loan_schedule_lines(items)
    PdfUnicodeFont.document(page_size: [ PAGE_WIDTH, PAGE_HEIGHT ], page_layout: :portrait, margin: MARGIN) do |pdf|
      items.each_with_index do |item, index|
        pdf.start_new_page unless index.zero?
        new(item, company: company).send(:draw_document, pdf, rehearsal_preview: true)
      end
    end.render
  end

  def self.generate_preview_batch(items, company:)
    preload_loan_schedule_lines(items)
    PdfUnicodeFont.document(page_size: [ PAGE_WIDTH, PAGE_HEIGHT ], page_layout: :portrait, margin: MARGIN) do |pdf|
      items.each_with_index do |item, index|
        pdf.start_new_page unless index.zero?
        new(item, company: company, preview: true).send(:draw_document, pdf)
      end
      PdfPreviewWatermark.apply(pdf)
    end.render
  end

  def self.preload_loan_schedule_lines(items)
    records = Array(items).compact.select { |item| item.is_a?(PayrollItem) && !item.association(:loan_schedule_lines).loaded? }
    return if records.empty?

    ActiveRecord::Associations::Preloader.new(records: records, associations: { loan_schedule_lines: :employee_loan }).call
  end

  def alignment_test
    render_alignment_test
  end

  def filename
    pay_date_token = pay_period.pay_date&.strftime("%Y%m%d") || "undated"
    "check_#{payroll_item.check_number || 'UNASSIGNED'}_#{employee.id}_#{pay_date_token}.pdf"
  end

  # Canonical semantic inputs used by the rendered check and duplicate stubs.
  # Package verification hashes this payload so related-data changes cannot
  # leave an unconfirmed package looking current.
  def render_input_payload
    {
      "source_type" => "payroll_item",
      "source_id" => payroll_item.id,
      "check_stock_type" => company.check_stock_type,
      "company_name" => company.name,
      "check_number" => payroll_item.check_number.to_s,
      "check_date" => format_date(payroll_item.check_date || pay_period.pay_date),
      "payee" => employee.legal_name,
      "payee_address" => employee.full_address.to_s,
      "amount" => fn(payroll_item.net_pay),
      "amount_words" => NumberToWords.convert(payroll_item.net_pay),
      "memo" => resolve_memo_text.to_s,
      "period" => [ format_date(pay_period.start_date), format_date(pay_period.end_date) ],
      "pay_rows" => pay_rows,
      "tax_rows" => tax_rows,
      "other_pay_rows" => other_pay_rows,
      "deduction_rows" => deduction_rows,
      "summary" => {
        "gross" => fn(payroll_item.gross_pay),
        "ytd_gross" => fn(pay_ytd_total),
        "non_taxable_pay" => fn(current_non_taxable_pay),
        "ytd_non_taxable_pay" => fn(ytd_non_taxable_pay),
        "taxes" => fn(cur_taxes),
        "ytd_taxes" => fn(ytd[:taxes]),
        "deductions" => fn(cur_deds),
        "ytd_deductions" => fn(ytd_visible_deds),
        "net_pay" => fn(payroll_item.net_pay),
        "ytd_net_pay" => fn(ytd[:net])
      }
    }
  end

  private

  # -----------------------------------------------------------------------
  # Offsets & section y-origins
  # -----------------------------------------------------------------------
  def ox; (company.check_offset_x.to_f * 72).round(1); end
  def oy; (company.check_offset_y.to_f * 72).round(1); end

  def top_check?
    company.check_stock_type != "bottom_check"
  end

  def check_y;  top_check? ? (SECTION_HEIGHT * 2) : 0;              end
  def stub1_y;  top_check? ? SECTION_HEIGHT       : (SECTION_HEIGHT * 2); end
  def stub2_y;  top_check? ? 0                    : SECTION_HEIGHT;  end

  # -----------------------------------------------------------------------
  # YTD data
  # -----------------------------------------------------------------------
  # The same as-of-check YTD the earnings statement prints: the dated opening
  # balance plus the earlier and current paychecks PayrollStatementYtdSources
  # counts, summed as BigDecimal.
  def ytd
    @ytd ||= begin
      totals = ytd_sources.totals
      taxes = totals.values_at(:withholding_tax, :social_security_tax, :medicare_tax, :additional_withholding).sum
      { gross: totals[:gross], fit: totals[:withholding_tax], ss: totals[:social_security_tax], med: totals[:medicare_tax],
        addl_wh: totals[:additional_withholding], taxes: taxes, net: totals[:net] }
    end
  end

  def cur_taxes
    payroll_item.withholding_tax.to_d + payroll_item.social_security_tax.to_d +
      payroll_item.medicare_tax.to_d + payroll_item.additional_withholding.to_d
  end

  def cur_deds
    statement_deduction_rows.sum(0.to_d) { |row| row.current.to_d }
  end

  # -----------------------------------------------------------------------
  # Main render
  # -----------------------------------------------------------------------
  def render_document(voided: false, rehearsal_preview: false)
    PdfUnicodeFont.document(
      page_size: [ PAGE_WIDTH, PAGE_HEIGHT ], page_layout: :portrait, margin: MARGIN
    ) do |pdf|
      draw_document(pdf, voided: voided, rehearsal_preview: rehearsal_preview)
      PdfPreviewWatermark.apply(pdf) if @preview
    end.render
  end

  def draw_document(pdf, voided: false, rehearsal_preview: false)
    PdfUnicodeFont.ensure_printable!(employee.legal_name, label: "Employee")
    PdfUnicodeFont.ensure_printable!(employee.full_address, label: "Employee address")
    pdf.font(PdfUnicodeFont::FAMILY)
    draw_perforations(pdf)
    draw_check_face(pdf, check_y, voided, rehearsal_preview: rehearsal_preview)
    draw_stub(pdf, stub1_y, voided, rehearsal_preview: rehearsal_preview)
    draw_stub(pdf, stub2_y, voided, rehearsal_preview: rehearsal_preview)
    DemoPdfFooter.draw_check_stub_footer(pdf, stub_bottom: stub2_y, page_width: PAGE_WIDTH, margin_x: M, company: company)
  end

  # -----------------------------------------------------------------------
  # Perforations
  # -----------------------------------------------------------------------
  def draw_perforations(_pdf)
    # The actual physical stock already contains the tear lines/perforations.
    # Drawing them in the PDF makes the preview noisier and interferes with
    # printing on pre-filled check stock, so leave them out.
  end

  # -----------------------------------------------------------------------
  # CHECK FACE  – keep the top third clean like QuickBooks
  # -----------------------------------------------------------------------
  def draw_check_face(pdf, sect_bot, voided, rehearsal_preview: false)
    draw_void_watermark(pdf, sect_bot) if voided || rehearsal_preview
    date_cfg = layout_field(:check_face, :date)
    payee_cfg = layout_field(:check_face, :payee)
    payee_address_cfg = layout_field(:check_face, :payee_address)
    amount_cfg = layout_field(:check_face, :amount)
    words_cfg = layout_field(:check_face, :amount_words)
    memo_cfg = layout_field(:check_face, :memo)

    # ---- Date (top-right) — use per-item override if set ----
    effective_check_date = payroll_item.check_date || pay_period.pay_date
    pdf.bounding_box([ date_cfg["x"].to_f + ox, sect_bot + date_cfg["y"].to_f + oy ], width: date_cfg["width"].to_f) do
      pdf.font_size(date_cfg["font_size"].to_f) { pdf.text format_date(effective_check_date), align: :right }
    end

    # ---- Payee name (left) + amount (right) ----
    payee_size = payee_cfg["font_size"].to_f
    pdf.text_box employee.legal_name,
      at: [ payee_cfg["x"].to_f + ox, sect_bot + payee_cfg["y"].to_f + oy ],
      width: payee_cfg["width"].to_f, height: 18, size: payee_size,
      overflow: :shrink_to_fit, min_font_size: [ payee_size, 6 ].min
    pdf.bounding_box([ payee_address_cfg["x"].to_f + ox, sect_bot + payee_address_cfg["y"].to_f + oy ], width: payee_address_cfg["width"].to_f, height: 32) do
      address_lines = employee.full_address.to_s.split("\n").map(&:strip).reject(&:blank?).first(3)
      if address_lines.any?
        pdf.font_size(payee_address_cfg["font_size"].to_f) do
          pdf.text address_lines.join("\n"), leading: 0.5
        end
      end
    end
    pdf.bounding_box([ amount_cfg["x"].to_f + ox, sect_bot + amount_cfg["y"].to_f + oy ], width: amount_cfg["width"].to_f) do
      pdf.font_size(amount_cfg["font_size"].to_f) { pdf.text fn(payroll_item.net_pay), align: :right }
    end

    # ---- Amount in words ----
    pdf.bounding_box([ words_cfg["x"].to_f + ox, sect_bot + words_cfg["y"].to_f + oy ], width: words_cfg["width"].to_f) do
      pdf.font_size(words_cfg["font_size"].to_f) { pdf.text NumberToWords.convert(payroll_item.net_pay) }
    end

    # ---- Memo (bottom of check stock face) ----
    pdf.bounding_box([ memo_cfg["x"].to_f + ox, sect_bot + memo_cfg["y"].to_f + oy ], width: memo_cfg["width"].to_f) do
      pdf.font_size(memo_cfg["font_size"].to_f) do
        pdf.text resolve_memo_text
      end
    end
  end

  # -----------------------------------------------------------------------
  # STUB – Cornerstone 4-quadrant layout
  # -----------------------------------------------------------------------
  def draw_stub(pdf, sect_bot, voided, rehearsal_preview: false)
    stub_cfg = layout_section(:stub)
    usable = PAGE_WIDTH - stub_cfg["left"].to_f - stub_cfg["right"].to_f
    left_w = usable * stub_cfg["left_ratio"].to_f
    right_w = usable - left_w
    lx = stub_cfg["left"].to_f + ox
    rx = lx + left_w
    sy = stub_cfg["y"].to_f + oy

    # Row heights (approximate, content-driven)
    row1_top = sect_bot + stub_cfg["row1_y"].to_f + sy
    row2_top = sect_bot + stub_cfg["row2_y"].to_f + sy
    row3_top = sect_bot + stub_cfg["row3_y"].to_f + sy

    # ================================================================
    # ROW 1:  PAY (left)  |  TAXES (right)
    # ================================================================
    pdf.font_size(7) do
      pdf.draw_text employee.legal_name, at: [ lx, row1_top ], style: :bold
    end

    table_y1 = row1_top + stub_cfg["pay_table_y_offset"].to_f

    pay_height = draw_section_table(pdf,
      x: lx, y: table_y1, w: left_w - 8,
      title: "PAY",
      columns: %w[Hours Rate Current YTD],
      col_ratios: [ 0.28, 0.14, 0.14, 0.22, 0.22 ],
      rows: pay_rows,
      table_height: stub_cfg["table_height"].to_f,
      padding_y: stub_cfg["table_padding_y"].to_f,
      padding_x: stub_cfg["table_padding_x"].to_f,
      max_height: table_y1 - sect_bot - 80.0,
      min_scale: 1.0
    )

    taxes_height = draw_section_table(pdf,
      x: rx, y: table_y1, w: right_w,
      title: "TAXES",
      columns: %w[Current YTD],
      col_ratios: [ 0.46, 0.27, 0.27 ],
      rows: tax_rows,
      table_height: stub_cfg["table_height"].to_f,
      padding_y: stub_cfg["table_padding_y"].to_f,
      padding_x: stub_cfg["table_padding_x"].to_f
    )

    # ================================================================
    # ROW 2:  OTHER PAY (left)  |  DEDUCTIONS (right)
    # ================================================================
    table_y2 = [ row2_top, table_y1 - pay_height - 6.0 ].min

    other_pay_height = draw_section_table(pdf,
      x: lx, y: table_y2, w: left_w - 8,
      title: "OTHER PAY",
      columns: %w[Current YTD],
      col_ratios: [ 0.46, 0.27, 0.27 ],
      rows: other_pay_rows,
      table_height: stub_cfg["table_height"].to_f,
      padding_y: stub_cfg["table_padding_y"].to_f,
      padding_x: stub_cfg["table_padding_x"].to_f
    )
    memo_clearance = [ 52.0, -stub_cfg["memo_y_offset"].to_f + 16.0 ].max
    if table_y2 - other_pay_height - 6.0 < sect_bot + memo_clearance
      raise ReportValidationError, "The earnings cannot fit readably on this check stock. Use a separate earnings statement or adjust the stub layout. No work dates or earnings were omitted."
    end

    # The right column flows independently: use the space below taxes, and
    # reserve the expanded summary plus NET PAY before rendering deductions.
    deductions_top = table_y1 - taxes_height - 6.0
    requested_shift = [ stub_cfg["summary_x_offset"].to_f, 0.0 ].max
    maximum_shift = [ right_w - MIN_SUMMARY_BOX_WIDTH, 0.0 ].max
    summary_x = rx + [ requested_shift, maximum_shift ].min
    summary_w = right_w - (summary_x - rx)
    summary_table = build_summary_table(pdf, summary_w, stub_cfg)
    summary_height = summary_box_height(stub_cfg, rendered_height: summary_table.height)
    summary_floor = sect_bot + summary_height + 20.0
    deductions_space = deductions_top - summary_floor - 6.0
    deductions_height = draw_section_table(pdf,
      x: rx, y: deductions_top, w: right_w,
      title: "DEDUCTIONS",
      columns: %w[Current YTD],
      col_ratios: [ 0.46, 0.27, 0.27 ],
      rows: deduction_rows,
      fallback_rows: (base_deduction_rows if has_loan_schedule_notes?),
      table_height: stub_cfg["table_height"].to_f,
      padding_y: stub_cfg["table_padding_y"].to_f,
      padding_x: stub_cfg["table_padding_x"].to_f,
      max_height: deductions_space,
      min_scale: 0.75
    )

    # ================================================================
    # ROW 3:  Period/Date/Memo (left)  |  SUMMARY (right)
    # ================================================================
    details_top = details_block_y(sect_bot, table_y2, row3_top, stub_cfg, other_pay_height)

    pdf.bounding_box([ lx, details_top ], width: left_w) do
      pdf.font_size(6.5) do
        pdf.text "Pay Period", style: :bold
        pdf.text "#{format_date(pay_period.start_date)} - #{format_date(pay_period.end_date)}"
        pdf.move_down 3
        pdf.text "Pay Date", style: :bold
        pdf.text format_date(payroll_item.check_date || pay_period.pay_date)
      end
    end

    # MEMO label
    pdf.bounding_box([ lx, details_top + stub_cfg["memo_y_offset"].to_f ], width: left_w) do
      pdf.font_size(6.5) { pdf.text "MEMO:", style: :bold }
    end

    # SUMMARY box (bordered)
    # Keep the summary inside the right column without making its table too
    # narrow to print monetary values. Legacy offsets may be negative or large.
    draw_summary_box(
      pdf,
      x: summary_x,
      y: summary_box_y(sect_bot, deductions_top, row3_top, stub_cfg, deductions_height, summary_height: summary_height),
      w: summary_w,
      stub_cfg: stub_cfg,
      table: summary_table
    )

    draw_void_watermark(pdf, sect_bot) if voided || rehearsal_preview
  end

  # -----------------------------------------------------------------------
  # Section table helper
  # -----------------------------------------------------------------------
  def draw_section_table(pdf, x:, y:, w:, title:, columns:, col_ratios:, rows:, table_height:, padding_y:, padding_x:, max_height: nil, min_scale: nil, fallback_rows: nil)
    header = [ { content: title, font_style: :bold } ] +
      columns.map { |c| { content: c, font_style: :bold, align: :right } }

    data = [ header ] + rows
    col_widths = col_ratios.map { |r| w * r }
    last_idx = data.length - 1
    has_total = rows.last.is_a?(Array) && rows.last.first.is_a?(Hash) && rows.last.first[:content] == "TOTAL"

    # Validate before entering a Prawn bounding box. An exception escaping its
    # block leaves Prawn's current bounds changed, corrupting the fallback.
    table = pdf.make_table(data, column_widths: col_widths, cell_style: {
      padding: [ padding_y, padding_x ], borders: [], size: 6.5, overflow: :shrink_to_fit
    }) do
      row(0).borders = [ :bottom ]
      row(0).border_color = "999999"
      row(0).background_color = "EEEEEE"
      columns(1..-1).align = :right
      if has_total
        row(last_idx).borders = [ :top ]
        row(last_idx).border_color = "999999"
      end
    end
    # Paper check stubs include loan carry notes only when they fit inside
    # max_height; otherwise fall back to today's rows without notes so a note
    # never triggers a print refusal (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §7).
    if fallback_rows && max_height && table.height > max_height
      return draw_section_table(pdf,
        x: x, y: y, w: w, title: title, columns: columns, col_ratios: col_ratios,
        rows: fallback_rows, table_height: table_height, padding_y: padding_y,
        padding_x: padding_x, max_height: max_height, min_scale: min_scale)
    end
    scale = max_height ? [ 1.0, max_height / table.height ].min : 1.0
    raise Prawn::Errors::CannotFit if min_scale && scale < min_scale

    pdf.bounding_box([ x, y ], width: w) do
      pdf.scale(scale, origin: [ 0, pdf.cursor ]) { table.draw }
    end
    table.height * scale
  rescue Prawn::Errors::CannotFit
    if title == "PAY"
      raise ReportValidationError, "The earnings cannot fit readably on this check stock. Use a separate earnings statement or adjust the stub layout. No work dates or earnings were omitted."
    end
    if title == "DEDUCTIONS"
      return draw_readable_deductions(pdf, x: x, y: y, w: w, data: data, max_height: max_height)
    end
    pdf.bounding_box([ x, y ], width: w) do
      pdf.font_size(6) { pdf.text "[TABLE]", color: "CC0000" }
    end
    table_height
  end

  # A check-stock PDF must not silently omit deductions or insert extra pages
  # into a printer's stock sequence. Keep every row at a readable size. If even
  # this compact list cannot fit, refuse generation with actionable guidance.
  def draw_readable_deductions(pdf, x:, y:, w:, data:, max_height:)
    table = pdf.make_table(data, column_widths: [ w * 0.46, w * 0.27, w * 0.27 ],
      cell_style: { padding: [ 0, 1 ], borders: [], size: 6.5 }) do
      row(0).font_style = :bold
      row(0).borders = [ :bottom ]
      columns(1..2).align = :right
    end
    raise Prawn::Errors::CannotFit if max_height && table.height > max_height

    pdf.bounding_box([ x, y ], width: w) { table.draw }
    table.height
  rescue Prawn::Errors::CannotFit
    raise ReportValidationError, "The deductions cannot fit readably on this check stock. Adjust the stub layout or use a separate earnings statement before printing. No deductions were omitted."
  end

  # -----------------------------------------------------------------------
  # Data row builders
  # -----------------------------------------------------------------------
  def pay_rows
    rows = correction_pay_rows || itemized_pay_rows

    rows << [
      { content: "TOTAL", font_style: :bold }, "", "",
      { content: fn(payroll_item.gross_pay), font_style: :bold },
      { content: fn(pay_ytd_total), font_style: :bold }
    ]
    rows
  end

  # Per-earning YTD prints only where the earnings statement prints it. When
  # the year cannot be attributed row by row, the current rows print with "-",
  # as the statement prints "—", and only the TOTAL carries the YTD.
  def itemized_pay_rows
    attributable = earnings_ytd_breakdown.attributable_rows
    (attributable || earnings_ytd_breakdown.call.reject { |earning| earning.current.zero? }).map do |earning|
      [
        source_earning_labels.call(earning.source_label, compact: true) || stub_label(earning.label),
        earning.hours.present? ? fh(earning.hours) : "-",
        earning.rate.present? ? fn(earning.rate) : "-",
        fn(earning.current),
        attributable ? fn(earning.ytd) : "-"
      ]
    end
  end

  # A correction saved without earning rows prints its own signed lines, as the
  # earnings statement does, rather than rows rebuilt from today's setup.
  def correction_pay_rows
    SignedCorrectionEarnings.call(payroll_item)&.map do |line|
      [ stub_label(line.label), line.hours.nil? ? "-" : fh(line.hours), line.rate.nil? ? "-" : fn(line.rate), fn(line.amount), "-" ]
    end
  end

  def ytd_sources
    @ytd_sources ||= PayrollStatementYtdSources.new(payroll_item)
  end

  def earnings_ytd_breakdown
    @earnings_ytd_breakdown ||= PayrollEarningsYtdBreakdown.new(payroll_item, sources: ytd_sources)
  end

  def source_earning_labels
    @source_earning_labels ||= PayrollSourceEarningLabel.new(payroll_item, source_items: earnings_ytd_breakdown.source_items)
  end

  def pay_ytd_total
    earnings_ytd_breakdown.pay_ytd_total(ytd[:gross])
  end

  # A contractor paycheck has no employee taxes or deductions. The paycheck's
  # saved type decides, not the worker's current one, as on the statement.
  def tax_rows
    return [] if payroll_item.contractor?
    rows = []

    # Build FIT label with W-4 context
    fit_parts = [ PayrollLabels::INCOME_TAX ]
    w4 = paycheck_w4
    w4_notes = []
    w4_notes << "Step2" if ActiveModel::Type::Boolean.new.cast(w4[:step2_multiple_jobs])
    w4_notes << "4a" if w4[:step4a_other_income].to_d.positive?
    w4_notes << "4b" if w4[:step4b_deductions].to_d.positive?
    if payroll_item.withholding_tax_override.present?
      fit_parts << "*Final Override"
    elsif payroll_item.withholding_tax_adjustment.to_f.nonzero?
      fit_parts << format("(Adj %s%s)", payroll_item.withholding_tax_adjustment.to_f.positive? ? "+" : "", fn(payroll_item.withholding_tax_adjustment))
    elsif w4_notes.any?
      fit_parts << "(#{w4_notes.join(',')})"
    end
    rows << [ fit_parts.join(" "), fn(payroll_item.withholding_tax), fn(ytd[:fit]) ]

    rows << [ "Social Security", fn(payroll_item.social_security_tax), fn(ytd[:ss]) ]
    additional = payroll_item.additional_medicare_tax.to_d
    additional_ytd = ytd_sources.additional_medicare_ytd
    rows << [ PayrollLabels::STUB_TAXES.fetch(:medicare), fn(payroll_item.medicare_tax.to_d - additional), fn(ytd[:med] - additional_ytd.to_d) ]
    if additional.nonzero? || additional_ytd.to_d.nonzero?
      rows << [ PayrollLabels::STUB_TAXES.fetch(:additional_medicare), fn(additional), (fn(additional_ytd) if additional_ytd) ]
    end
    if payroll_item.additional_withholding.to_d.nonzero? || ytd[:addl_wh].to_d.nonzero?
      rows << [ PayrollLabels::COMPACT_ADDITIONAL_WITHHOLDING, fn(payroll_item.additional_withholding), fn(ytd[:addl_wh]) ]
    end

    rows << [
      { content: "TOTAL", font_style: :bold },
      { content: fn(cur_taxes), font_style: :bold },
      { content: fn(ytd[:taxes]), font_style: :bold }
    ]
    rows
  end

  # The W-4 this paycheck was calculated with. Items saved before the
  # calculation kept its W-4 fall back to the employee's current form.
  def paycheck_w4
    saved = payroll_item.tax_rule_snapshot.to_h["w4"]
    if saved.is_a?(Hash) && %w[step2_multiple_jobs step4a_other_income step4b_deductions].all? { |key| saved.key?(key) }
      return saved.slice("step2_multiple_jobs", "step4a_other_income", "step4b_deductions").symbolize_keys
    end

    { step2_multiple_jobs: employee.w4_step2_multiple_jobs?, step4a_other_income: employee.w4_step4a_other_income,
      step4b_deductions: employee.w4_step4b_deductions }
  end

  def other_pay_rows
    statement_ytd_breakdown.other_pay.map do |row|
      [ stub_label(row.label), fn(row.current), fn(row.ytd) ]
    end + statement_ytd_breakdown.employer_contributions.map do |row|
      [ stub_label("ER #{row.label}"), fn(row.current), fn(row.ytd) ]
    end
  end

  def deduction_rows
    return [] if payroll_item.contractor?
    return base_deduction_rows unless has_loan_schedule_notes?

    rows = []
    statement_deduction_rows.each do |row|
      rows << [ stub_label(PayrollLabels.deduction(row)), fn(row.current), fn(row.ytd) ]
      loan_schedule_notes.compact_notes_for_row(row).each do |note|
        rows << [ "  #{note}", "", "" ]
      end
    end

    loan_schedule_notes.compact_statement_notes.each do |note|
      rows << [ "  #{note}", "", "" ]
    end

    if statement_deduction_rows.any?
      rows << [
        { content: "TOTAL", font_style: :bold },
        { content: fn(cur_deds), font_style: :bold },
        { content: fn(ytd_visible_deds), font_style: :bold }
      ]
    end
    rows
  end

  def base_deduction_rows
    return [] if payroll_item.contractor?

    rows = statement_deduction_rows.map do |row|
      [ stub_label(PayrollLabels.deduction(row)), fn(row.current), fn(row.ytd) ]
    end

    if rows.any?
      rows << [
        { content: "TOTAL", font_style: :bold },
        { content: fn(cur_deds), font_style: :bold },
        { content: fn(ytd_visible_deds), font_style: :bold }
      ]
    end
    rows
  end

  def loan_schedule_notes
    return @loan_schedule_notes if defined?(@loan_schedule_notes)

    @loan_schedule_notes = LoanSchedules::StatementText.for_payroll_item(payroll_item, breakdown: statement_ytd_breakdown)
  end

  def has_loan_schedule_notes?
    return false unless loan_schedule_notes

    loan_schedule_notes.compact_row_notes.any? || loan_schedule_notes.compact_statement_notes.any?
  end

  def ytd_visible_deds
    statement_deduction_rows.sum(0.to_d) { |row| row.ytd.to_d }
  end

  def statement_deduction_rows
    return [] if payroll_item.contractor?

    statement_ytd_breakdown.deductions
  end

  def statement_ytd_breakdown
    @statement_ytd_breakdown ||= PayrollStatementYtdBreakdown.new(payroll_item, sources: ytd_sources)
  end

  def summary_box_y(sect_bot, deductions_top, default_top, stub_cfg, deductions_height, summary_height: summary_box_height(stub_cfg))
    non_overlapping_top = deductions_top - deductions_height - 6.0
    minimum_top = sect_bot + summary_height + 20.0

    [ [ default_top + stub_cfg["summary_y_offset"].to_f, non_overlapping_top ].min, minimum_top ].max
  end

  def details_block_y(sect_bot, other_pay_top, default_top, stub_cfg, other_pay_height)
    non_overlapping_top = other_pay_top - other_pay_height - 6.0
    memo_clearance = -stub_cfg["memo_y_offset"].to_f + 16.0
    minimum_top = sect_bot + [ 52.0, memo_clearance ].max

    [ [ default_top, non_overlapping_top ].min, minimum_top ].max
  end

  # -----------------------------------------------------------------------
  # SUMMARY box (bottom-right, with NET PAY below like QuickBooks)
  # -----------------------------------------------------------------------
  def summary_box_height(stub_cfg, rendered_height: 0.0)
    [ stub_cfg["summary_box_h"].to_f, 5 * (8 + 2 * stub_cfg["summary_padding_y"].to_f) + 6, rendered_height + 6 ].max
  end

  def build_summary_table(pdf, w, stub_cfg)
    inner_w = w - 6
    cw = [ inner_w * 0.38, inner_w * 0.31, inner_w * 0.31 ]

    header = [
      { content: "SUMMARY", font_style: :bold },
      { content: "Current", font_style: :bold },
      { content: "YTD", font_style: :bold }
    ]

    data_rows = [
      [ "Total Pay", fd(payroll_item.gross_pay), fd(pay_ytd_total) ],
      [ "Non-Taxable Pay", fd(current_non_taxable_pay), fd(ytd_non_taxable_pay) ],
      [ "Taxes", fd(cur_taxes), fd(ytd[:taxes]) ],
      [ "Deductions", fd(cur_deds), fd(ytd_visible_deds) ]
    ]

    data = [ header ] + data_rows

    pdf.make_table(data, column_widths: cw, cell_style: {
      padding: [ stub_cfg["summary_padding_y"].to_f, stub_cfg["summary_padding_x"].to_f ], borders: [], size: 6.5
    }) do
      row(0).borders = [ :bottom ]
      row(0).border_color = "999999"
      row(0).background_color = "EEEEEE"
      columns(1..2).align = :right
    end
  rescue Prawn::Errors::CannotFit
    raise ReportValidationError, "The check summary cannot fit this printer layout. Widen the summary column or reduce summary padding before printing."
  end

  def draw_summary_box(pdf, x:, y:, w:, stub_cfg:, table:)
    box_h = summary_box_height(stub_cfg, rendered_height: table.height)
    pdf.stroke_color "333333"
    pdf.line_width 0.8
    pdf.stroke_rectangle [ x, y ], w, box_h
    # Prawn's row-fit check rounds cell positions independently; an exact-height
    # box can paginate its last row. The ink still uses the measured height.
    pdf.bounding_box([ x + 3, y - 3 ], width: w - 6, height: table.height + 0.5) { table.draw }

    net_y = y - box_h - 8
    amount_text = fd(payroll_item.net_pay)
    pdf.font_size(7) do
      pdf.draw_text "NET PAY:", at: [ x + 3, net_y ], style: :bold
    end
    pdf.font_size(9) do
      amount_w = pdf.width_of(amount_text, style: :bold)
      pdf.draw_text amount_text, at: [ x + w - amount_w - 3, net_y ], style: :bold
    end
  end

  def current_non_taxable_pay
    statement_ytd_breakdown.other_pay.sum(0.to_d) { |row| row.current.to_d }
  end

  def ytd_non_taxable_pay
    statement_ytd_breakdown.other_pay.sum(0.to_d) { |row| row.ytd.to_d }
  end

  # -----------------------------------------------------------------------
  # Void watermark
  # -----------------------------------------------------------------------
  def draw_void_watermark(pdf, sect_bot)
    cx = PAGE_WIDTH / 2
    cy = sect_bot + SECTION_HEIGHT / 2
    pdf.save_graphics_state do
      pdf.fill_color "FFCCCC"
      pdf.transparent(0.25) do
        pdf.font_size(90) do
          pdf.rotate(30, origin: [ cx, cy ]) do
            pdf.draw_text "VOID", at: [ cx - 140, cy - 30 ], style: :bold
          end
        end
      end
    end
    pdf.fill_color "000000"
  end

  # -----------------------------------------------------------------------
  # Alignment test
  # -----------------------------------------------------------------------
  def render_alignment_test
    PdfUnicodeFont.document(
      page_size: [ PAGE_WIDTH, PAGE_HEIGHT ], page_layout: :portrait, margin: MARGIN
    ) do |pdf|
      draw_perforations(pdf)
      stub_cfg = layout_section(:stub)
      [ [ check_y, "CHECK FACE" ], [ stub1_y, "STUB 1" ], [ stub2_y, "STUB 2" ] ].each do |sy, label|
        st = sy + SECTION_HEIGHT
        pdf.stroke_color "0000FF"
        pdf.line_width 0.5
        pdf.stroke_rectangle [ M + ox, st - 4 + oy ], PAGE_WIDTH - M * 2, SECTION_HEIGHT - 8
        pdf.bounding_box([ M + 4 + ox, st - 8 + oy ], width: PAGE_WIDTH - M * 2 - 8) do
          pdf.font_size(10) { pdf.text label, style: :bold, color: "0000AA", align: :center }
        end
      end
      %i[date payee amount amount_words memo signature].each do |field|
        cfg = layout_field(:check_face, field)
        draw_alignment_marker(
          pdf,
          x: cfg["x"].to_f + ox,
          y: check_y + cfg["y"].to_f + oy,
          label: "check.#{field}"
        )
      end
      [ stub1_y, stub2_y ].each_with_index do |sect_bot, idx|
        %w[row1_y row2_y row3_y].each_with_index do |row_key, row_idx|
          draw_alignment_marker(
            pdf,
            x: stub_cfg["left"].to_f + ox,
            y: sect_bot + stub_cfg[row_key].to_f + stub_cfg["y"].to_f + oy,
            label: "stub#{idx + 1}.row#{row_idx + 1}"
          )
        end
      end
      pdf.bounding_box([ 0, PAGE_HEIGHT - 4 ], width: PAGE_WIDTH) do
        pdf.font_size(7) do
          pdf.text "ALIGNMENT TEST – Print on plain paper at Actual Size / 100% (never Fit or Shrink).", align: :center, color: "CC0000"
        end
      end
      draw_one_inch_scale_reference(pdf)
    end.render
  end

  # -----------------------------------------------------------------------
  # Formatting helpers
  # -----------------------------------------------------------------------
  def fn(v)  # number without $
    MoneyText.amount(v)
  end

  def fd(v)  # number with $
    MoneyText.currency(v)
  end

  def fmt_nodollar(v)
    fn(v)
  end

  def fh(v)
    return "-" if v.nil? || v.to_f.zero?
    format("%.2f", v.to_f)
  end

  def format_date(d)
    d&.strftime("%m/%d/%Y") || "N/A"
  end

  def resolve_memo_text
    return payroll_item.check_memo if payroll_item.check_memo.present?

    template = company&.check_memo_template.presence
    return "Payroll #{format_date(pay_period.start_date)} - #{format_date(pay_period.end_date)}" unless template

    template
      .gsub("{employee_name}", employee.full_name)
      .gsub("{employee_first_name}", employee.first_name.to_s)
      .gsub("{employee_last_name}", employee.last_name.to_s)
      .gsub("{period_start}", format_date(pay_period.start_date))
      .gsub("{period_end}", format_date(pay_period.end_date))
      .gsub("{pay_date}", format_date(pay_period.pay_date))
      .gsub("{check_number}", @preview ? "" : payroll_item.check_number.to_s)
      .gsub("{company_name}", company&.name.to_s)
  end

  def label_or(default)
    default
  end

  def stub_label(text)
    # Keep enough of the label to identify distinct fields, while bounding the
    # row height in this fixed-size check stub. Full names remain in reports.
    label = text.to_s
    label.length > 48 ? "#{label[0, 45].rstrip}..." : label
  end

  def layout_section(name)
    layout_config.fetch(name.to_s)
  end

  def layout_field(section, field)
    layout_section(section).fetch(field.to_s)
  end

  def layout_config
    @layout_config ||= self.class.resolved_layout_for(company)
  end

  def self.stringify_layout(value)
    case value
    when Hash
      value.each_with_object({}) { |(key, nested), acc| acc[key.to_s] = stringify_layout(nested) }
    when Array
      value.map { |entry| stringify_layout(entry) }
    else
      value
    end
  end

  def stringify_layout(value)
    self.class.stringify_layout(value)
  end

  def self.deep_merge(base, overrides)
    base.merge(overrides) do |_key, old_value, new_value|
      if old_value.is_a?(Hash) && new_value.is_a?(Hash)
        deep_merge(old_value, new_value)
      else
        new_value
      end
    end
  end

  def deep_merge(base, overrides)
    self.class.deep_merge(base, overrides)
  end

  def draw_alignment_marker(pdf, x:, y:, label:)
    pdf.save_graphics_state do
      pdf.stroke_color "CC0000"
      pdf.fill_color "CC0000"
      pdf.line_width 0.4
      pdf.stroke_line [ x - 6, y ], [ x + 6, y ]
      pdf.stroke_line [ x, y - 6 ], [ x, y + 6 ]
      pdf.font_size(6) { pdf.draw_text label, at: [ x + 8, y + 2 ] }
    end
    pdf.fill_color "000000"
    pdf.stroke_color "000000"
  end

  def draw_one_inch_scale_reference(pdf)
    x = 20
    y = 14
    pdf.save_graphics_state do
      pdf.stroke_color "CC0000"
      pdf.fill_color "CC0000"
      pdf.line_width 0.8
      pdf.stroke_line [ x, y ], [ x + 72, y ]
      pdf.stroke_line [ x, y - 4 ], [ x, y + 4 ]
      pdf.stroke_line [ x + 72, y - 4 ], [ x + 72, y + 4 ]
      pdf.font_size(6) { pdf.draw_text "This line must measure exactly 1 inch", at: [ x + 78, y - 2 ] }
    end
  end
end
