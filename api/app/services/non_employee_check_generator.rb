# frozen_string_literal: true

require "prawn"
require "prawn/table"
require "active_support/number_helper"
require_relative "../../lib/number_to_words"

# Generates a check PDF for non-employee checks (tax deposits, vendor payments, etc.).
# Uses the same 3-section letter-size layout as CheckGenerator for consistency
# with pre-printed check stock.
class NonEmployeeCheckGenerator
  PAGE_WIDTH     = 612.0
  PAGE_HEIGHT    = 792.0
  MARGIN         = 0.0
  SECTION_HEIGHT = PAGE_HEIGHT / 3.0
  M              = 16.0

  CHECK_FACE_FIELDS = %i[date payee amount amount_words memo].freeze
  DEFAULT_LAYOUT = {
    check_face: CheckGenerator::DEFAULT_LAYOUT.fetch(:check_face).slice(*CHECK_FACE_FIELDS)
  }.freeze

  attr_reader :check, :company, :layout_config_override

  def self.default_layout_config
    stringify_layout(DEFAULT_LAYOUT)
  end

  def self.resolved_layout_for(company, layout_config: nil)
    source_layout = layout_config.nil? ? company.check_layout_config : layout_config
    deep_merge(default_layout_config, stringify_layout(source_layout || {}))
  end

  def initialize(non_employee_check, layout_config: nil, company: nil)
    @check   = non_employee_check
    @company = company || non_employee_check.company
    @layout_config_override = layout_config
  end

  def generate
    render_document(voided: false)
  end

  def generate_voided
    render_document(voided: check.voided?)
  end

  def filename
    date_token = check.created_at.in_time_zone("Pacific/Guam").strftime("%Y%m%d")
    safe_payee = check.payable_to.gsub(/[^a-zA-Z0-9_-]/, "_").first(30)
    "ne_check_#{check.check_number || check.id}_#{safe_payee}_#{date_token}.pdf"
  end

  def render_input_payload
    {
      "source_type" => "non_employee_check",
      "source_id" => check.id,
      "check_stock_type" => company.check_stock_type,
      "check_number" => check.check_number.to_s,
      "check_date" => check_date_str,
      "payee" => check.payable_to.to_s,
      "amount" => fn(check.amount),
      "amount_words" => NumberToWords.convert(check.amount),
      "memo" => check.memo.to_s,
      "payment_detail_rows" => payment_detail_rows,
      "check_info_rows" => check_info_rows,
      "memo_rows" => memo_rows,
      # Keep the original source-date encoding in sealed input fingerprints so a
      # display-only timezone correction does not invalidate saved PDF packages.
      "reference_rows" => reference_rows(created_at: check.created_at)
    }
  end

  private

  def ox; (company.check_offset_x.to_f * 72).round(1); end
  def oy; (company.check_offset_y.to_f * 72).round(1); end

  def top_check?
    company.check_stock_type != "bottom_check"
  end

  def check_y;  top_check? ? (SECTION_HEIGHT * 2) : 0;                end
  def stub1_y;  top_check? ? SECTION_HEIGHT       : (SECTION_HEIGHT * 2); end
  def stub2_y;  top_check? ? 0                    : SECTION_HEIGHT;    end

  def render_document(voided: false)
    PdfUnicodeFont.ensure_printable!(check.payable_to, label: "Payee")
    PdfUnicodeFont.document(
      page_size: [ PAGE_WIDTH, PAGE_HEIGHT ], page_layout: :portrait, margin: MARGIN
    ) do |pdf|
      draw_check_face(pdf, check_y, voided)
      HistoricalCheckWatermark.draw(pdf, x: 0, y: check_y + SECTION_HEIGHT / 2, width: PAGE_WIDTH) if check.caught_up?
      draw_stub(pdf, stub1_y, voided)
      draw_stub(pdf, stub2_y, voided)
      DemoPdfFooter.draw_check_stub_footer(pdf, stub_bottom: stub2_y, page_width: PAGE_WIDTH, margin_x: M, company: company)
    end.render
  end

  # ---------------------------------------------------------------------------
  # CHECK FACE — matches payroll check layout positions
  # ---------------------------------------------------------------------------
  def draw_check_face(pdf, sect_bot, voided)
    draw_void_watermark(pdf, sect_bot, sect_bot + SECTION_HEIGHT) if voided

    date_cfg = layout_field(:date)
    payee_cfg = layout_field(:payee)
    amount_cfg = layout_field(:amount)
    words_cfg = layout_field(:amount_words)
    memo_cfg = layout_field(:memo)

    # Date (top-right)
    pdf.bounding_box([ date_cfg["x"].to_f + ox, sect_bot + date_cfg["y"].to_f + oy ], width: date_cfg["width"].to_f) do
      pdf.font_size(date_cfg["font_size"].to_f) { pdf.text check_date_str, align: :right }
    end

    # Payee (left)
    pdf.bounding_box([ payee_cfg["x"].to_f + ox, sect_bot + payee_cfg["y"].to_f + oy ], width: payee_cfg["width"].to_f) do
      pdf.font_size(payee_cfg["font_size"].to_f) { pdf.text check.payable_to }
    end

    # Amount (right)
    pdf.bounding_box([ amount_cfg["x"].to_f + ox, sect_bot + amount_cfg["y"].to_f + oy ], width: amount_cfg["width"].to_f) do
      pdf.font_size(amount_cfg["font_size"].to_f) { pdf.text fn(check.amount), align: :right }
    end

    # Amount in words
    pdf.bounding_box([ words_cfg["x"].to_f + ox, sect_bot + words_cfg["y"].to_f + oy ], width: words_cfg["width"].to_f) do
      pdf.font_size(words_cfg["font_size"].to_f) { pdf.text NumberToWords.convert(check.amount) }
    end

    # Memo
    pdf.bounding_box([ memo_cfg["x"].to_f + ox, sect_bot + memo_cfg["y"].to_f + oy ], width: memo_cfg["width"].to_f) do
      pdf.font_size(memo_cfg["font_size"].to_f) { pdf.text check.memo.to_s }
    end
  end

  # ---------------------------------------------------------------------------
  # STUB — Professional 4-quadrant layout matching payroll check stubs
  # ---------------------------------------------------------------------------
  def draw_stub(pdf, sect_bot, voided)
    usable = PAGE_WIDTH - M * 2
    left_w = usable * 0.56
    right_w = usable - left_w
    lx = M + ox
    rx = lx + left_w
    sy = oy

    row1_top = sect_bot + 252.0 + sy
    row2_top = sect_bot + 176.0 + sy
    row3_top = sect_bot + 118.0 + sy

    # ================================================================
    # ROW 1:  PAYMENT DETAILS (left)  |  CHECK INFO (right)
    # ================================================================
    pdf.font_size(7) do
      pdf.draw_text check.payable_to, at: [ lx, row1_top ], style: :bold
    end

    draw_section_table(pdf,
      x: lx, y: row1_top - 10, w: left_w - 8,
      title: "PAYMENT DETAILS",
      columns: %w[Amount],
      col_ratios: [ 0.65, 0.35 ],
      rows: payment_detail_rows
    )

    draw_section_table(pdf,
      x: rx, y: row1_top - 10, w: right_w,
      title: "CHECK INFO",
      columns: %w[Value],
      col_ratios: [ 0.45, 0.55 ],
      rows: check_info_rows
    )

    # ================================================================
    # ROW 2:  MEMO / DESCRIPTION (left)  |  REFERENCE (right)
    # ================================================================
    draw_section_table(pdf,
      x: lx, y: row2_top, w: left_w - 8,
      title: "MEMO / DESCRIPTION",
      columns: %w[],
      col_ratios: [ 1.0 ],
      rows: memo_rows
    )

    draw_section_table(pdf,
      x: rx, y: row2_top, w: right_w,
      title: "REFERENCES",
      columns: %w[Value],
      col_ratios: [ 0.45, 0.55 ],
      rows: reference_rows
    )

    # ================================================================
    # ROW 3:  Period / Date (left)  |  SUMMARY (right)
    # ================================================================
    pdf.bounding_box([ lx, row3_top ], width: left_w) do
      pdf.font_size(6.5) do
        if check.pay_period.present?
          pdf.text "Pay Period", style: :bold
          pdf.text DateRangeLabel.join(format_date(check.pay_period.start_date), format_date(check.pay_period.end_date))
          pdf.move_down 3
        end
        pdf.text "Check Date", style: :bold
        pdf.text check_date_str
      end
    end

    # SUMMARY box (bordered) — matches payroll check style
    draw_summary_box(pdf, x: rx - 18, y: row3_top, w: right_w)

    draw_void_watermark(pdf, sect_bot, sect_bot + SECTION_HEIGHT) if voided
  end

  # ---------------------------------------------------------------------------
  # Section table helper (same approach as CheckGenerator)
  # ---------------------------------------------------------------------------
  def draw_section_table(pdf, x:, y:, w:, title:, columns:, col_ratios:, rows:)
    return if rows.empty? && columns.empty?

    header = [ { content: title, font_style: :bold } ] +
      columns.map { |c| { content: c, font_style: :bold, align: :right } }

    data = [ header ] + rows
    col_widths = col_ratios.map { |r| w * r }
    last_idx = data.length - 1
    has_total = rows.last.is_a?(Array) && rows.last.first.is_a?(Hash) && rows.last.first[:content] == "TOTAL"

    pdf.bounding_box([ x, y ], width: w) do
      pdf.font_size(6.5) do
        pdf.table(data, column_widths: col_widths, cell_style: {
          padding: [ 1, 2 ], borders: [], size: 6.5, overflow: :shrink_to_fit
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
      end
    end
  rescue Prawn::Errors::CannotFit
    pdf.bounding_box([ x, y ], width: w) do
      pdf.font_size(6) { pdf.text "[TABLE]", color: "CC0000" }
    end
  end

  # ---------------------------------------------------------------------------
  # SUMMARY box (bottom-right, bordered with NET AMOUNT)
  # ---------------------------------------------------------------------------
  def draw_summary_box(pdf, x:, y:, w:)
    box_h = 48.0

    pdf.stroke_color "333333"
    pdf.line_width 0.8
    pdf.stroke_rectangle [ x, y ], w, box_h

    inner_w = w - 6
    cw = [ inner_w * 0.55, inner_w * 0.45 ]

    header = [
      { content: "SUMMARY", font_style: :bold },
      { content: "Amount", font_style: :bold }
    ]

    data_rows = [
      [ check_type_label, fd(check.amount) ]
    ]

    data = [ header ] + data_rows

    pdf.bounding_box([ x + 3, y - 3 ], width: inner_w) do
      pdf.font_size(6.5) do
        pdf.table(data, column_widths: cw, cell_style: {
          padding: [ 1.5, 2 ], borders: [], size: 6.5
        }) do
          row(0).borders = [ :bottom ]
          row(0).border_color = "999999"
          row(0).background_color = "EEEEEE"
          columns(1).align = :right
        end
      rescue Prawn::Errors::CannotFit
        pdf.text "[SUMMARY]", size: 6, color: "CC0000"
      end
    end

    net_y = y - box_h - 8
    amount_text = fd(check.amount)
    pdf.font_size(7) do
      pdf.draw_text "CHECK AMOUNT:", at: [ x + 3, net_y ], style: :bold
    end
    pdf.font_size(9) do
      amount_w = pdf.width_of(amount_text, style: :bold)
      pdf.draw_text amount_text, at: [ x + w - amount_w - 3, net_y ], style: :bold
    end
  end

  # ---------------------------------------------------------------------------
  # Data row builders
  # ---------------------------------------------------------------------------
  def payment_detail_rows
    rows = check.voucher_line_items.map do |item|
      label = item.description.to_s
      details = [ item.reference_number, item.service_period ].compact_blank.join(" · ")
      label = "#{label} (#{details})" if details.present?
      [ label, fd(item.amount) ]
    end

    rows << [
      { content: "TOTAL", font_style: :bold },
      { content: fd(check.amount), font_style: :bold }
    ]
    rows
  end

  def check_info_rows
    rows = []
    rows << [ "Check #", check.check_number || "—" ]
    rows << [ "Date", check_date_str ]
    rows << [ "Type", check_type_label ]
    rows
  end

  def memo_rows
    rows = []
    rows << [ check.memo ] if check.memo.present?
    rows << [ check.description ] if check.description.present?
    rows << [ "—" ] if rows.empty?
    rows
  end

  def reference_rows(created_at: check.created_at.in_time_zone("Pacific/Guam"))
    rows = []
    rows << [ "Reference #", check.reference_number ] if check.reference_number.present?
    rows << [ "Confirmation #", check.confirmation_number ] if check.respond_to?(:confirmation_number) && check.confirmation_number.present?
    rows << [ "Tax Period", tax_period_label ] if tax_period_label.present?
    rows << [ "Due Date", format_date(check.due_date) ] if check.respond_to?(:due_date) && check.due_date.present?
    if check.pay_period.present?
      rows << [ "Pay Period", DateRangeLabel.join(format_date(check.pay_period.start_date), format_date(check.pay_period.end_date)) ]
    end
    rows << [ "Created", created_at.strftime("%m/%d/%Y") ]
    rows
  end

  def check_type_label
    {
      "contractor" => "Contractor Payment",
      "tax_deposit" => "Tax Deposit",
      "grt" => "GRT Payment",
      "estimated_tax" => "Estimated Tax",
      "w1_balance" => "W-1 Balance",
      "swica" => "SWICA",
      "child_support" => "Child Support",
      "garnishment" => "Garnishment",
      "vendor" => "Vendor Payment",
      "reimbursement" => "Reimbursement",
      "other" => "Other Payment"
    }[check.check_type] || check.check_type.to_s.titleize
  end

  def check_date_str
    check.effective_payment_date.strftime("%m/%d/%Y")
  end

  def layout_field(field)
    layout_config.fetch("check_face").fetch(field.to_s)
  end

  def layout_config
    @layout_config ||= self.class.resolved_layout_for(company, layout_config: layout_config_override)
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

  def self.deep_merge(base, overrides)
    base.merge(overrides) do |_key, old_value, new_value|
      old_value.is_a?(Hash) && new_value.is_a?(Hash) ? deep_merge(old_value, new_value) : new_value
    end
  end

  def format_date(d)
    d&.strftime("%m/%d/%Y") || "N/A"
  end

  def tax_period_label
    case check.payment_period_type
    when "month"
      return nil if check.tax_year.blank? || check.tax_month.blank?
      "#{Date::MONTHNAMES[check.tax_month]} #{check.tax_year}"
    when "quarter"
      return nil if check.tax_year.blank? || check.tax_quarter.blank?
      "Q#{check.tax_quarter} #{check.tax_year}"
    when "year"
      check.tax_year&.to_s
    end
  end

  def fn(v)
    return "0.00" if v.nil?
    ActiveSupport::NumberHelper.number_to_delimited(format("%.2f", v.to_f))
  end

  def fd(v)
    "$#{fn(v)}"
  end

  def draw_void_watermark(pdf, sect_bot, _sect_top)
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
end
