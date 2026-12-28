# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts the worker rows printed on the payroll sheets (page 1 of the
    # form, eight rows a sheet) of a CertifiedPayroll::Wh347Pdf, reading each
    # cell by its position in CertifiedPayroll::ReportFormats. The Statement
    # of Compliance and continuation pages carry no row figures and are
    # skipped. Money and hours come back canonical (CanonicalSchema#money).
    #
    # Each row: entry_number, worker_identifier, st_hours, ot_hours, st_rate,
    # ot_rate, fringe_credit, cash_in_lieu, project_gross, and, on a worker's
    # first row only (blank on their other rows), the all-work paycheck:
    # all_work_gross, withholding, fica, other, total_deductions, net.
    class Wh347PdfExtractor
      include Parity::CanonicalSchema

      FIELDS = CertifiedPayroll::ReportFormats::WH347_2025_01_FIELDS.fetch(:payroll)
      PAYROLL_SHEET_MARKER = "For Contractor"
      # Row text is 7pt or smaller; the diagonal watermark is far larger.
      MAX_ROW_FONT_SIZE = 8.0
      WHOLE_ROW_MONEY = %i[fringe_credit cash_in_lieu project_gross all_work_gross withholding fica total_deductions net].freeze

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        sheets = reader.pages.select { |page| page.text.include?(PAYROLL_SHEET_MARKER) }
        { page_count: reader.pages.size, payroll_sheets: sheets.size, rows: sheets.flat_map { |page| rows_on(page) } }
      end

      private

      def rows_on(page)
        tops = FIELDS.fetch(:row_tops)
        runs = page.runs(merge: false).select { |run| run.font_size <= MAX_ROW_FONT_SIZE && run.y < tops.first && run.y > FIELDS.fetch(:row_bottom) }
        runs.group_by { |run| tops.rindex { |top| run.y < top } }.sort.filter_map do |index, row_runs|
          row(row_runs, FIELDS.fetch(:row_splits)[index])
        end
      end

      def row(runs, split)
        entry = cell(runs, :entry_number)
        return nil if entry.empty?

        values = {
          entry_number: entry,
          worker_identifier: cell(runs, :identifying_number),
          st_hours: hours(cell(runs, :total_hours, above: split)),
          ot_hours: hours(cell(runs, :total_hours, below: split)),
          st_rate: money(cell(runs, :rate, above: split)),
          ot_rate: money(cell(runs, :rate, below: split)),
          other: money(cell(runs, :other, above: split))
        }
        WHOLE_ROW_MONEY.each { |key| values[key] = money(cell(runs, key)) }
        values
      end

      # A cell's runs top to bottom, then left to right (a wrapped worker ID
      # reads in order).
      def cell(runs, column, above: nil, below: nil)
        left, right = FIELDS.fetch(:columns).fetch(column)
        runs.select { |run| run.x >= left && run.x < right && (above.nil? || run.y > above) && (below.nil? || run.y < below) }
          .sort_by { |run| [ -run.y.round, run.x ] }.map(&:text).join.strip
      end
    end
  end
end
