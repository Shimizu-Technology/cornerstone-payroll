# frozen_string_literal: true

require "prawn"
require "prawn/table"

module Timekeeping
  class HoursReport
    # The payroll-hours PDF (the period by person, client and category) and
    # the per-employee timesheet PDF (one person's payload, day by day) of an
    # HoursReport payload. Like the CSVs they read only the payload.
    class Pdf
      include PdfFooter

      BANNER_HEIGHT = 52
      HEADER_BG = "2B4090"
      SECTION_BG = "F0F4FF"
      HIGHLIGHT_BG = "E8F5E9"
      WARNING_BG = "FFF4E5"
      BORDER_GRAY = "CCCCCC"
      TEXT_DARK = "1A1A2E"
      TEXT_MUTED = "666666"
      CELL = { size: 8, padding: [ 4, 5 ], border_color: BORDER_GRAY, text_color: TEXT_DARK }.freeze

      def initialize(payload, kind:, reference:)
        @payload = payload
        @kind = kind
        @reference = reference
      end

      def timesheet?
        @kind == "timesheet_pdf"
      end

      def filename
        period = @payload.fetch("period")
        if timesheet?
          slug = @payload.dig("person", "name").to_s.parameterize.first(120).presence || "person"
          "timesheet-#{slug}-#{period['start_date']}-to-#{period['end_date']}.pdf"
        else
          "payroll-hours-#{period['start_date']}-to-#{period['end_date']}.pdf"
        end
      end

      def content_type
        "application/pdf"
      end

      def generate
        pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 36, 36, 50, 36 ])
        render_header(pdf)
        if timesheet?
          render_days(pdf)
          render_signatures(pdf)
        else
          render_people(pdf)
          render_breakdown(pdf, "Hours by client", @payload.fetch("clients"))
          render_breakdown(pdf, "Hours by category", @payload.fetch("categories"))
        end
        render_quality(pdf)
        render_notes(pdf)

        title = timesheet? ? "Timesheet" : "Payroll hours"
        footer = [ @payload.dig("company", "name"), title, @payload.dig("period", "label"), @reference ].compact.join(" — ")
        demo = @payload.dig("company", "demo") == true
        render_with_footer(pdf, DemoPdfFooter.append(footer, demo: demo), font_size: 7, height: demo ? 26 : 16, top: demo ? 30 : 26)
      end

      private

      def statuses
        @payload.fetch("statuses")
      end

      def render_header(pdf)
        title = timesheet? ? "Timesheet" : "Payroll hours"
        pdf.fill_color HEADER_BG
        pdf.fill_rectangle [ pdf.bounds.left, pdf.bounds.top ], pdf.bounds.width, BANNER_HEIGHT
        pdf.fill_color "FFFFFF"
        pdf.bounding_box([ pdf.bounds.left + 12, pdf.bounds.top - 10 ], width: pdf.bounds.width - 24) do
          pdf.font_size(18) { pdf.text title, style: :bold }
          pdf.font_size(10) { pdf.text [ @payload.dig("company", "name"), @payload.dig("period", "label") ].join(" — ") }
        end
        pdf.fill_color TEXT_DARK
        pdf.move_cursor_to pdf.bounds.top - BANNER_HEIGHT - 14

        period = @payload.fetch("period")
        totals = @payload.fetch("totals")
        rows = []
        rows << [ "Person", @payload.dig("person", "name").to_s ] if timesheet?
        rows += [
          [ "Company", @payload.dig("company", "name").to_s ],
          [ period["source_label"].to_s, "#{period['label']} (#{period['start_date']} to #{period['end_date']})" ],
          [ "Total hours", totals["hours"].to_s ],
          [ "Status", @payload["readiness"] == "complete" ? "Complete" : "Draft: unresolved time remains" ],
          [ "Export reference", @reference.to_s ]
        ]
        pdf.table(rows.map { |label, value| [ { content: label, font_style: :bold }, value ] },
          width: pdf.bounds.width, cell_style: CELL.merge(size: 9, padding: [ 4, 8 ])) do
          column(0).background_color = SECTION_BG
          column(0).width = 120
        end
        pdf.move_down 10
        render_status_totals(pdf, totals)
      end

      def render_status_totals(pdf, totals)
        header = [ "Total", *statuses.map { |row| row["label"] } ]
        values = [ totals["hours"], *statuses.map { |status| totals.dig("by_status", status["key"], "hours") } ]
        pdf.table([ header, values ], width: pdf.bounds.width, cell_style: CELL) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          row(1).align = :right
        end
        pdf.move_down 14
      end

      def section(pdf, title)
        pdf.start_new_page if pdf.cursor < 120
        pdf.font_size(11) { pdf.text title, style: :bold }
        pdf.move_down 4
      end

      def empty(pdf, message)
        pdf.fill_color TEXT_MUTED
        pdf.font_size(9) { pdf.text message }
        pdf.fill_color TEXT_DARK
        pdf.move_down 12
      end

      def render_people(pdf)
        section(pdf, "Hours by person")
        people = @payload.fetch("people")
        return empty(pdf, "No hours recorded in this period.") if people.empty?

        header = [ "Person", "Days", "Hours", *statuses.map { |row| row["label"] }, "Flags" ]
        body = people.map do |person|
          flagged = person["by_flag"].sum { |_, value| value["count"] }
          [ person_label(person), person["days"].to_s, person["hours"], *statuses.map { |status| person.dig("by_status", status["key"], "hours") },
            flagged.zero? ? "" : flagged.to_s ]
        end
        totals = @payload.fetch("totals")
        total = [ { content: "Total", font_style: :bold, colspan: 2 }, totals["hours"],
                  *statuses.map { |status| totals.dig("by_status", status["key"], "hours") }, "" ]
        last_numeric = 2 + statuses.size
        pdf.table([ header ] + body + [ total ], width: pdf.bounds.width, header: true, cell_style: CELL,
          column_widths: { 0 => pdf.bounds.width * 0.26 }) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          row(-1).background_color = HIGHLIGHT_BG
          row(-1).font_style = :bold
          columns(1..(last_numeric + 1)).align = :right
        end
        pdf.move_down 14
      end

      def render_breakdown(pdf, title, rows)
        return if rows.empty?

        section(pdf, title)
        header = [ "", "Hours", *statuses.map { |row| row["label"] } ]
        body = rows.map do |row|
          [ row["name"], row["hours"], *statuses.map { |status| row.dig("by_status", status["key"], "hours") } ]
        end
        last_numeric = 1 + statuses.size
        pdf.table([ header ] + body, width: pdf.bounds.width, header: true, cell_style: CELL,
          column_widths: { 0 => pdf.bounds.width * 0.3 }) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          columns(1..last_numeric).align = :right
        end
        pdf.move_down 14
      end

      def render_days(pdf)
        section(pdf, "Day by day")
        rows = @payload.fetch("rows")
        return empty(pdf, "No hours recorded in this period.") if rows.empty?

        header = [ "Date", "Source", "Client · Category · Task", "Hours", "Status", "Flags" ]
        body = rows.map do |row|
          allocation = [ client_name(row), category_name(row), row.dig("task", "name") ].compact_blank.join(" · ")
          allocation = [ allocation, row["description"] ].compact_blank.join("\n")
          times = row["clocked_in_at"] ? "\n#{clock_time(row['clocked_in_at'])}–#{clock_time(row['clocked_out_at'])}" : ""
          [ "#{row['work_date']}#{times}", HoursReport::SOURCE_LABELS.fetch(row["source"]), allocation, row["hours"],
            HoursReport::STATUS_LABELS.fetch(row["status"]), row["flags"].map { |flag| HoursReport::FLAG_LABELS.fetch(flag) }.join(", ") ]
        end
        totals = @payload.fetch("totals")
        total = [ { content: "Total", font_style: :bold, colspan: 3 }, totals["hours"], "", "" ]
        width = pdf.bounds.width
        pdf.table([ header ] + body + [ total ], width: width, header: true, cell_style: CELL,
          column_widths: [ width * 0.14, width * 0.12, width * 0.38, width * 0.08, width * 0.13, width * 0.15 ]) do
          row(0).background_color = SECTION_BG
          row(0).font_style = :bold
          row(-1).background_color = HIGHLIGHT_BG
          row(-1).font_style = :bold
          column(3).align = :right
        end
        pdf.move_down 14
      end

      def render_signatures(pdf)
        pdf.start_new_page if pdf.cursor < 90
        pdf.move_down 18
        width = (pdf.bounds.width - 24) / 2
        top = pdf.cursor
        [ [ "Employee signature and date", 0 ], [ "Reviewer signature and date", width + 24 ] ].each do |label, x|
          pdf.stroke_color BORDER_GRAY
          pdf.stroke_horizontal_line x, x + width, at: top
          pdf.draw_text label, at: [ x, top - 10 ], size: 8
        end
        pdf.move_cursor_to top - 24
      end

      def render_quality(pdf)
        open_sessions = @payload.fetch("open_sessions")
        by_flag = @payload.dig("totals", "by_flag")
        return if by_flag.values.all? { |value| value["count"].zero? }

        section(pdf, "Data quality")
        rows = @payload.fetch("flags").map do |flag|
          value = by_flag.fetch(flag["key"])
          [ flag["label"], value["count"].to_s, value["hours"], flag["note"] ]
        end
        pdf.table([ [ "Flag", "Entries", "Hours", "What it means" ] ] + rows, width: pdf.bounds.width, cell_style: CELL,
          column_widths: { 0 => 80, 1 => 50, 2 => 50 }) do
          row(0).background_color = WARNING_BG
          row(0).font_style = :bold
          columns(1..2).align = :right
        end
        pdf.move_down 6
        unless open_sessions.empty?
          pdf.font_size(8) do
            pdf.text "Open clock sessions, not counted: " +
              open_sessions.map { |row| "#{row.dig('person', 'name')} (#{row['work_date']})" }.join(", ")
          end
        end
        pdf.move_down 12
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

      def person_label(person)
        person["kind"] == "time_only" ? "#{person['name']} (time for costing)" : person["name"].to_s
      end

      def client_name(row)
        return "" if row["source"] == "time_only"

        row.dig("client", "name") || HoursReport::UNASSIGNED_CLIENT
      end

      def category_name(row)
        return "" if row["source"] == "time_only"

        row.dig("category", "name") || HoursReport::NO_CATEGORY
      end

      def clock_time(value)
        value ? Time.iso8601(value).strftime("%-I:%M %p") : "open"
      end
    end
  end
end
