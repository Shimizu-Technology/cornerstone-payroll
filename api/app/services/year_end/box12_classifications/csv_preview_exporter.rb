# frozen_string_literal: true

require "csv"

module YearEnd
  module Box12Classifications
    # Generates a downloadable CSV preview of Box 12 TP/TT review rows.
    # Preserves blank cells for NULL (unreviewed) versus "0.00" for reviewed zero.
    class CsvPreviewExporter
      HEADERS = [
        "Employee Name",
        "Tax Year",
        "Source Scope",
        "Source Reference",
        "Source Reported Tips",
        "Source Overtime Info",
        "Native Box 12 TP",
        "Reviewed Box 12 TP",
        "Effective Box 12 TP",
        "TP Uses Unresolved Fallback?",
        "Native Box 12 TT",
        "Reviewed Box 12 TT",
        "Effective Box 12 TT",
        "Review Status",
        "Wage vs Tip Correction Needed?",
        "Coverage / Lineage Note",
        "Classification Method",
        "Evidence Reference",
        "Reviewed By",
        "Reviewed At"
      ].freeze

      STATUS_LABELS = {
        "resolved" => "Resolved",
        "unresolved" => "Unresolved",
        "stale" => "Stale — re-review required"
      }.freeze

      def initialize(company:, year:, rows:)
        @company = company
        @year = year
        @rows = Array(rows)
      end

      def generate
        CSV.generate(headers: true, force_quotes: false) do |csv|
          csv << HEADERS
          @rows.each do |row|
            csv << [
              sanitize_csv_field(row[:employee_name]),
              row[:tax_year],
              sanitize_csv_field(row[:source_scope]),
              sanitize_csv_field(row[:source_reference]),
              format_nullable_currency(row[:source_reported_tips]),
              sanitize_csv_field(row[:source_overtime_info]),
              format_nullable_currency(row[:native_tp]),
              format_nullable_currency(row[:reviewed_tp]),
              format_nullable_currency(row[:effective_tp]),
              row[:uses_unresolved_tip_fallback] ? "Yes" : "No",
              format_nullable_currency(row[:native_tt]),
              format_nullable_currency(row[:reviewed_tt]),
              format_nullable_currency(row[:effective_tt]),
              sanitize_csv_field(STATUS_LABELS.fetch(row[:status], row[:status])),
              row[:tip_wage_misclassification] ? "Yes" : "No",
              sanitize_csv_field(row[:coverage_note]),
              sanitize_csv_field(row[:classification_method]),
              sanitize_csv_field(row[:evidence_reference]),
              sanitize_csv_field(row[:reviewed_by]),
              sanitize_csv_field(row[:reviewed_at])
            ]
          end
        end
      end

      def filename
        slug = @company.name.to_s.gsub(/[^0-9A-Za-z]/, "_").downcase.presence || "company"
        "w2gu_box12_classifications_#{slug}_#{@year}.csv"
      end

      private

      def format_nullable_currency(value)
        return "" if value.nil?

        format("%.2f", value.to_d)
      end

      def sanitize_csv_field(value)
        str = value.to_s
        str.start_with?("=", "+", "-", "@", "\t", "\r") ? "'#{str}" : str
      end
    end
  end
end
