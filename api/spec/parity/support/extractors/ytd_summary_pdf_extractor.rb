# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts printed per-employee figures and Company Totals (including the
    # imported-figures source note) directly from ytd_summary_pdf bytes rendered
    # by TabularReportPdfGenerator using pdf-reader coordinates.
    class YtdSummaryPdfExtractor
      include Parity::CanonicalSchema
      include PdfBoxText

      FOOTER_MAX_Y = 40.0
      COL_GAP_MIN = 4.5
      HEADER_COL0_WORDS = [ "Last", "Last Name", "Name" ].freeze
      CURRENCY_PARENS_REGEX = /\A\(\$(\d{1,3}(?:,\d{3})*\.\d{2})\)\z/
      CURRENCY_SIGNED_REGEX = /\A([+-]?)\$(\d{1,3}(?:,\d{3})*\.\d{2})\z/
      DELIMITED_HOURS_REGEX = /\A([+-]?)(\d{1,3}(?:,\d{3})*\.\d{2})\z/
      PLAIN_NUMBER_REGEX = /\A[+-]?(?:\d{1,3}(?:,\d{3})*|\d+)(?:\.\d{1,2})?\z/

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        raw_employees = Hash.new { |h, k| h[k] = {} }
        raw_company_totals = {}
        current_sheet = nil

        reader.pages.each do |page|
          rows = grouped_rows(page)
          heading = detect_sheet_heading(rows)
          current_sheet = heading if heading

          if current_sheet&.start_with?("Payroll Summary")
            parse_payroll_summary_pane(rows, raw_employees)
          elsif current_sheet == "Company Totals"
            parse_company_totals_page(rows, raw_company_totals)
          end
        end

        {
          employees: raw_employees.transform_values { |fields| build_employee_record(fields) },
          company_totals: build_company_totals(raw_company_totals),
          raw_company_totals: raw_company_totals
        }
      end

      private

      def grouped_rows(page)
        runs = page.runs(merge: false).select { |run| run.y > FOOTER_MAX_Y && run.font_size < MAX_FONT_SIZE }
        runs.group_by { |run| run.y.round }.sort_by { |y, _| -y }.map do |y, row_runs|
          [ y, row_runs.sort_by(&:x) ]
        end
      end

      def detect_sheet_heading(rows)
        rows.each do |_y, row_runs|
          next unless row_runs.first.font_size >= 11.0 && row_runs.first.font_size < 16.0

          text = join_runs(row_runs)
          return text if text.start_with?(
            "Payroll Summary",
            "Company Totals",
            "Payroll Sources",
            "Payroll Field Totals",
            "Payroll Field Activity",
            "Report Info"
          )
        end
        nil
      end

      def parse_payroll_summary_pane(rows, raw_employees)
        header_idx = rows.index do |_y, row_runs|
          row_runs.first.x <= 40.0 && join_runs(row_runs).start_with?("Last")
        end
        return unless header_idx

        col_starts = detect_column_starts(rows[header_idx].last)
        return if col_starts.size < 3

        col0_right = col_starts[1] - 2.0
        header_end_idx = header_idx
        while header_end_idx + 1 < rows.size
          next_runs = rows[header_end_idx + 1].last
          next_first_x = next_runs.first.x
          next_col0 = join_runs(next_runs.select { |r| r.x < col0_right })
          break if next_first_x <= 40.0 && !HEADER_COL0_WORDS.include?(next_col0)

          header_end_idx += 1
        end

        headers = Array.new(col_starts.size) { [] }
        rows[header_idx..header_end_idx].each do |_y, row_runs|
          slice_row(row_runs, col_starts).each_with_index do |cell, idx|
            headers[idx] << cell if cell.present?
          end
        end
        header_names = headers.map { |parts| normalize_header_key(parts.join(" ")) }

        current_row_cells = nil
        prev_y = nil

        rows[(header_end_idx + 1)..].each do |y, row_runs|
          cells = slice_row(row_runs, col_starts)
          next if cells.all?(&:empty?)

          is_continuation = current_row_cells && prev_y && (prev_y - y) < 12.0 && cells[1].empty?
          if is_continuation
            cells.each_with_index do |cell, idx|
              next if cell.empty?

              current_row_cells[idx] = merge_wrapped_cell(current_row_cells[idx], cell)
            end
          else
            commit_employee_pane_row(header_names, current_row_cells, raw_employees) if current_row_cells
            current_row_cells = cells
          end
          prev_y = y
        end

        commit_employee_pane_row(header_names, current_row_cells, raw_employees) if current_row_cells
      end

      def commit_employee_pane_row(header_names, cells, raw_employees)
        row_map = header_names.zip(cells).to_h
        emp_name = row_map["employeename"].to_s.squish
        return if emp_name.empty?

        raw_employees[emp_name].merge!(row_map)
      end

      def normalize_header_key(text)
        text.to_s.downcase.gsub(/[^a-z0-9]+/, "")
      end

      def merge_wrapped_cell(existing, addition)
        return addition if existing.to_s.empty?
        return "#{existing}#{addition}" if existing.match?(/\A-?\$?[\d,.]+\z/) && addition.match?(/\A[\d,.]+\z/)

        "#{existing} #{addition}"
      end

      def parse_company_totals_page(rows, raw_company_totals)
        header_idx = rows.index do |_y, row_runs|
          text = join_runs(row_runs)
          text == "Field Value" || (text.start_with?("Field") && text.end_with?("Value"))
        end
        return unless header_idx

        header_runs = rows[header_idx].last
        value_run = header_runs.find.with_index do |run, idx|
          idx.positive? && (run.x - (header_runs[idx - 1].x + header_runs[idx - 1].width)) > COL_GAP_MIN
        end
        return unless value_run

        split_x = value_run.x - 2.0
        last_field = nil

        rows[(header_idx + 1)..].each do |_y, row_runs|
          field = join_runs(row_runs.select { |r| r.x < split_x })
          value = join_runs(row_runs.select { |r| r.x >= split_x })
          next if field.empty? && value.empty?

          if field.empty? && last_field
            raw_company_totals[last_field] = [ raw_company_totals[last_field], value ].reject(&:empty?).join(" ")
          elsif field.present?
            raw_company_totals[field] = value
            last_field = field
          end
        end
      end

      def detect_column_starts(header_runs)
        starts = []
        previous = nil
        header_runs.each do |run|
          gap_threshold = [ run.font_size * 0.65, COL_GAP_MIN ].max
          if previous.nil? || (run.x - (previous.x + previous.width)) > gap_threshold
            starts << run.x
          end
          previous = run
        end
        starts
      end

      def slice_row(row_runs, col_starts)
        col_starts.each_with_index.map do |start_x, idx|
          left = idx.zero? ? -Float::INFINITY : (start_x - 2.0)
          right = idx + 1 < col_starts.size ? (col_starts[idx + 1] - 2.0) : Float::INFINITY
          join_runs(row_runs.select { |r| r.x >= left && r.x < right })
        end
      end

      def join_runs(runs)
        line = +""
        previous = nil
        runs.sort_by(&:x).each do |run|
          line << " " if previous && run.x - (previous.x + previous.width) > run.font_size * 0.2
          line << run.text
          previous = run
        end
        line.strip
      end

      def build_employee_record(fields)
        {
          employee_name: fields["employeename"],
          ytd: {
            gross: parse_table_amount(fields["grosspay"]),
            total_income_tax: parse_table_amount(fields[normalize_header_key(PayrollLabels::INCOME_TAX_WITHHELD)]),
            social_security: parse_table_amount(fields["sstax"]),
            medicare_total: parse_table_amount(fields["medicaretax"]),
            retirement_401k: parse_table_amount(fields["401k"]),
            roth_401k: parse_table_amount(fields["roth401k"]),
            total_deductions: parse_table_amount(fields["totaldeductions"]),
            net: parse_table_amount(fields["netpay"]),
            non_taxable_additions_total: parse_table_amount(fields["nontaxableadditionstotal"])
          },
          hours: {
            regular: parse_plain_number(fields["regularhours"]),
            overtime: parse_plain_number(fields["totalothours"]),
            combined: parse_plain_number(fields["combinedhours"])
          }
        }
      end

      def build_company_totals(raw)
        {
          gross_pay: parse_currency(raw["Gross pay"]),
          base_withholding_tax: parse_currency(raw[PayrollLabels::INCOME_TAX]),
          additional_withholding: parse_currency(raw[PayrollLabels::ADDITIONAL_WITHHOLDING]),
          withholding_tax: parse_currency(raw[PayrollLabels::INCOME_TAX_WITHHELD]),
          social_security_tax: parse_currency(raw["Social Security tax"]),
          medicare_tax: parse_currency(raw["Medicare tax"]),
          retirement: parse_currency(raw["Traditional 401(k)"]),
          roth_retirement: parse_currency(raw["Roth 401(k)"]),
          total_deductions: parse_currency(raw["Total deductions"]),
          net_pay: parse_currency(raw["Net pay"]),
          non_taxable_additions_total: parse_currency(raw["Non taxable additions total"] || raw["Non-taxable additions total"]),
          worked_hours: parse_delimited_hours(raw["Regular hours"]),
          total_overtime_hours: parse_delimited_hours(raw["Total overtime hours"]),
          combined_hours: parse_delimited_hours(raw["Combined hours"]),
          imported_figures_note: raw["Imported figures"]
        }
      end

      def parse_currency(value)
        return nil if value.nil?

        text = value.to_s.strip
        return nil if text.empty?

        if (match = text.match(CURRENCY_PARENS_REGEX))
          amount = BigDecimal(match[1].delete(",")).round(2)
          return amount.zero? ? money(0) : -amount
        end

        if (match = text.match(CURRENCY_SIGNED_REGEX))
          return BigDecimal("#{match[1]}#{match[2].delete(',')}").round(2)
        end

        raise ArgumentError, "Malformed currency token in YTD summary PDF: #{text.inspect}"
      end

      def parse_delimited_hours(value)
        return nil if value.nil?

        text = value.to_s.strip
        return nil if text.empty?

        match = text.match(DELIMITED_HOURS_REGEX)
        raise ArgumentError, "Malformed hours token in YTD summary PDF: #{text.inspect}" unless match

        BigDecimal("#{match[1]}#{match[2].delete(',')}").round(2)
      end

      def parse_table_amount(value)
        return nil if value.nil?

        text = value.to_s.strip
        return nil if text.empty?

        return parse_currency(text) if text.include?("$") || text.start_with?("(")

        parse_plain_number(text)
      end

      def parse_plain_number(value)
        return nil if value.nil?

        text = value.to_s.strip
        return nil if text.empty?

        raise ArgumentError, "Malformed numeric token in YTD summary PDF: #{text.inspect}" unless text.match?(PLAIN_NUMBER_REGEX)

        BigDecimal(text.delete(",")).round(2)
      end
    end
  end
end
