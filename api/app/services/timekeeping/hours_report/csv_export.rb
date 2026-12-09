# frozen_string_literal: true

require "csv"

module Timekeeping
  class HoursReport
    # The detailed CSV (one row per allocation) and the summary CSV (one row
    # per person) of an HoursReport payload. Both read only the payload, so
    # their totals are the report's. Text cells are neutralized against
    # spreadsheet formulas, including behind leading whitespace, zero-width
    # and control characters; minutes and hours stay numbers.
    class CsvExport
      FORMULA = /\A[\s\u00A0\u200B-\u200D\uFEFF\p{Space}\p{Cntrl}]*[=+\-@\t\r]/

      def self.text(value)
        value = value.to_s
        value.match?(FORMULA) ? "'#{value}" : value
      end

      def initialize(payload, kind:, reference:)
        @payload = payload
        @kind = kind
        @reference = reference
      end

      def filename
        period = @payload.fetch("period")
        "staff-hours-#{@kind == 'detail_csv' ? 'detail' : 'summary'}-#{period['start_date']}-to-#{period['end_date']}.csv"
      end

      def content_type
        "text/csv; charset=utf-8"
      end

      def generate
        CSV.generate do |csv|
          header(csv)
          @kind == "detail_csv" ? detail(csv) : summary(csv)
          csv << []
          @payload.fetch("notes").each { |note| csv << [ text(note) ] }
        end
      end

      private

      def statuses
        @payload.fetch("statuses")
      end

      def header(csv)
        period = @payload.fetch("period")
        csv << [ @kind == "detail_csv" ? "Staff hours detail" : "Staff hours summary" ]
        csv << [ "Company", text(@payload.dig("company", "name")) ]
        csv << [ text(period["source_label"]), text(period["label"]), period["start_date"], period["end_date"] ]
        csv << [ "Export reference", text(@reference) ]
        csv << [ "Status", @payload["readiness"] == "complete" ? "Complete" : "Draft: unresolved time remains" ]
        csv << [ "Generated", @payload["generated_at"] ]
        csv << []
      end

      def detail(csv)
        csv << [ "Person", "Person type", "Work date", "Source", "Client", "Category", "Task", "Service period", "Description",
                 "Minutes", "Hours", "Status", "Flags", "Why", "Clock in", "Clock out", "Row reference" ]
        @payload.fetch("rows").each do |row|
          csv << [
            text(row.dig("person", "name")), person_kind(row["person"]), row["work_date"], HoursReport::SOURCE_LABELS.fetch(row["source"]),
            text(client_name(row)), text(category_name(row)), text(row.dig("task", "name")), text(service_period(row)), text(row["description"]),
            row["minutes"], row["hours"], HoursReport::STATUS_LABELS.fetch(row["status"]),
            row["flags"].map { |flag| HoursReport::FLAG_LABELS.fetch(flag) }.join("; "),
            (row["reasons"] + row["overlap_reasons"]).uniq.map { |reason| HoursReport::REASON_LABELS.fetch(reason) }.join("; "),
            row["clocked_in_at"], row["clocked_out_at"], row["key"]
          ]
        end
        totals = @payload.fetch("totals")
        csv << [ "Total", "", "", "", "", "", "", "", "", totals["minutes"], totals["hours"], "", "", "", "", "", "" ]
        csv << []
        csv << [ "By status", "Minutes", "Hours" ]
        statuses.each do |status|
          value = totals.dig("by_status", status["key"])
          csv << [ status["label"], value["minutes"], value["hours"] ]
        end
        open_sessions(csv)
      end

      def summary(csv)
        flags = @payload.fetch("flags")
        csv << [ "Person", "Person type", "Days", "Minutes", "Hours", *statuses.map { |row| "#{row['label']} hours" },
                 *flags.map { |row| "#{row['label']} entries" } ]
        @payload.fetch("people").each do |person|
          csv << [ text(person["name"]), person_kind(person), person["days"], person["minutes"], person["hours"],
                   *statuses.map { |status| person.dig("by_status", status["key"], "hours") },
                   *flags.map { |flag| person.dig("by_flag", flag["key"], "count") } ]
        end
        totals = @payload.fetch("totals")
        csv << [ "Total", "", "", totals["minutes"], totals["hours"], *statuses.map { |status| totals.dig("by_status", status["key"], "hours") },
                 *flags.map { |flag| totals.dig("by_flag", flag["key"], "count") } ]
        open_sessions(csv)
      end

      def open_sessions(csv)
        rows = @payload.fetch("open_sessions")
        return if rows.empty?

        csv << []
        csv << [ "Open clock sessions (not counted)", "Work date", "Clocked in" ]
        rows.each { |row| csv << [ text(row.dig("person", "name")), row["work_date"], row["clocked_in_at"] ] }
      end

      def person_kind(person)
        person["kind"] == "time_only" ? "Time-only contributor" : "Employee"
      end

      def client_name(row)
        return "" if row["source"] == "time_only"

        row.dig("client", "name") || HoursReport::UNASSIGNED_CLIENT
      end

      def category_name(row)
        return "" if row["source"] == "time_only"

        row.dig("category", "name") || HoursReport::NO_CATEGORY
      end

      def service_period(row)
        return "" unless row["period_type"]

        "#{row['period_type']} from #{row['period_start']}"
      end

      def text(value)
        self.class.text(value)
      end
    end
  end
end
