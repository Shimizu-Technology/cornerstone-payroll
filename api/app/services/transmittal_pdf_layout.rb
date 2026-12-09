# frozen_string_literal: true

require "prawn"
require "prawn/table"

# The company-agnostic transmittal PDF layout (#978), extracted from
# GeneralTransmittalPdfGenerator so Payroll general transmittals and Tax
# Practice transmittals share one look. It knows nothing about companies,
# organizations or tax clients: a generator hands it the text to print.
#
# A demo document (demo: true) gets the demo footer line on every page
# (demo_text, DemoPdfFooter's by default) and, with watermark:, a faint
# diagonal mark across every page.
class TransmittalPdfLayout
  NAVY = "13243A"
  BLUE = "2256A8"
  PALE_BLUE = "EEF4FC"
  PALE_GOLD = "FFF8E7"
  TEXT_MUTED = "64748B"
  BORDER = "D7DFEA"
  CAUTION = "9A6700"
  WATERMARK_COLOR = "94A3B8"

  # One printed line under an item; color nil prints in TEXT_MUTED.
  Line = Data.define(:text, :color, :style) do
    def initialize(text:, color: nil, style: nil)
      super
    end
  end
  Item = Data.define(:heading, :lines)
  # highlight: a pale gold band instead of pale blue.
  Group = Data.define(:label, :items, :highlight) do
    def initialize(label:, items:, highlight: false)
      super
    end
  end
  # A titled block of text after the notes.
  Section = Data.define(:title, :text)

  attr_reader :title, :subtitle, :prepared_line, :summary_rows, :groups, :total_line, :notes, :numbered_notes,
    :sections, :footer_text, :demo, :demo_text, :watermark

  def initialize(title:, prepared_line:, summary_rows:, groups:, footer_text:, subtitle: nil, total_line: nil,
                 notes: [], numbered_notes: true, sections: [], demo: false, demo_text: nil, watermark: nil)
    @title = title
    @subtitle = subtitle
    @prepared_line = prepared_line
    @summary_rows = summary_rows
    @groups = groups
    @total_line = total_line
    @notes = Array(notes)
    @numbered_notes = numbered_notes
    @sections = sections
    @footer_text = footer_text
    @demo = demo
    @demo_text = demo_text
    @watermark = watermark
  end

  def render
    pdf = PdfUnicodeFont.document(page_size: "LETTER", page_layout: :portrait, margin: [ 42, 46, 42, 46 ])
    render_header(pdf)
    render_summary(pdf)
    render_items(pdf)
    render_notes(pdf)
    render_sections(pdf)
    render_footer(pdf)
    render_watermark(pdf) if demo && watermark.present?
    DemoPdfFooter.draw_prawn_footer(pdf, demo: demo == true, text: demo_text || DemoPdfFooter::TEXT)
    pdf.render
  end

  def self.money(value)
    number = format("%.2f", value.to_f)
    parts = number.split(".")
    parts[0] = parts[0].reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
    "$#{parts.join('.')}"
  end

  def self.date(date)
    date&.strftime("%m/%d/%Y")
  end

  private

  def render_header(pdf)
    y_start = pdf.cursor

    pdf.fill_color NAVY
    pdf.font_size(20) { pdf.text "TRANSMITTAL", style: :bold, character_spacing: 0.5 }
    pdf.move_down 5
    pdf.fill_color BLUE
    pdf.font_size(11) { pdf.text title, style: :bold }
    pdf.move_down 2
    if subtitle.present?
      pdf.fill_color NAVY
      pdf.font_size(9) { pdf.text subtitle }
      pdf.move_down 2
    end
    pdf.fill_color TEXT_MUTED
    pdf.font_size(9) { pdf.text prepared_line }

    pdf.bounding_box([ pdf.bounds.width - 196, y_start ], width: 196) do
      pdf.fill_color NAVY
      pdf.font_size(8) { pdf.text "RECEIPT ACKNOWLEDGMENT", style: :bold, character_spacing: 0.7 }
      pdf.move_down 8
      pdf.fill_color TEXT_MUTED
      pdf.font_size(8) do
        pdf.text "Received by  ____________________"
        pdf.move_down 7
        pdf.text "Date received ___________________"
      end
    end
    pdf.move_cursor_to(y_start - 66)
    pdf.stroke_color BORDER
    pdf.stroke_horizontal_rule
    pdf.move_down 14
  end

  def render_summary(pdf)
    pdf.table(summary_rows, width: pdf.bounds.width, cell_style: { border_color: BORDER, padding: [ 6, 8 ], size: 9 }) do
      column(0).font_style = :bold
      column(0).text_color = TEXT_MUTED
      column(0).background_color = PALE_BLUE
      column(0).width = 130
      column(1).width = pdf.bounds.width - 130
    end
    pdf.move_down 18
  end

  def render_items(pdf)
    pdf.fill_color NAVY
    pdf.font_size(11) { pdf.text "CONTENTS", style: :bold, character_spacing: 0.7 }
    pdf.move_down 9

    if groups.empty?
      pdf.font_size(10) { pdf.text "No items listed.", color: TEXT_MUTED }
      return
    end

    groups.each do |group|
      render_group_heading(pdf, group)
      group.items.each_with_index do |item, idx|
        render_item(pdf, item, idx + 1)
      end
      pdf.move_down 9
    end

    return if total_line.blank?

    pdf.move_down 4
    pdf.stroke_color BORDER
    pdf.stroke_horizontal_rule
    pdf.move_down 6
    pdf.font_size(10) do
      pdf.fill_color NAVY
      pdf.text total_line, style: :bold, align: :right
    end
  end

  def render_item(pdf, item, number)
    pdf.font_size(9) do
      pdf.fill_color NAVY
      pdf.text "#{number}.  #{item.heading}", style: :bold
      pdf.indent(18) do
        pdf.fill_color TEXT_MUTED
        item.lines.each { |line| render_line(pdf, line) }
      end
    end
    pdf.move_down 6
  end

  def render_line(pdf, line)
    pdf.fill_color line.color if line.color
    line.style ? pdf.text(line.text, style: line.style) : pdf.text(line.text)
    pdf.fill_color TEXT_MUTED if line.color
  end

  def render_notes(pdf)
    return if notes.empty?

    pdf.move_down 12
    pdf.stroke_color BORDER
    pdf.stroke_horizontal_rule
    pdf.move_down 8
    pdf.font_size(10) do
      pdf.fill_color NAVY
      pdf.text "NOTES", style: :bold, character_spacing: 0.6
      pdf.move_down 4
      notes.each_with_index do |note, idx|
        pdf.text numbered_notes ? "#{idx + 1})  #{note}" : note
        pdf.move_down 2
      end
    end
  end

  def render_sections(pdf)
    sections.each do |section|
      next if section.text.blank?

      pdf.move_down 12
      pdf.stroke_color BORDER
      pdf.stroke_horizontal_rule
      pdf.move_down 8
      pdf.font_size(10) do
        pdf.fill_color NAVY
        pdf.text section.title, style: :bold, character_spacing: 0.6
        pdf.move_down 4
        pdf.fill_color TEXT_MUTED
        pdf.text section.text
      end
    end
  end

  def render_group_heading(pdf, group)
    pdf.fill_color(group.highlight ? PALE_GOLD : PALE_BLUE)
    pdf.fill_rectangle [ 0, pdf.cursor ], pdf.bounds.width, 22
    pdf.fill_color NAVY
    pdf.bounding_box([ 8, pdf.cursor - 5 ], width: pdf.bounds.width - 16, height: 16) do
      pdf.font_size(8) { pdf.text "#{group.label.upcase}  ·  #{group.items.size}", style: :bold, character_spacing: 0.4 }
    end
    pdf.move_down 5
  end

  def render_footer(pdf)
    pdf.repeat(:all, dynamic: true) do
      pdf.bounding_box([ 0, -8 ], width: pdf.bounds.width, height: 18) do
        pdf.fill_color TEXT_MUTED
        pdf.font_size(7) do
          pdf.text_box "#{footer_text} · Page #{pdf.page_number}", at: [ 0, pdf.bounds.top ], width: pdf.bounds.width,
            height: 18, align: :center, overflow: :shrink_to_fit, min_font_size: 4
        end
      end
    end
  end

  # A faint diagonal mark across the middle of every page.
  def render_watermark(pdf)
    pdf.repeat(:all) do
      pdf.canvas do
        pdf.save_graphics_state do
          pdf.transparent(0.12) do
            pdf.fill_color WATERMARK_COLOR
            center = [ pdf.bounds.width / 2, pdf.bounds.height / 2 ]
            pdf.rotate(35, origin: center) do
              pdf.text_box(watermark, at: [ center[0] - 250, center[1] + 40 ], width: 500, height: 80, size: 72,
                style: :bold, align: :center, valign: :center)
            end
          end
        end
      end
    end
  end
end
