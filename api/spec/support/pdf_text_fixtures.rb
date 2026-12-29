# frozen_string_literal: true

require "prawn"

# Small synthetic PDFs for spec/services/pdf_text_spec.rb, each built to hit
# one way pdf-reader 2.17+ reads text differently from 2.15.1: fixed-width
# tables, column labels, word and character spacing, horizontal scaling,
# repeated spaces, fake bold, a watermark, a rotated page and ActualText.
# Plain Prawn with no Rails, so the digests of what 2.15.1 read from them can
# be taken again outside the app (see the spec).
module PdfTextFixtures
  FONT_DIR = File.expand_path("../../vendor/fonts/liberation-sans", __dir__)

  module_function

  def all
    {
      "fixed_width_table" => fixed_width_table,
      "statement_columns" => statement_columns,
      "spacing_and_scaling" => spacing_and_scaling,
      "fake_bold_and_watermark" => fake_bold_and_watermark,
      "rotated_page" => rotated_page,
      "actual_text" => actual_text
    }
  end

  def document(**options, &block)
    pdf = Prawn::Document.new(info: { CreationDate: Time.utc(2026) }, **options)
    pdf.font_families.update("Sans" => {
      normal: File.join(FONT_DIR, "LiberationSans-Regular.ttf"),
      bold: File.join(FONT_DIR, "LiberationSans-Bold.ttf")
    })
    block.call(pdf)
    pdf.render
  end

  # A Revel-style export: Courier columns padded with spaces, a name that
  # wraps onto two lines, thousands separators and dashes for empty cells.
  def fixed_width_table
    document(page_size: [ 1_000, 700 ], margin: 20) do |pdf|
      pdf.font("Courier")
      pdf.text("Payroll period: 2026-10-19 to 2026-11-01", size: 6)
      header = [ "Employee".ljust(40), "Role".ljust(20), "Ext. ID".ljust(20), "Wage".ljust(20),
        "Regular h.".ljust(20), "Overtime h.".ljust(20), "Doubletime h.".ljust(20), "Regular".ljust(20),
        "Overtime".ljust(20), "Doubletime".ljust(20), "Total Hours".ljust(20), "Total".ljust(20), "Fees" ].join
      pdf.text(header, size: 4)
      [ [ "Benson, Calra R.", "40.00", "-", "600.00", "-", "40.00", "600.00" ],
        [ "Rivera-Santos, Ma", "80.00", "12.50", "1,280.00", "300.00", "92.50", "1,580.00" ] ].each do |name, reg, ot, reg_pay, ot_pay, hours, total|
        pdf.text(name, size: 4) if name.start_with?("Rivera")
        cells = [ name.start_with?("Rivera") ? "Teresa" : name, "-", "-", "-", reg, ot, "-", reg_pay, ot_pay, "-", hours, total, "-" ]
        pdf.text(cells.first.ljust(40) + cells.drop(1).map { |cell| cell.ljust(20) }.join, size: 4)
      end
      pdf.text("Totals".ljust(220) + "132.50".ljust(20) + "2,180.00", size: 4)
    end
  end

  # A statement in the embedded font: labels at the margin, values in a
  # second column, a table whose amounts are right-aligned.
  def statement_columns
    document(margin: 36) do |pdf|
      pdf.font("Sans")
      pdf.text("EARNINGS STATEMENT", size: 12, style: :bold)
      [ [ "Pay Period:", "10/19/2026 - 11/01/2026" ], [ "Pay Date:", "11/06/2026" ], [ "Check No.:", "10452" ] ].each do |label, value|
        y = pdf.cursor
        pdf.draw_text(label, at: [ 0, y - 10 ], size: 9)
        pdf.draw_text(value, at: [ 90, y - 10 ], size: 9)
        pdf.move_down(13)
      end
      pdf.move_down(10)
      pdf.text("EARNINGS", size: 10, style: :bold)
      pdf.table([ %w[Description Hours Rate Current YTD], [ "Regular", "80.00", "15.00", "$1,200.00", "$24,000.00" ],
        [ "Overtime", "2.50", "22.50", "$56.25", "$1,125.00" ] ], cell_style: { size: 8, borders: [] }) do |table|
        table.columns(1..4).align = :right
      end
      pdf.text("Net Pay: $1,061.84", size: 9)
    end
  end

  # Justified text (word spacing), character spacing, a squeezed line
  # (horizontal scaling) and runs of spaces between words.
  def spacing_and_scaling
    document(margin: 36) do |pdf|
      pdf.font("Sans")
      pdf.text("Employee wages, tips and other compensation are reported on this statement for the " \
        "quarter shown above, and the amounts withheld are paid to the Treasurer of Guam.", size: 9, align: :justify)
      pdf.text("RECEIPT ACKNOWLEDGMENT", size: 8, style: :bold, character_spacing: 0.7)
      pdf.horizontal_text_scaling(80) { pdf.text("Total taxes withheld      1,234.56", size: 9) }
      pdf.text("Name     Amount     Date", size: 9)
      pdf.font("Helvetica") { pdf.text("Helvetica words with   spaces", size: 9, align: :justify) }
    end
  end

  # Bold faked by drawing a word twice, and a large diagonal watermark.
  def fake_bold_and_watermark
    document(margin: 36) do |pdf|
      pdf.font("Sans")
      pdf.draw_text("HISTORICAL RECORD", at: [ 0, 600 ], size: 11)
      pdf.draw_text("HISTORICAL RECORD", at: [ 0.3, 600 ], size: 11)
      pdf.draw_text("Pay to the order of Example Payee", at: [ 0, 580 ], size: 9)
      pdf.rotate(30, origin: [ 200, 400 ]) { pdf.draw_text("VOID", at: [ 120, 400 ], size: 72) }
      pdf.draw_text("Amount $500.00", at: [ 300, 580 ], size: 9)
    end
  end

  # A landscape form stored as a portrait page with /Rotate 90.
  def rotated_page
    document(margin: 36) do |pdf|
      pdf.font("Sans")
      pdf.page.dictionary.data[:Rotate] = 90
      pdf.text("Rotated copy title", size: 12)
      pdf.text("Box 1 Wages 12,345.67", size: 9)
    end
  end

  # Text wrapped in marked content that supplies replacement ActualText.
  def actual_text
    document(margin: 36) do |pdf|
      pdf.font("Helvetica")
      pdf.text("Before the span", size: 9)
      pdf.add_content("/Span <</ActualText (fi)>> BDC")
      pdf.draw_text("ligature", at: [ 0, 600 ], size: 9)
      pdf.add_content("EMC")
      pdf.draw_text("After the span", at: [ 0, 580 ], size: 9)
    end
  end
end
