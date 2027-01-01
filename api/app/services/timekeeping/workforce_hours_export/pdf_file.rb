# frozen_string_literal: true

require "prawn"
require "prawn/table"

module Timekeeping
  class WorkforceHoursExport
    # The hours summary PDF (scope totals by worker) and the signable
    # timesheet PDF (one page set per worker, shift by shift, with signature
    # lines) of a WorkforceHoursExport payload. Like the CSVs they read only
    # the payload.
    class PdfFile
      include PdfFooter

      HEADER_BG = "2B4090"
      SECTION_BG = "F0F4FF"
      BORDER = "CCCCCC"
      TEXT_DARK = "1A1A2E"
      TEXT_MUTED = "666666"
      CELL = { size: 8, padding: [ 4, 4 ], border_color: BORDER, text_color: TEXT_DARK }.freeze
      ESTIMATE_CELL_LABEL = MISSING_CLOCK_OUT_LABEL.sub(", ", ",\n").freeze
      # The Letter page has 540 points between the margins. Keep a long name or
      # the estimate note from squeezing the hours into narrower columns.
      SUMMARY_COLUMN_WIDTHS = [ 120, 36, 44, 46, 44, 44, 48, 48, 48, 62 ].freeze
      TIMESHEET_COLUMN_WIDTHS = [ 76, 42, 42, 53, 60, 42, 44, 45, 49, 87 ].freeze

      def initialize(payload, kind:)
        @payload = payload
        @kind = kind
      end

      def timesheet?
        @kind == "timesheet_pdf"
      end

      def filename
        scope = @payload.fetch("scope")
        "workforce-#{timesheet? ? 'timesheets' : 'hours-summary'}-#{scope['from_date']}-to-#{scope['to_date']}.pdf"
      end

      def content_type
        "application/pdf"
      end

      def generate
        pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 36, 36, 50, 36 ])
        pdf.fill_color TEXT_DARK
        timesheet? ? render_timesheets(pdf) : render_summary(pdf)
        demo = @payload.dig("company", "demo") == true
        footer = "#{@payload.dig('company', 'name')} | #{timesheet? ? 'Timesheets' : 'Hours summary'} | Reference #{@payload['reference']}"
        render_with_footer(pdf, DemoPdfFooter.append(footer, demo: demo), font_size: 7, height: demo ? 26 : 16, top: demo ? 30 : 26)
      end

      private

      def hours(seconds)
        WorkforceHoursExport.hours(seconds)
      end

      def scope
        @payload.fetch("scope")
      end

      def date_label(iso)
        Date.iso8601(iso).strftime("%a %b %-d, %Y")
      end

      def time_label(iso)
        iso.present? ? Time.iso8601(iso).strftime("%-I:%M %p") : "Open"
      end

      def render_title(pdf, title, worker: nil)
        pdf.text title, size: 16, style: :bold
        pdf.move_down 4
        lines = [ [ "Company", @payload.dig("company", "name") ] ]
        lines << [ "Worker", worker ] if worker
        lines << [ "Dates", "#{date_label(scope['from_date'])} to #{date_label(scope['to_date'])} (#{scope['timezone']})" ]
        names = scope["review_groups"].map { |group| group["name"] }
        names << WorkforceHoursExport::NO_GROUP_NAME if scope["unassigned_included"]
        lines << [ "Review groups", names.join(", ") ]
        lines << [ "Reference", @payload["reference"] ]
        pdf.table(lines, cell_style: { size: 9, borders: [], padding: [ 1, 6, 1, 0 ] }, column_widths: { 0 => 90 }) do |table|
          table.column(0).font_style = :bold
          table.column(0).text_color = TEXT_MUTED
        end
        pdf.move_down 10
      end

      def styled_table(pdf, rows, header: true, numeric_from: nil, total_row: false, column_widths: nil)
        options = { header: header, width: pdf.bounds.width, cell_style: CELL }
        options[:column_widths] = column_widths if column_widths
        pdf.table(rows, options) do |table|
          table.row(0).background_color = HEADER_BG
          table.row(0).text_color = "FFFFFF"
          table.row(0).font_style = :bold
          table.columns(numeric_from..(rows.first.size - 1)).align = :right if numeric_from
          if total_row
            table.row(-1).font_style = :bold
            table.row(-1).background_color = SECTION_BG
          end
        end
      end

      def render_summary(pdf)
        render_title(pdf, "Hours summary")
        totals = @payload.fetch("totals")
        shifts = @payload.fetch("rows")
        shifts_by_worker = shifts.group_by { |row| row["clock_subject_id"] }
        rows = [ [ "Worker", "Shifts", "Regular", "Overtime", "Worked", "Paid break", "Unpaid break", "Approved", "Waiting", "Needs correction" ] ]
        @payload.fetch("workers").each do |worker|
          worker_label = worker["name"]
          if WorkforceHoursExport.clock_out_total_note(shifts_by_worker.fetch(worker["clock_subject_id"], []))
            worker_label = "#{worker_label}\n#{ESTIMATE_CELL_LABEL}"
          end
          rows << [ worker_label, *summary_figures(worker["totals"]) ]
        end
        total_label = WorkforceHoursExport.clock_out_total_note(shifts) ? "Total\n#{ESTIMATE_CELL_LABEL}" : "Total"
        rows << [ total_label, *summary_figures(totals) ]
        styled_table(pdf, rows, numeric_from: 1, total_row: true, column_widths: SUMMARY_COLUMN_WIDTHS)
        pdf.move_down 8
        if totals["denied_shift_count"].positive?
          denied = "Denied shifts, not counted: #{totals['denied_shift_count']} (#{totals['denied_hours']} hours)"
          denied += " · #{MISSING_CLOCK_OUT_LABEL}" if shifts.any? { |row| !row["counted"] && row["clock_out_missing"] }
          pdf.text denied, size: 8
        end
        render_open_shifts(pdf, @payload.fetch("open_shifts"))
        render_notes(pdf)
      end

      def summary_figures(totals)
        [
          totals["shift_count"].to_s, totals["regular_hours"], totals["overtime_hours"], totals["worked_hours"],
          totals["paid_break_hours"], totals["unpaid_break_hours"], totals["approved_hours"], totals["pending_hours"],
          totals["needs_correction_hours"]
        ]
      end

      def render_timesheets(pdf)
        workers = @payload.fetch("workers")
        if workers.empty?
          render_title(pdf, "Timesheet")
          pdf.text "No counted, denied or open shifts in this scope.", size: 10
          render_notes(pdf)
          return
        end

        rows_by_id = @payload.fetch("rows").index_by { |row| row["shift_id"] }
        workers.each_with_index do |worker, index|
          pdf.start_new_page if index.positive?
          render_title(pdf, "Timesheet", worker: worker["name"])
          totals = worker["totals"]
          shifts = worker["shift_ids"].map { |id| rows_by_id.fetch(id) }
          total_note = WorkforceHoursExport.clock_out_total_note(shifts)
          if shifts.empty?
            # A worker whose only shifts are still open: nothing is counted,
            # and the open shifts below say why.
            pdf.text "No completed shifts in this scope. Time worked is counted once the worker clocks out.", size: 9
          else
            table = [ [ "Date", "In", "Out", "Paid break", "Unpaid break", "Regular", "Overtime", "Worked", "Category", "Review status" ] ]
            shifts.each do |row|
              review_status = WorkforceHoursExport::STATUS_LABELS.fetch(row["review_status"])
              review_status += "\n#{ESTIMATE_CELL_LABEL}" if row["clock_out_missing"]
              table << [
                date_label(row["work_date"]), time_label(row["clocked_in_at"]), time_label(row["clocked_out_at"]),
                hours(row["paid_break_seconds"]), hours(row["unpaid_break_seconds"]), hours(row["regular_seconds"]),
                hours(row["overtime_seconds"]), hours(row["worked_seconds"]), row["work_category"].to_s,
                review_status
              ]
            end
            total_status = "#{totals['shift_count']} counted"
            total_status += "\n#{ESTIMATE_CELL_LABEL}" if total_note
            table << [ "Total", "", "", totals["paid_break_hours"], totals["unpaid_break_hours"], totals["regular_hours"],
                       totals["overtime_hours"], totals["worked_hours"], "", total_status ]
            styled_table(pdf, table, total_row: true, column_widths: TIMESHEET_COLUMN_WIDTHS)
            pdf.move_down 6
            pdf.text "Approved #{totals['approved_hours']} · Waiting for review #{totals['pending_hours']} · " \
                     "Needs correction #{totals['needs_correction_hours']} · Denied, not counted #{totals['denied_hours']}", size: 8
          end
          render_open_shifts(pdf, @payload.fetch("open_shifts").select { |row| row["clock_subject_id"] == worker["clock_subject_id"] })
          render_signatures(pdf, total_note: total_note)
        end
        render_notes(pdf)
      end

      def render_signatures(pdf, total_note:)
        pdf.move_down 14
        pdf.start_new_page if pdf.cursor < (total_note ? 125 : 110)
        pdf.text "#{total_note}. Check the actual time before signing.", size: 9, style: :bold if total_note
        pdf.text "I confirm these hours are a true record of the time worked.", size: 9
        pdf.move_down 26
        width = pdf.bounds.width
        [ [ "Worker signature", "Date" ], [ "Supervisor signature", "Date" ] ].each do |left, right|
          y = pdf.cursor
          pdf.stroke_color TEXT_MUTED
          pdf.stroke_line [ 0, y ], [ width * 0.62, y ]
          pdf.stroke_line [ width * 0.68, y ], [ width, y ]
          pdf.move_down 3
          pdf.text_box left, at: [ 0, pdf.cursor ], width: width * 0.6, size: 8, color: TEXT_MUTED
          pdf.text_box right, at: [ width * 0.68, pdf.cursor ], width: width * 0.3, size: 8, color: TEXT_MUTED
          pdf.move_down 34
        end
      end

      def render_open_shifts(pdf, open_shifts)
        return if open_shifts.empty?

        pdf.move_down 6
        labels = open_shifts.map { |row| "#{row['worker_name']} (#{date_label(row['work_date'])}, in #{time_label(row['clocked_in_at'])})" }
        pdf.text "Open shifts, not counted: #{labels.join('; ')}", size: 8
      end

      def render_notes(pdf)
        pdf.move_down 10
        pdf.fill_color TEXT_MUTED
        @payload.fetch("notes").each { |note| pdf.text note, size: 7.5 }
        pdf.fill_color TEXT_DARK
      end
    end
  end
end
