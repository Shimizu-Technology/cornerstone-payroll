# frozen_string_literal: true

require "prawn"
require "prawn/table"

# W2cSummaryPdfGenerator
#
# Printable W-2c / W-3c correction summary for staff review. Shows masked
# SSNs only, Previously Reported / Correct Information / Difference for each
# employee's changed boxes, and company W-3c totals. Batches that are not
# ready to file or filed carry a DRAFT watermark; demo companies carry a DEMO
# watermark and footer.
class W2cSummaryPdfGenerator
  include PdfFooter

  HEADER_COLOR = "194BAA"
  TEXT_DARK = "111827"
  TEXT_MUTED = "4B5563"
  BORDER_COLOR = "D1D5DB"
  HEADER_BG = "EFF6FF"
  FINAL_STATUSES = %w[ready_to_file filed].freeze

  def initialize(batch:)
    @batch = batch
    @items = batch.items.includes(:employee).to_a
  end

  def generate
    PdfUnicodeFont.ensure_printable!(batch.company.name, label: "Employer")
    items.each { |item| PdfUnicodeFont.ensure_printable!(employee_name(item), label: "Employee") }

    pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 36, 40, 50, 40 ])
    render_header(pdf)
    render_batch_block(pdf)
    render_w3c_totals(pdf)
    items.each { |item| render_item(pdf, item) }

    apply_watermark(pdf)
    base_footer = "W-2c / W-3c Correction Summary — #{batch.company.name} — #{batch.display_name} — CONFIDENTIAL, SSNs MASKED"
    render_with_footer(pdf, DemoPdfFooter.append(base_footer, demo: demo?), font_size: 7, height: demo? ? 26 : 16, top: demo? ? 30 : 26)
  end

  def filename
    slug = batch.company.name.to_s.gsub(/[^0-9A-Za-z]+/, "_").gsub(/\A_|_\z/, "").first(24).presence || "company"
    "w2c_summary_#{slug}_#{batch.tax_year}_#{batch.sequence_number}.pdf"
  end

  def draft?
    !FINAL_STATUSES.include?(batch.status)
  end

  def demo?
    batch.company.demo?
  end

  private

  attr_reader :batch, :items

  def apply_watermark(pdf)
    if draft?
      PdfPreviewWatermark.apply(pdf, label: "DRAFT")
    elsif demo?
      PdfPreviewWatermark.apply(pdf, label: "DEMO")
    end
  end

  def render_header(pdf)
    pdf.font_size(9) { pdf.text "CORNERSTONE PAYROLL", style: :bold, color: HEADER_COLOR }
    pdf.move_down 3
    pdf.font_size(16) { pdf.text "Form W-2c / W-3c Correction Summary", style: :bold, color: TEXT_DARK }
    pdf.move_down 2
    subtitle = "#{batch.company.name} · Tax year #{batch.tax_year} · #{batch.display_name}"
    subtitle = "[DEMO] #{subtitle}" if demo?
    pdf.font_size(10) { pdf.text subtitle, color: TEXT_MUTED }
    pdf.move_down 2
    pdf.font_size(8) { pdf.text "For staff review. This summary is not the agency filing.", color: TEXT_MUTED }
    pdf.move_down 8
    pdf.stroke_color BORDER_COLOR
    pdf.stroke_horizontal_rule
    pdf.move_down 10
  end

  def render_batch_block(pdf)
    rows = [
      [ "Status", batch.status.humanize ],
      [ "Agencies", batch.target_agencies.map { |agency| W2cCorrectionBatch::AGENCY_LABELS.fetch(agency) }.join(" and ") ],
      [ "Employer EIN", batch.company.ein.presence || "Not on file" ],
      [ "Reason", batch.reason_summary.presence || "Not entered" ]
    ]
    batch.target_agencies.each do |agency|
      rows << [ "#{agency.upcase} original", original_label(agency) ]
    end
    if batch.targets?("ssa")
      rows << [ "SSA Complete", batch.ssa_original_complete_verified? ? "Confirmed #{batch.ssa_original_complete_metadata['verified_on']}" : "Not confirmed" ]
    end
    table(pdf, rows.map { |label, value| [ { content: label, font_style: :bold }, value.to_s ] }, column_widths: { 0 => 130 })
    pdf.move_down 12
  end

  def original_label(agency)
    record = batch.original_filing_record_for(agency)
    # Confirmation numbers on in-app filings were never checked for SSNs.
    return "In-app filing, confirmation #{W2c::Fields.redact_ssn_text(record.confirmation_number)} (#{record.status.humanize.downcase})" if record

    reference = batch.external_reference_for(agency)
    return "Not linked" if reference.blank?

    [ reference["provider_label"], reference["confirmation_number"] && "confirmation #{reference['confirmation_number']}",
      reference["original_filed_on"] && "filed #{reference['original_filed_on']}", reference["original_medium"] ].compact.join(", ")
  end

  def render_w3c_totals(pdf)
    totals = W2c::W3cTotals.call(items)
    section_title(pdf, "Company W-3c totals")
    pdf.font_size(9) do
      pdf.text "Employees corrected: #{totals[:employee_count]} · Federal / FICA changes: #{totals[:federal_fica_count]} · Guam withholding changes: #{totals[:guam_withholding_count]}", color: TEXT_MUTED
    end
    pdf.move_down 4
    rows = [ header_row("Box") ]
    W2c::Fields::MONEY_FIELDS.each do |field|
      row = totals[:boxes].fetch(field)
      rows << [ W2c::Fields.label(field), money(row[:before]), money(row[:after]), signed(row[:difference]) ]
    end
    totals[:box12].each do |code, row|
      rows << [ "Box 12 code #{code}", money(row[:before]), money(row[:after]), signed(row[:difference]) ]
    end
    table(pdf, rows, header: true, column_widths: { 0 => 210 }, align_numbers: true)
    pdf.move_down 14
  end

  def render_item(pdf, item)
    before = item.canonical_before
    after = item.canonical_after
    pdf.start_new_page if pdf.cursor < 160
    section_title(pdf, employee_name(item))
    ssn_line = "SSN previously reported: #{item.before_ssn_masked}"
    ssn_line += " · Correct SSN: #{item.after_ssn_masked}" if item.ssn_changed?
    pdf.font_size(9) { pdf.text ssn_line, color: TEXT_MUTED }
    flags = []
    flags << "Federal / FICA" if item.touches_federal_fica?
    flags << "Guam withholding" if item.touches_guam_withholding?
    furnishing = W2cCorrectionItem::FURNISHING_LABELS.fetch(item.furnishing_method)
    furnishing += " on #{PayrollBusinessClock.date_for(item.furnished_at).iso8601}" if item.furnished_at
    pdf.font_size(9) { pdf.text "Affects: #{flags.join(', ').presence || 'Name only'} · Employee copy: #{furnishing}", color: TEXT_MUTED }
    pdf.move_down 4

    rows = [ header_row("Changed item") ]
    item.changed_fields.each do |field|
      case field
      when *W2c::Fields::MONEY_FIELDS
        rows << [ W2c::Fields.label(field), money(before[field]), money(after[field]), signed(item.delta_values[field] || "0.00") ]
      when "box12"
        (before["box12"].keys | after["box12"].keys).sort.each do |code|
          next if before["box12"][code] == after["box12"][code]

          rows << [ "Box 12 code #{code}", money(before["box12"].fetch(code, "0.00")), money(after["box12"].fetch(code, "0.00")),
                    signed(item.delta_values.dig("box12", code) || "0.00") ]
        end
      when "box13"
        W2c::Fields::BOX13_FIELDS.each do |box|
          next if before["box13"][box] == after["box13"][box]

          rows << [ "Box 13 #{box.humanize.downcase}", yes_no(before["box13"][box]), yes_no(after["box13"][box]), "" ]
        end
      when "box14b"
        rows << [ "Box 14b occupation codes", before["box14b"].join(", ").presence || "None", after["box14b"].join(", ").presence || "None", "" ]
      else
        rows << [ field.humanize, before[field].presence || "(blank)", after[field].presence || "(blank)", "" ]
      end
    end
    rows << [ "SSN", item.before_ssn_masked, item.after_ssn_masked, "" ] if item.ssn_changed?
    table(pdf, rows, header: true, column_widths: { 0 => 210 }, align_numbers: true)
    if item.correction_reason.present?
      pdf.move_down 3
      pdf.font_size(8) { pdf.text "Reason: #{item.correction_reason}", color: TEXT_MUTED }
    end
    pdf.move_down 12
  end

  def section_title(pdf, title)
    pdf.font_size(11) { pdf.text title, style: :bold, color: TEXT_DARK }
    pdf.move_down 3
  end

  def header_row(first)
    [ first, "Previously reported", "Correct information", "Difference" ].map { |text| { content: text, font_style: :bold, background_color: HEADER_BG } }
  end

  def table(pdf, rows, header: false, column_widths: {}, align_numbers: false)
    pdf.table(rows, width: pdf.bounds.width, header: header, column_widths: column_widths,
      cell_style: { size: 8.5, padding: [ 3, 6 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(1..3).align = :right if align_numbers && rows.first.size == 4
    end
  end

  def employee_name(item)
    after = item.canonical_after
    [ after["first_name"], after["middle_name"], after["last_name"], after["suffix"] ].reject(&:blank?).join(" ").presence ||
      item.employee&.full_name.to_s
  end

  def money(value)
    amount = BigDecimal(value.to_s)
    whole, cents = format("%.2f", amount.abs).split(".")
    "#{'-' if amount.negative?}$#{whole.reverse.scan(/\d{1,3}/).join(',').reverse}.#{cents}"
  end

  def signed(value)
    amount = BigDecimal(value.to_s)
    return "$0.00" if amount.zero?

    amount.positive? ? "+#{money(amount)}" : money(amount)
  end

  def yes_no(value)
    value ? "Checked" : "Not checked"
  end
end
