# frozen_string_literal: true

require "caxlsx"
require "csv"

module PayrollIntake
  module UniversalWorkbook
    # Generates the per-pay-period Cornerstone universal payroll workbook in
    # both XLSX and CSV formats with identical payroll data columns.
    #
    # Every active employee is pre-filled with their stable Cornerstone
    # Employee ID (used for matching) and full name (readability only).
    class Template
      SCHEMA_VERSION = "cornerstone-universal-workbook/v1"
      START_SHEET = "START HERE"
      PAYROLL_SHEET = "PAYROLL"

      COLUMNS = [
        "Employee ID",
        "Employee",
        "Week 1 Hours",
        "Week 2 Hours",
        "Regular Hours",
        "Overtime Hours",
        "PTO Hours",
        "Holiday Hours",
        "Tips",
        "Tips Already Paid (YES/NO)",
        "Bonus",
        "One-Time Item Type",
        "One-Time Item Label",
        "One-Time Item Amount",
        "Loan Deduction",
        "Notes"
      ].freeze

      ONE_TIME_ITEM_TYPES = PayrollImport::LoanTipExcelParser::GENERATED_COMPONENT_TYPES.keys.freeze
      FORMULA_PREFIXES = %w[= + - @].freeze

      def initialize(pay_period: nil, company: nil, start_date: nil, end_date: nil, pay_date: nil)
        @pay_period = pay_period
        @company = company || pay_period&.company
        @start_date = (start_date || pay_period&.start_date)&.to_date
        @end_date = (end_date || pay_period&.end_date)&.to_date
        @pay_date = (pay_date || pay_period&.pay_date)&.to_date
        raise ArgumentError, "Company is required to generate the Cornerstone workbook template" unless @company
        raise ArgumentError, "Pay period start and end dates are required" unless @start_date && @end_date
      end

      def generate_xlsx
        package = Axlsx::Package.new
        workbook = package.workbook
        styles = build_styles(workbook)

        add_start_sheet(workbook, styles)
        add_payroll_sheet(workbook, styles)

        package.to_stream.read
      end
      alias_method :generate, :generate_xlsx

      def generate_csv
        CSV.generate(force_quotes: false) do |csv|
          csv << COLUMNS
          employees.each do |employee|
            csv << [
              employee.id,
              safe_csv_cell(employee.full_name),
              "", "", "", "", "", "", "", "", "", "", "", "", "", ""
            ]
          end
        end
      end

      def filename(format: :xlsx)
        ext = format.to_sym == :csv ? "csv" : "xlsx"
        slug = company.name.to_s.parameterize.presence || "client"
        "#{slug}-cornerstone-workbook-#{end_date.iso8601}.#{ext}"
      end

      def content_type(format: :xlsx)
        if format.to_sym == :csv
          "text/csv; charset=utf-8"
        else
          "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        end
      end

      private

      attr_reader :pay_period, :company, :start_date, :end_date, :pay_date

      def employees
        @employees ||= company.employees.active.order(:last_name, :first_name, :id).to_a
      end

      def effective_settings
        @effective_settings ||= PayrollIntake::EffectiveSettings.for(
          company: company,
          pay_period: pay_period,
          on: end_date,
          period_start: start_date,
          source_type: "cornerstone_workbook"
        )
      end

      def pay_frequency
        PayrollIntake::WorkweekEvidence.pay_frequency_for(
          pay_period: pay_period,
          company: company,
          start_date: start_date
        )
      end

      def build_styles(workbook)
        {
          title: workbook.styles.add_style(bg_color: "17324D", fg_color: "FFFFFF", b: true, sz: 16),
          section: workbook.styles.add_style(bg_color: "DCEAF3", fg_color: "17324D", b: true),
          header: workbook.styles.add_style(bg_color: "17324D", fg_color: "FFFFFF", b: true, alignment: { wrap_text: true }),
          note: workbook.styles.add_style(fg_color: "52606D", italic: true, alignment: { wrap_text: true }),
          wrap: workbook.styles.add_style(alignment: { wrap_text: true, vertical: :top }),
          input: workbook.styles.add_style(bg_color: "FFF7D6"),
          # General, not 0.00: Excel then gives a typed 7:30 a time format the
          # upload check refuses, instead of showing it as 0.31 hours.
          hours: workbook.styles.add_style(bg_color: "FFF7D6"),
          money: workbook.styles.add_style(num_fmt: 4, bg_color: "FFF7D6"),
          date: workbook.styles.add_style(num_fmt: 14)
        }
      end

      # Plain, client-specific instructions first; the dates and settings
      # Cornerstone reads back stay at the bottom under their original labels.
      def add_start_sheet(workbook, styles)
        workbook.add_worksheet(name: START_SHEET) do |sheet|
          sheet.add_row([ "#{company.name}: hours for payroll #{date_range(start_date, end_date)}" ], style: styles[:title], escape_formulas: true)
          sheet.merge_cells("A1:D1")
          sheet.add_row([ pay_date ? "Pay date: #{long_date(pay_date)}" : "Cornerstone will confirm the pay date." ], style: styles[:note])
          sheet.merge_cells("A2:D2")
          sheet.add_row([])

          sheet.add_row([ "What to do" ], style: styles[:section])
          instructions.each_with_index do |line, index|
            sheet.add_row([ index + 1, line ], style: [ nil, styles[:wrap] ], escape_formulas: true)
          end

          sheet.add_row([])
          sheet.add_row([ "Example (fill in the PAYROLL sheet, not this one)" ], style: styles[:section])
          example_header, example_row = example_rows
          sheet.add_row(example_header, style: styles[:header])
          sheet.add_row(example_row)

          sheet.add_row([])
          sheet.add_row([ "Cornerstone use only. Please don't change these." ], style: styles[:section])
          metadata = [
            [ "Schema version", SCHEMA_VERSION ],
            [ "Company ID", company.id ],
            [ "Company", company.name ],
            [ "Pay period start", start_date ],
            [ "Pay period end", end_date ],
            [ "Pay date", pay_date || "" ],
            [ "Pay schedule", pay_frequency ],
            [ "Overtime mode", effective_settings.overtime_mode ],
            [ "Tip treatment default", effective_settings.tips_default ]
          ]
          metadata.each do |label, value|
            sheet.add_row([ label, value ], style: [ styles[:note], value.is_a?(Date) ? styles[:date] : styles[:note] ], escape_formulas: true)
          end
          sheet.column_widths(12, 90, 16, 16, 12)
        end
      end

      def instructions
        [
          "Open the PAYROLL sheet. Every employee already has a row. Don't change the Employee IDs or add rows.",
          hours_instruction,
          tips_instruction,
          "Everything else (PTO, holiday hours, bonus, one-time items, loan deductions, notes) is optional. Leave a row blank if that person didn't work.",
          "New hire? Add them under \"New hire\" on the page where you upload this file. Someone left? Leave their whole row blank, Notes too, and tell Cornerstone in \"Notes for Cornerstone\" on that page.",
          "Save the file and upload it on the Pay period files page. Cornerstone checks it right away and tells you the row if anything needs fixing."
        ]
      end

      def hours_instruction
        case hour_columns
        when :weekly_one
          "Type each person's hours worked in Week 1 Hours (#{date_range(start_date, start_date + 6)}). Use decimals: 7.5 means 7 hours 30 minutes. Cornerstone works out overtime."
        when :weekly_two
          "Type each person's hours worked in Week 1 Hours (#{date_range(start_date, start_date + 6)}) and Week 2 Hours (#{date_range(start_date + 7, start_date + 13)}). Type 0 for a week they didn't work. Use decimals: 7.5 means 7 hours 30 minutes. Cornerstone works out overtime."
        when :regular_overtime
          "Type each person's Regular Hours and Overtime Hours for the whole pay period. Use decimals: 7.5 means 7 hours 30 minutes."
        else
          "Type each person's hours for the pay period. Use decimals: 7.5 means 7 hours 30 minutes."
        end
      end

      # Tips Already Paid always describes the WHOLE Tips amount on its row;
      # one row can't hold part paid in cash and part to pay in the check.
      def tips_instruction
        paid_out = effective_settings.tips_already_paid_default?
        yes = "YES#{' or blank' if paid_out}"
        no = "NO#{' or blank' unless paid_out}"
        "Tips: type each person's tips in Tips. Tips Already Paid is about the whole amount on that row. " \
          "#{yes} = the whole amount was already paid to the employee in cash or daily (Cornerstone reports it but doesn't add it to the check). " \
          "#{no} = pay the whole amount in this check. " \
          "If some was paid in cash and some should be in the check, don't put both on one row: add a note and message Cornerstone."
      end

      def tips_prompt
        blank = effective_settings.tips_already_paid_default? ? "already paid" : "pay in this check"
        "For the whole Tips amount on this row. YES: already paid in cash or daily (reported, not added to the check). NO: pay it in this check. Blank: #{blank}."
      end

      def example_rows
        case hour_columns
        when :regular_overtime
          [ [ "Employee ID", "Employee", "Regular Hours", "Overtime Hours", "Tips" ], [ 1234, "Sample Person", 80, 2.5, 85.25 ] ]
        when :weekly_one
          [ [ "Employee ID", "Employee", "Week 1 Hours", "Tips" ], [ 1234, "Sample Person", 38.5, 85.25 ] ]
        else
          [ [ "Employee ID", "Employee", "Week 1 Hours", "Week 2 Hours", "Tips" ], [ 1234, "Sample Person", 32, 28.5, 85.25 ] ]
        end
      end

      # Which hour columns this client fills in; the others are hidden so the
      # sheet only shows what applies to them.
      def hour_columns
        @hour_columns ||= if pay_frequency.in?(%w[semimonthly monthly])
          # Pay periods that don't line up with workweeks report period totals.
          :regular_overtime
        elsif effective_settings.overtime_mode == "weekly_split"
          pay_frequency == "weekly" ? :weekly_one : :weekly_two
        elsif effective_settings.overtime_mode.in?(%w[source_reports total_as_regular_warn_over_80])
          :regular_overtime
        else
          :all
        end
      end

      def hidden_columns
        case hour_columns
        when :weekly_one then [ "Week 2 Hours", "Regular Hours", "Overtime Hours" ]
        when :weekly_two then [ "Regular Hours", "Overtime Hours" ]
        when :regular_overtime then [ "Week 1 Hours", "Week 2 Hours" ]
        else []
        end
      end

      def date_range(first, last)
        first.year == last.year ? "#{first.strftime('%b %-d')} – #{last.strftime('%b %-d, %Y')}" : "#{long_date(first)} – #{long_date(last)}"
      end

      def long_date(date)
        date.strftime("%b %-d, %Y")
      end

      def add_payroll_sheet(workbook, styles)
        workbook.add_worksheet(name: PAYROLL_SHEET) do |sheet|
          sheet.add_row(COLUMNS, style: styles[:header])

          row_styles = [
            nil, nil,
            styles[:hours], styles[:hours], styles[:hours], styles[:hours],
            styles[:hours], styles[:hours],
            styles[:money], styles[:input],
            styles[:money], styles[:input], styles[:input], styles[:money],
            styles[:money], styles[:input]
          ]

          employees.each do |employee|
            sheet.add_row(
              [ employee.id, employee.full_name, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil ],
              style: row_styles,
              escape_formulas: true
            )
          end

          if employees.any?
            last_row = employees.length + 1
            add_list_validation(
              sheet,
              "J2:J#{last_row}",
              %w[YES NO],
              prompt: tips_prompt
            )
            add_list_validation(
              sheet,
              "L2:L#{last_row}",
              ONE_TIME_ITEM_TYPES,
              prompt: "Choose the one-time item type so Cornerstone applies the correct tax treatment."
            )
          end

          hidden_columns.each { |name| sheet.column_info[COLUMNS.index(name)].hidden = true }
          sheet.auto_filter = "A1:P#{[ employees.length + 1, 2 ].max}"
          freeze_header!(sheet)
          sheet.column_widths(14, 28, 14, 14, 15, 16, 12, 14, 14, 24, 14, 24, 24, 20, 16, 32)
        end
      end

      def freeze_header!(sheet)
        sheet.sheet_view.pane do |pane|
          pane.top_left_cell = "A2"
          pane.state = :frozen
          pane.y_split = 1
          pane.active_pane = :bottom_left
        end
      end

      def add_list_validation(sheet, range, values, prompt:)
        sheet.add_data_validation(
          range,
          type: :list,
          formula1: %("#{values.join(',')}"),
          allowBlank: true,
          showErrorMessage: true,
          errorStyle: :stop,
          errorTitle: "Choose a listed value",
          error: "Use a listed value so Cornerstone can validate this payroll safely.",
          showInputMessage: true,
          promptTitle: "Cornerstone workbook",
          prompt: prompt
        )
      end

      def safe_csv_cell(value)
        text = value.to_s
        return "'#{text}" if text.present? && (FORMULA_PREFIXES.include?(text[0]) || text[0] == "\t" || text[0] == "\r")

        text
      end
    end
  end
end
