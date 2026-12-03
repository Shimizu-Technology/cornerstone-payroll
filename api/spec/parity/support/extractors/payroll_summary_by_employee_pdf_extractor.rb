# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts per-employee and company total figures directly from
    # PayrollSummaryByEmployeePdfGenerator PDF bytes using coordinate columns.
    class PayrollSummaryByEmployeePdfExtractor
      include Parity::CanonicalSchema
      include PdfBoxText

      # Landscape LETTER (792 x 612), margin [30, 10, 36, 10], table width 772:
      # col 0: [10..165] (section / worker name), col 1: [165..642] (detail label),
      # col 2: [642..782] (hours / amount).
      COL0_MAX_X = 164.0
      COL1_MAX_X = 640.0

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        all_rows = reader.pages.flat_map { |page| extract_table_rows(page) }
        header_lines = reader.pages.first ? pdf_rows(reader.pages.first) : []

        dates = parse_header_dates(header_lines)
        blocks = split_worker_blocks(all_rows)

        total_block = blocks.delete("Total")
        {
          dates: dates,
          total: total_block ? parse_worker_block(total_block, name: "Total") : nil,
          employees: blocks.transform_values.with_index { |rows, _| rows }.each_with_object({}) do |(name, rows), acc|
            acc[name] = parse_worker_block(rows, name: name)
          end
        }
      end

      private

      def parse_header_dates(lines)
        dates = { period_start: nil, period_end: nil, pay_date: nil }
        lines.each do |line|
          if (match = line.match(/Pay date:\s*(\d{2}\/\d{2}\/\d{4})\s*\|\s*Work period:\s*(\d{2}\/\d{2}\/\d{4})\s*-\s*(\d{2}\/\d{2}\/\d{4})/))
            dates[:pay_date] = iso_date(match[1])
            dates[:period_start] = iso_date(match[2])
            dates[:period_end] = iso_date(match[3])
          end
        end
        dates
      end

      def extract_table_rows(page)
        runs = page.runs(merge: false).select { |run| run.font_size < MAX_FONT_SIZE && run.y > 36 && run.y < 580 }
        runs.group_by { |run| run.y.round }.sort_by { |y, _| -y }.map do |_, row_runs|
          col0 = join_runs(row_runs.select { |r| r.x < COL0_MAX_X })
          col1 = join_runs(row_runs.select { |r| r.x >= COL0_MAX_X && r.x < COL1_MAX_X })
          col2 = join_runs(row_runs.select { |r| r.x >= COL1_MAX_X })
          [ col0, col1, col2 ]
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

      def split_worker_blocks(rows)
        blocks = {}
        current_name = nil

        rows.each do |col0, col1, col2|
          if col1 == "Payroll detail" && col2 == "Hours / amount" && col0.present?
            current_name = col0
            blocks[current_name] ||= []
            next
          end
          next unless current_name
          next if col0.empty? && col1.empty? && col2.empty?

          blocks[current_name] << [ col0, col1, col2 ]
        end

        blocks
      end

      def parse_worker_block(rows, name:)
        section = nil
        gross_pay = nil
        net_pay = nil
        non_taxable_pay = money(0)
        combined_hours = nil
        total_payroll_cost = nil
        employer_taxes = nil
        employer_contributions = {}
        deductions = {}
        pre_tax_deductions_total = nil
        employee_taxes_and_deductions_total = nil
        after_tax_deductions_total = nil
        tax_amounts = {
          income_tax: money(0),
          additional_withholding: money(0),
          social_security: money(0),
          medicare_total: money(0),
          total_taxes: nil
        }

        rows.each do |col0, col1, col2|
          section = col0 if col0.present?
          label = col1.strip
          val_text = col2.strip
          down = label.downcase

          case section
          when "Combined hours"
            if down == "total hours" && (m = val_text.match(/(-?[\d,]+\.\d+|-?[\d,]+)h\z/))
              combined_hours = hours(m[1])
            end
          when "Gross pay"
            if down == "gross"
              gross_pay = parse_trailing_money(val_text)
            elsif down.start_with?("pre-tax / retirement deductions")
              pre_tax_deductions_total = parse_trailing_money(val_text)
            elsif down.include?("401(k)") || down.include?("retirement")
              key = canonical_deduction_key(label)
              deductions[key] = { label: label, amount: parse_trailing_money(val_text) }
            end
          when "Other pay"
            if down == "total"
              non_taxable_pay = parse_trailing_money(val_text) || money(0)
            end
          when "Employee taxes & deductions"
            amt = parse_trailing_money(val_text)
            next unless amt

            if down == "total"
              employee_taxes_and_deductions_total = amt
            elsif down == "employee taxes"
              tax_amounts[:total_taxes] = amt
            elsif down == "after-tax deductions"
              after_tax_deductions_total = amt
            elsif down.include?("additional withholding") || down.include?("w-4 4c") || down.include?("extra guam income tax")
              tax_amounts[:additional_withholding] = amt
            elsif down.include?("income tax")
              tax_amounts[:income_tax] = amt
            elsif down == "social security"
              tax_amounts[:social_security] = amt
            elsif down == "medicare"
              tax_amounts[:medicare_total] = amt
            else
              key = canonical_deduction_key(label)
              deductions[key] = { label: label, amount: amt }
            end
          when "Net pay"
            net_pay = parse_trailing_money(val_text)
          when "Employer taxes & contributions"
            amt = parse_trailing_money(val_text)
            next unless amt

            if down == "employer taxes"
              employer_taxes = amt
            elsif down != "total" && down != "contributions" &&
                  !down.include?("social security employer") && !down.include?("medicare employer")
              key = canonical_employer_contribution_key(label)
              employer_contributions[key] = { label: label, amount: amt }
            end
          when "Total payroll cost"
            total_payroll_cost = parse_trailing_money(val_text)
          end
        end

        tax_amounts[:total_income_tax] = (tax_amounts[:income_tax] + tax_amounts[:additional_withholding]).round(2)
        tax_amounts[:total_taxes_from_rows] = (
          tax_amounts[:total_income_tax] + tax_amounts[:social_security] + tax_amounts[:medicare_total]
        ).round(2)
        tax_amounts[:total_taxes] ||= money(0)

        {
          employee_name: name,
          gross_pay: gross_pay,
          net_pay: net_pay,
          non_taxable_pay: non_taxable_pay,
          pre_tax_deductions_total: pre_tax_deductions_total,
          after_tax_deductions_total: after_tax_deductions_total,
          employee_taxes_and_deductions_total: employee_taxes_and_deductions_total,
          taxes: tax_amounts,
          deductions: deductions,
          employer_taxes: employer_taxes,
          employer_contributions: employer_contributions,
          total_payroll_cost: total_payroll_cost,
          hours: {
            combined: combined_hours
          }
        }
      end

      def parse_trailing_money(text)
        str = text.to_s.strip
        if (match = str.match(/\(\$([\d,]+\.\d{2})\)\z/))
          value = money(match[1])
          value.zero? ? money(0) : -value
        elsif (match = str.match(/(-?\$[\d,]+\.\d{2})\z/))
          money(match[1])
        end
      end
    end
  end
end
