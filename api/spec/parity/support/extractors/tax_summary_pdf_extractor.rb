# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts canonical totals and period metadata directly from
    # TaxSummaryPdfGenerator PDF bytes (no ActiveRecord access).
    class TaxSummaryPdfExtractor
      include Parity::CanonicalSchema
      include PdfBoxText

      AMOUNT_ROW = /\A(.+?)\s+(-?\$[\d,]+\.\d{2})\z/

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        lines = reader.pages.flat_map { |page| clustered_rows(page) }.map(&:strip).reject(&:empty?)

        totals = {}
        period = {}
        pay_periods_included = nil
        employee_count = nil

        lines.each do |line|
          if (m = line.match(/\APeriod Start\s+(\d{4}-\d{2}-\d{2})\z/))
            period[:start_date] = iso_date(m[1])
          elsif (m = line.match(/\APeriod End\s+(\d{4}-\d{2}-\d{2})\z/))
            period[:end_date] = iso_date(m[1])
          elsif (m = line.match(/\APay Periods Included\s+(\d+)\z/))
            pay_periods_included = m[1].to_i
          elsif (m = line.match(/\AEmployees with Payroll\s+(\d+)\z/))
            employee_count = m[1].to_i
          elsif (m = line.match(AMOUNT_ROW))
            label = m[1].strip
            amount = money(m[2])
            case label
            when "Gross Wages"
              totals[:gross_wages] = amount
            when PayrollLabels::INCOME_TAX
              totals[:withholding_tax] = amount
            when "Base #{PayrollLabels::INCOME_TAX}"
              totals[:base_withholding_tax] = amount
            when PayrollLabels::ADDITIONAL_WITHHOLDING
              totals[:additional_withholding] = amount
            when "Social Security Tax (Employee)"
              totals[:social_security_employee] = amount
            when "Social Security Tax (Employer)"
              totals[:social_security_employer] = amount
            when "Medicare Tax (Employee)"
              totals[:medicare_employee] = amount
            when "Medicare Tax (Employer)"
              totals[:medicare_employer] = amount
            when "Total Employment Taxes"
              totals[:total_employment_taxes] = amount
            end
          end
        end

        totals[:total_employment_taxes_from_rows] = %i[
          withholding_tax social_security_employee social_security_employer
          medicare_employee medicare_employer
        ].sum(0.to_d) { |key| totals[key].to_d }.round(2)

        {
          period: period,
          pay_periods_included: pay_periods_included,
          employee_count: employee_count,
          totals: totals,
          raw_lines: lines
        }
      end

      private

      # Bold and regular TrueType cells on the same table row can differ by ~0.5pt
      # in baseline y, splitting across integer-rounded buckets. Cluster runs within
      # 2pt vertically so label and value stay on the same row.
      def clustered_rows(page)
        runs = page.runs(merge: false).select { |run| run.font_size < MAX_FONT_SIZE }
        clusters = []
        runs.sort_by { |run| -run.y }.each do |run|
          if clusters.any? && (clusters.last.first.y - run.y).abs <= 2.0
            clusters.last << run
          else
            clusters << [ run ]
          end
        end
        clusters.map do |row|
          line = +""
          previous = nil
          row.sort_by(&:x).each do |run|
            line << " " if previous && run.x - (previous.x + previous.width) > run.font_size * 0.2
            line << run.text
            previous = run
          end
          line
        end
      end
    end
  end
end
