# frozen_string_literal: true

require "prawn"
require "prawn/table"

module Timekeeping
  class WorkSummary
    # PDF of a WorkSummary payload: who, which company and period, the
    # client, category and task rows, the grand total, totals by status and
    # source, and the notes. Like the CSV it reads only the payload.
    class Pdf
      include PdfFooter

      BANNER_HEIGHT = 52
      NUMERIC_COLUMN_WIDTH = 50
      TEXT_COLUMN_SHARES = [ 0.35, 0.3, 0.35 ].freeze
      HEADER_BG = "2B4090"
      SECTION_BG = "F0F4FF"
      HIGHLIGHT_BG = "E8F5E9"
      BORDER_GRAY = "CCCCCC"
      TEXT_DARK = "1A1A2E"
      TEXT_MUTED = "666666"

      def initialize(payload)
        @payload = payload
      end

      def filename
        WorkSummary.export_filename(@payload, "pdf")
      end

      def generate
        pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 36, 36, 50, 36 ])
        render_header(pdf)
        render_rows(pdf)
        render_breakdowns(pdf)
        render_notes(pdf)

        footer = [ @payload.dig("company", "name"), "Work summary", @payload.dig("period", "label") ].compact.join(" — ")
        demo = @payload.dig("company", "demo") == true
        render_with_footer(pdf, DemoPdfFooter.append(footer, demo: demo), font_size: 7, height: demo ? 26 : 16, top: demo ? 30 : 26)
      end

      private

      def render_header(pdf)
        pdf.fill_color HEADER_BG
        pdf.fill_rectangle [ pdf.bounds.left, pdf.bounds.top ], pdf.bounds.width, BANNER_HEIGHT
        pdf.fill_color "FFFFFF"
        pdf.bounding_box([ pdf.bounds.left + 12, pdf.bounds.top - 10 ], width: pdf.bounds.width - 24) do
          pdf.font_size(18) { pdf.text "Work summary", style: :bold }
          pdf.font_size(10) { pdf.text [ @payload.dig("company", "name"), @payload.dig("period", "label") ].join(" — ") }
        end
        pdf.fill_color TEXT_DARK
        pdf.move_cursor_to pdf.bounds.top - BANNER_HEIGHT - 14

        rows = [
          [ "Worker", @payload.dig("worker", "name").to_s ],
          [ "Company", @payload.dig("company", "name").to_s ],
          [ @payload.dig("period", "source_label").to_s, "#{@payload.dig('period', 'label')} (#{@payload.dig('period', 'start_date')} to #{@payload.dig('period', 'end_date')})" ],
          [ "Total hours", @payload.dig("totals", "hours").to_s ]
        ]
        pdf.table(rows.map { |label, value| [ { content: label, font_style: :bold }, value ] },
          width: pdf.bounds.width, cell_style: { size: 9, padding: [ 4, 8 ], border_color: BORDER_GRAY, text_color: TEXT_DARK }) do
          column(0).background_color = SECTION_BG
          column(0).width = 120
        end
        pdf.move_down 14
      end

      def render_rows(pdf)
        statuses = @payload.fetch("statuses")
        pdf.font_size(11) { pdf.text "Hours by client, category and task", style: :bold }
        pdf.move_down 4

        rows = WorkSummary.rows(@payload)
        if rows.empty?
          pdf.fill_color TEXT_MUTED
          pdf.font_size(9) { pdf.text "No hours recorded in this period." }
          pdf.fill_color TEXT_DARK
          pdf.move_down 12
          return
        end

        header = [ "Client", "Category", "Task", "Hours", *statuses.map { |row| row["label"] } ]
        body = rows.map do |row|
          [ row["client"], row["category"], row["task"], row["hours"], *statuses.map { |status| row.dig("by_status", status["key"], "hours") } ]
        end
        totals = @payload.fetch("totals")
        total = [ { content: "Total", font_style: :bold, colspan: 3 }, totals["hours"],
                  *statuses.map { |status| totals.dig("by_status", status["key"], "hours") } ]
        numeric_from = 3
        pdf.table([ header ] + body + [ total ], width: pdf.bounds.width, header: true,
          column_widths: column_widths(pdf.bounds.width, statuses.size + 1),
          cell_style: { size: 8, padding: [ 4, 5 ], border_color: BORDER_GRAY, text_color: TEXT_DARK }) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          row(-1).background_color = HIGHLIGHT_BG
          row(-1).font_style = :bold
          columns(numeric_from..(numeric_from + statuses.size)).align = :right
        end
        pdf.move_down 14
      end

      # The numbers keep a fixed width so long client, category and task names
      # wrap inside their own columns instead of squeezing the hours.
      def column_widths(width, numeric_count)
        text_width = width - (NUMERIC_COLUMN_WIDTH * numeric_count)
        TEXT_COLUMN_SHARES.map { |share| text_width * share } + Array.new(numeric_count, NUMERIC_COLUMN_WIDTH)
      end

      def render_breakdowns(pdf)
        totals = @payload.fetch("totals")
        pdf.start_new_page if pdf.cursor < 140
        pdf.font_size(11) { pdf.text "Totals by status and source", style: :bold }
        pdf.move_down 4
        rows = @payload.fetch("statuses").map { |status| [ status["label"], totals.dig("by_status", status["key"], "hours") ] } +
          @payload.fetch("sources").map { |source| [ source["label"], totals.dig("by_source", source["key"], "hours") ] }
        pdf.table([ [ "", "Hours" ] ] + rows, width: pdf.bounds.width / 2,
          cell_style: { size: 9, padding: [ 4, 8 ], border_color: BORDER_GRAY, text_color: TEXT_DARK }) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          column(1).align = :right
        end
        pdf.move_down 14
      end

      def render_notes(pdf)
        pdf.fill_color TEXT_MUTED
        pdf.font_size(8) do
          @payload.fetch("notes").each { |note| pdf.text note }
          pdf.move_down 4
          pdf.text "Generated #{@payload['generated_at']}"
        end
        pdf.fill_color TEXT_DARK
      end
    end
  end
end
