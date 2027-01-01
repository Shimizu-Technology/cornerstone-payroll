# frozen_string_literal: true

require "csv"

module Timekeeping
  class WorkforceHoursExport
    # The detailed CSV (one row per shift) and the summary CSV (one row per
    # worker) of a WorkforceHoursExport payload. Both read only the payload,
    # so their totals are the PDFs' totals. Text cells are neutralized
    # against spreadsheet formulas; seconds and hours stay numbers.
    class CsvFile
      def initialize(payload, kind:)
        @payload = payload
        @kind = kind
      end

      def filename
        scope = @payload.fetch("scope")
        "workforce-hours-#{@kind == 'detailed_csv' ? 'detailed' : 'summary'}-#{scope['from_date']}-to-#{scope['to_date']}.csv"
      end

      def content_type
        "text/csv; charset=utf-8"
      end

      def generate
        CSV.generate do |csv|
          header(csv)
          @kind == "detailed_csv" ? detailed(csv) : summary(csv)
          csv << []
          @payload.fetch("notes").each { |note| csv << [ text(note) ] }
        end
      end

      private

      def text(value)
        WorkforceAccess.csv_text(value)
      end

      def hours(seconds)
        WorkforceHoursExport.hours(seconds)
      end

      def header(csv)
        scope = @payload.fetch("scope")
        csv << [ @kind == "detailed_csv" ? "Workforce hours: detailed shifts" : "Workforce hours: summary by worker" ]
        csv << [ "Company", text(@payload.dig("company", "name")) ]
        csv << [ "Dates", scope["from_date"], scope["to_date"] ]
        names = scope["review_groups"].map { |group| group["name"] }
        names << WorkforceHoursExport::NO_GROUP_NAME if scope["unassigned_included"]
        csv << [ "Review groups", text(names.join("; ")) ]
        csv << [ "Time zone", scope["timezone"] ]
        csv << [ "Reference", @payload["reference"] ]
        csv << [ "Generated", @payload["generated_at"] ]
        csv << []
      end

      def local(iso)
        return "" if iso.blank?

        Time.iso8601(iso).strftime("%Y-%m-%d %H:%M:%S")
      end

      def detailed(csv)
        csv << [
          "Worker", "Review group", "Work date", "Clock in", "Clock out", "Recorded clock in", "Recorded clock out", "Corrected",
          "Work category", "Site", "Review status", "Counted", "Worked hours", "Regular hours", "Overtime hours",
          "Worked seconds", "Regular seconds", "Overtime seconds", "Paid break seconds", "Unpaid break seconds",
          "Exceptions", "Notes", "Shift reference", "Clock-out note"
        ]
        @payload.fetch("rows").each do |row|
          csv << [
            text(row["worker_name"]), text(row.dig("review_group", "name")), row["work_date"], local(row["clocked_in_at"]),
            local(row["clocked_out_at"]), local(row["original_clocked_in_at"]), local(row["original_clocked_out_at"]),
            row["corrected"] ? "Yes (revision #{row['correction_revision']})" : "No",
            text(row["work_category"]), text(row["site"]), WorkforceHoursExport::STATUS_LABELS.fetch(row["review_status"]),
            row["counted"] ? "Yes" : "No",
            hours(row["worked_seconds"]), hours(row["regular_seconds"]), hours(row["overtime_seconds"]),
            row["worked_seconds"], row["regular_seconds"], row["overtime_seconds"], row["paid_break_seconds"], row["unpaid_break_seconds"],
            text(row["exceptions"].join("; ")), text(row_notes(row)), row["shift_id"],
            (MISSING_CLOCK_OUT_LABEL if row["clock_out_missing"])
          ]
        end
        totals = @payload.fetch("totals")
        csv << [
          "Total counted", "", "", "", "", "", "", "", "", "", "", totals["shift_count"],
          totals["worked_hours"], totals["regular_hours"], totals["overtime_hours"],
          totals["worked_seconds"], totals["regular_seconds"], totals["overtime_seconds"],
          totals["paid_break_seconds"], totals["unpaid_break_seconds"], "", "", "",
          WorkforceHoursExport.clock_out_total_note(@payload.fetch("rows"))
        ]
        open_shifts(csv)
      end

      def summary(csv)
        csv << [
          "Worker", "Review groups", "Shifts counted", "Worked hours", "Regular hours", "Overtime hours", "Paid break hours",
          "Unpaid break hours", "Approved hours", "Waiting for review hours", "Needs correction hours", "Denied hours (not counted)",
          "Denied shifts", "Open shifts", "Worked seconds", "Regular seconds", "Overtime seconds", "Paid break seconds", "Unpaid break seconds",
          "Clock-out note"
        ]
        rows = @payload.fetch("rows")
        rows_by_worker = rows.group_by { |row| row["clock_subject_id"] }
        @payload.fetch("workers").each do |worker|
          note = WorkforceHoursExport.clock_out_total_note(rows_by_worker.fetch(worker["clock_subject_id"], []), include_denied: true)
          csv << [ text(worker["name"]), text(worker["review_groups"].join("; ")), *figures(worker["totals"], worker["open_shift_count"]), note ]
        end
        csv << [
          "Total", "", *figures(@payload.fetch("totals"), @payload.fetch("open_shifts").size),
          WorkforceHoursExport.clock_out_total_note(rows, include_denied: true)
        ]
      end

      def figures(totals, open_count)
        [
          totals["shift_count"], totals["worked_hours"], totals["regular_hours"], totals["overtime_hours"],
          totals["paid_break_hours"], totals["unpaid_break_hours"], totals["approved_hours"], totals["pending_hours"],
          totals["needs_correction_hours"], totals["denied_hours"], totals["denied_shift_count"], open_count,
          totals["worked_seconds"], totals["regular_seconds"], totals["overtime_seconds"], totals["paid_break_seconds"],
          totals["unpaid_break_seconds"]
        ]
      end

      def row_notes(row)
        labels = []
        labels << "Recovered shift" if row["recovered"]
        labels << "Overtime not calculated" if row["notes"].include?("overtime_not_calculated")
        labels << "Workweek not confirmed" if row["notes"].include?("workweek_unconfirmed")
        labels.join("; ")
      end

      def open_shifts(csv)
        return if @payload.fetch("open_shifts").empty?

        csv << []
        csv << [ "Open shifts (not counted)", "Work date", "Clock in", "Review group" ]
        @payload.fetch("open_shifts").each do |row|
          csv << [ text(row["worker_name"]), row["work_date"], local(row["clocked_in_at"]), text(row.dig("review_group", "name")) ]
        end
      end
    end
  end
end
