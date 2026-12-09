# frozen_string_literal: true

require "csv"

module Timekeeping
  class WorkSummary
    # CSV of a WorkSummary payload: one row per task, then the totals by
    # status and source and the notes. It reads only the payload, so its
    # numbers are the screen's. Text is neutralized against spreadsheet
    # formulas; hours stay numbers.
    class CsvExport
      def initialize(payload)
        @payload = payload
      end

      def filename
        WorkSummary.export_filename(@payload, "csv")
      end

      def generate
        statuses = @payload.fetch("statuses")
        CSV.generate do |csv|
          csv << [ "Work summary" ]
          csv << [ "Worker", text(@payload.dig("worker", "name")) ]
          csv << [ "Company", text(@payload.dig("company", "name")) ]
          csv << [ "Pay period", text(@payload.dig("period", "label")), @payload.dig("period", "start_date"), @payload.dig("period", "end_date") ]
          csv << [ "Generated", @payload["generated_at"] ]
          csv << []
          csv << [ "Client", "Category", "Task", "Minutes", "Hours", *statuses.map { |row| "#{row['label']} hours" } ]
          WorkSummary.rows(@payload).each do |row|
            csv << [ text(row["client"]), text(row["category"]), text(row["task"]), row["minutes"], row["hours"],
                     *statuses.map { |status| row.dig("by_status", status["key"], "hours") } ]
          end
          totals = @payload.fetch("totals")
          csv << [ "Total", "", "", totals["minutes"], totals["hours"], *statuses.map { |status| totals.dig("by_status", status["key"], "hours") } ]
          csv << []
          csv << [ "By status", "Minutes", "Hours" ]
          statuses.each do |status|
            value = totals.dig("by_status", status["key"])
            csv << [ status["label"], value["minutes"], value["hours"] ]
          end
          csv << []
          csv << [ "By source", "Minutes", "Hours" ]
          @payload.fetch("sources").each do |source|
            value = totals.dig("by_source", source["key"])
            csv << [ source["label"], value["minutes"], value["hours"] ]
          end
          csv << []
          @payload.fetch("notes").each { |note| csv << [ text(note) ] }
        end
      end

      private

      def text(value)
        value = value.to_s
        formula = value.start_with?(*TabularReportCsvExporter::FORMULA_PREFIXES) ||
          value.sub(/\A[\s\p{Cntrl}]+/, "").start_with?("=", "+", "-", "@")
        formula ? "'#{value}" : value
      end
    end
  end
end
