# frozen_string_literal: true

require "caxlsx"

module PayrollImport
  class MosaSupplementalTemplate
    SCHEMA_VERSION = "cornerstone-mosa-supplemental/v2"
    LEGACY_SCHEMA_VERSION = "cornerstone-mosa-supplemental/v1"
    SUPPORTED_SCHEMA_VERSIONS = [ LEGACY_SCHEMA_VERSION, SCHEMA_VERSION ].freeze
    EMPLOYEE_CHANGES_SHEET = "EMPLOYEE CHANGES"
    OWNER_PERIOD_PAY_SHEET = "OWNER PERIOD PAY"
    ONE_TIME_COMPONENTS_SHEET = "ONE-TIME COMPONENTS"
    DEDUCTIONS_LOANS_SHEET = "DEDUCTIONS & LOANS"
    HOUR_CORRECTIONS_SHEET = "HOUR CORRECTIONS"
    ONE_TIME_ROWS_PER_EMPLOYEE = 2
    NOTHING_TO_REPORT_LABEL = "Nothing to report? (YES/NO)"
    # The same question in workbooks downloaded before NOTHING_TO_REPORT_LABEL.
    EARLIER_NOTHING_TO_REPORT_LABEL = "No supplemental changes? (YES/NO)"

    def initialize(pay_period = nil, company: pay_period&.company, start_date: pay_period&.start_date,
      end_date: pay_period&.end_date, pay_date: pay_period&.pay_date)
      @company = company
      @start_date = start_date
      @end_date = end_date
      @pay_date = pay_date
    end

    def generate
      package = Axlsx::Package.new
      workbook = package.workbook
      styles = build_styles(workbook)

      add_start_sheet(workbook, styles)
      add_employee_changes_sheet(workbook, styles)
      add_owner_period_pay_sheet(workbook, styles)
      add_one_time_components_sheet(workbook, styles)
      add_deductions_and_loans_sheet(workbook, styles)

      package.to_stream.read
    end

    def filename
      company_name = company.name.to_s.parameterize.presence || "client"
      "#{company_name}-payroll-changes-#{end_date.iso8601}.xlsx"
    end

    private

    attr_reader :company, :start_date, :end_date, :pay_date

    def employees
      @employees ||= company.employees.active.includes(:department, :employee_loans, :employee_compensation_changes, employee_payroll_fields: :payroll_field_definition)
        .order(:last_name, :first_name, :id)
    end

    def build_styles(workbook)
      {
        title: workbook.styles.add_style(bg_color: "17324D", fg_color: "FFFFFF", b: true, sz: 16),
        section: workbook.styles.add_style(bg_color: "DCEAF3", fg_color: "17324D", b: true),
        header: workbook.styles.add_style(bg_color: "17324D", fg_color: "FFFFFF", b: true, alignment: { wrap_text: true }),
        note: workbook.styles.add_style(fg_color: "52606D", italic: true, alignment: { wrap_text: true }),
        step: workbook.styles.add_style(alignment: { horizontal: :right, vertical: :top }),
        wrap: workbook.styles.add_style(alignment: { wrap_text: true, vertical: :top }),
        date_note: workbook.styles.add_style(num_fmt: 14, fg_color: "52606D", alignment: { horizontal: :left }),
        input: workbook.styles.add_style(bg_color: "FFF7D6"),
        money: workbook.styles.add_style(num_fmt: 4, bg_color: "FFF7D6"),
        date: workbook.styles.add_style(num_fmt: 14, bg_color: "FFF7D6")
      }
    end

    # What to do comes first. The facts Cornerstone reads back stay at the
    # bottom; the parser finds each one by its label, not its row.
    def add_start_sheet(workbook, styles)
      workbook.add_worksheet(name: "START HERE") do |sheet|
        sheet.add_row([ "#{company.name}: tips and loans for payroll #{PayrollSubmissions::PeriodLabel.call(start_date, end_date)}" ], style: styles[:title], escape_formulas: true)
        sheet.merge_cells("A1:B1")
        sheet.add_row([ pay_date ? "Pay date: #{pay_date.strftime('%b %-d, %Y')}" : "Cornerstone will confirm the pay date." ], style: styles[:note])
        sheet.merge_cells("A2:B2")
        sheet.add_row([])

        sheet.add_row([ "What to do", nil ], style: styles[:section])
        instructions.each_with_index do |line, index|
          sheet.add_row([ index + 1, line ], style: [ styles[:step], styles[:wrap] ], escape_formulas: true)
        end

        sheet.add_row([])
        sheet.add_row([ NOTHING_TO_REPORT_LABEL, "NO" ], style: [ styles[:section], styles[:input] ])
        add_list_validation(sheet, "B#{sheet.rows.size}", %w[YES NO], prompt: "Choose YES only when there are no tips, loans, or one-time items to report.")

        sheet.add_row([])
        sheet.add_row([ "Cornerstone use only. Please don't change these.", nil ], style: styles[:section])
        [
          [ "Schema version", SCHEMA_VERSION ],
          [ "Company ID", company.id ],
          [ "Company", company.name ],
          [ "Pay period start", start_date ],
          [ "Pay period end", end_date ],
          [ "Pay date", pay_date ],
          [ "Template revision", 1 ],
          [ "Prior revision replaced", "" ],
          [ "Submitter", "" ],
          [ "Submitted at", "" ],
          [ "Revel filename", "" ],
          [ "Attestation", "I confirm these payroll changes are complete and accurate." ]
        ].each do |label, value|
          sheet.add_row([ label, value ], style: [ styles[:note], value.is_a?(Date) ? styles[:date_note] : styles[:note] ], escape_formulas: true)
        end
        sheet.column_widths(34, 90)
      end
    end

    def instructions
      [
        "Tips: on the #{EMPLOYEE_CHANGES_SHEET} sheet, type each person's tips under BOH tips (kitchen) or FOH tips (front). In the column Tips already paid, choose YES if they already have the money, or NO to pay it in this check.",
        "Bonuses, reimbursements and one-time deductions: use the #{ONE_TIME_COMPONENTS_SHEET} sheet. Choose the type and say where the amount came from (Source / reason).",
        "Loans: the #{DEDUCTIONS_LOANS_SHEET} sheet lists what Cornerstone already takes out, so you can check it. Don't type an amount beside a listed loan or deduction. If one is wrong, say so on the page where you send this file.",
        "Owners whose pay changes each payday: type each person's own amount on the #{OWNER_PERIOD_PAY_SHEET} sheet, not one amount for everyone.",
        "Hours don't go in this file. If someone isn't in the Revel report, or took vacation or other paid time off, type their hours on the page where you send this file.",
        "New hires, raises, new loans, and deductions to start, stop or change also go on that page.",
        "Fill in the yellow cells only, and don't change the Employee IDs. Leave a person blank if nothing changed for them. If nobody has anything, choose YES below.",
        "Save the file, then send it with your Revel report on the same page."
      ]
    end

    def add_employee_changes_sheet(workbook, styles)
      workbook.add_worksheet(name: EMPLOYEE_CHANGES_SHEET) do |sheet|
        headers = [
          "Employee ID", "Employee", "Department", "BOH tips", "FOH tips",
          "Tips already paid? (YES/NO)", "Source / reason", "Notes"
        ]
        sheet.add_row(headers, style: styles[:header])
        employees.each do |employee|
          sheet.add_row(
            [ employee.id, employee.full_name, employee.department&.name, nil, nil, nil, nil, nil ],
            style: [ nil, nil, nil, styles[:money], styles[:money], styles[:input], styles[:input], styles[:input] ],
            escape_formulas: true
          )
        end
        add_list_validation(sheet, "F2:F#{employees.length + 1}", %w[YES NO], prompt: "Choose whether these tips were already paid outside payroll.") if employees.any?
        sheet.auto_filter = "A1:H#{[ employees.length + 1, 2 ].max}"
        freeze_header!(sheet)
        sheet.column_widths(14, 28, 20, 14, 14, 22, 30, 36)
      end
    end

    def add_owner_period_pay_sheet(workbook, styles)
      workbook.add_worksheet(name: OWNER_PERIOD_PAY_SHEET) do |sheet|
        sheet.add_row(
          [ "Employee ID", "Employee", "Pay this employee", "Scope confirmation", "Effective pay date", "Source / reason", "Notes" ],
          style: styles[:header]
        )
        variable_salary_employees.each do |employee|
          sheet.add_row(
            [ employee.id, employee.full_name, nil, "THIS EMPLOYEE ONLY", pay_date, nil, nil ],
            style: [ nil, nil, styles[:money], styles[:input], styles[:date], styles[:input], styles[:input] ],
            escape_formulas: true
          )
        end
        if variable_salary_employees.any?
          add_list_validation(
            sheet,
            "D2:D#{variable_salary_employees.length + 1}",
            [ "THIS EMPLOYEE ONLY" ],
            prompt: "Cornerstone requires one separate pay amount per person."
          )
        end
        if variable_salary_employees.empty?
          sheet.add_row([ "Reference only", "No variable-pay employees are active for this payroll." ], style: styles[:note])
        end
        sheet.add_row([ "Important", "Enter a separate amount for each person. A combined owner amount is rejected." ], style: styles[:note])
        freeze_header!(sheet)
        sheet.column_widths(14, 28, 20, 24, 18, 32, 38)
      end
    end

    def add_one_time_components_sheet(workbook, styles)
      workbook.add_worksheet(name: ONE_TIME_COMPONENTS_SHEET) do |sheet|
        sheet.add_row(
          [ "Employee ID", "Employee", "Type", "Label", "Amount", "Category", "Recipient / payee", "Effective pay date", "Source / reason", "Notes" ],
          style: styles[:header]
        )
        employees.each do |employee|
          ONE_TIME_ROWS_PER_EMPLOYEE.times do
            sheet.add_row(
              [ employee.id, employee.full_name, nil, nil, nil, nil, nil, pay_date, nil, nil ],
              style: [ nil, nil, styles[:input], styles[:input], styles[:money], styles[:input], styles[:input], styles[:date], styles[:input], styles[:input] ],
              escape_formulas: true
            )
          end
        end
        component_last_row = employees.length * ONE_TIME_ROWS_PER_EMPLOYEE + 1
        if employees.any?
          add_list_validation(
            sheet,
            "C2:C#{component_last_row}",
            PayrollImport::LoanTipExcelParser::GENERATED_COMPONENT_TYPES.keys,
            prompt: "Choose the item type; Cornerstone derives the correct tax treatment."
          )
          add_list_validation(
            sheet,
            "F2:F#{component_last_row}",
            PayrollFieldDefinition::CATEGORIES - %w[loan retirement],
            prompt: "Choose a category. Manage loans and retirement directly in Cornerstone."
          )
        end
        sheet.add_row(
          [ "Allowed types", "BONUS · REIMBURSEMENT · OTHER TAXABLE EARNING · POST-TAX DEDUCTION" ],
          style: styles[:note]
        )
        sheet.add_row([ "More than two items", "Copy one of the employee's rows when that person has more than two one-time items." ], style: styles[:note])
        sheet.add_row([ "Recurring items", "Change recurring deductions, additions, loans, or retirement setup in Cornerstone—not in this sheet." ], style: styles[:note])
        freeze_header!(sheet)
        sheet.column_widths(14, 28, 26, 26, 14, 18, 24, 18, 32, 38)
      end
    end

    def add_deductions_and_loans_sheet(workbook, styles)
      workbook.add_worksheet(name: DEDUCTIONS_LOANS_SHEET) do |sheet|
        headers = [
          "Employee ID", "Employee", "Component ID", "Component", "Type", "Current amount",
          "Action (KEEP/CHANGE/STOP)", "Amount this payroll", "Effective date", "Stop date / rule",
          "Opening balance", "New advance", "Payment", "Ending balance", "Recipient / payee", "Source", "Notes"
        ]
        sheet.add_row(headers, style: styles[:header])

        component_rows.each do |row|
          sheet.add_row(
            row,
            style: [ nil, nil, nil, nil, nil, nil, styles[:input], styles[:money], styles[:date], styles[:input],
                    styles[:money], styles[:money], styles[:money], styles[:money], styles[:input], styles[:input], styles[:input] ],
            escape_formulas: true
          )
        end
        sheet.add_row([ "Reference only", "Recurring setup changes and new loan advances must be reviewed in Cornerstone before import." ], style: styles[:note])
        freeze_header!(sheet)
        sheet.column_widths(14, 28, 15, 26, 20, 16, 25, 18, 16, 24, 16, 14, 14, 16, 22, 28, 36)
      end
    end

    def component_rows
      rows = employees.flat_map do |employee|
        assignment_rows = employee.employee_payroll_fields.active.effective_on(pay_date).map do |assignment|
          definition = assignment.payroll_field_definition
          loan = assignment.employee_loan
          component_type = if loan&.recurring_no_balance?
            "recurring deduction (no balance)"
          elsif loan&.balance_tracked?
            "installment loan"
          else
            definition.category
          end
          [
            employee.id, employee.full_name, definition.id, definition.name, component_type,
            assignment.effective_amount_for(0), "KEEP", nil, pay_date, assignment.end_date,
            loan&.balance_tracked? ? loan.current_balance : nil, nil, nil, nil, nil, "Cornerstone recurring setup", nil
          ]
        end

        assigned_loan_ids = employee.employee_payroll_fields.filter_map(&:employee_loan_id)
        loan_rows = employee.employee_loans.active.reject { |loan| assigned_loan_ids.include?(loan.id) }.map do |loan|
          [
            employee.id, employee.full_name, "loan-#{loan.id}", loan.name,
            loan.recurring_no_balance? ? "recurring deduction (no balance)" : "installment loan", loan.payment_amount,
            "KEEP", nil, pay_date, nil, loan.current_balance, nil, nil, nil, nil,
            "Cornerstone loan ledger", nil
          ]
        end
        legacy_rows = Array(employee.default_payroll_adjustments).each_with_index.filter_map do |adjustment, index|
          data = adjustment.to_h.with_indifferent_access
          next if data[:active] == false

          [
            employee.id, employee.full_name, "legacy-#{index + 1}", data[:label], data[:treatment], data[:amount],
            "KEEP", nil, pay_date, nil, nil, nil, nil, nil, nil,
            "Cornerstone recurring setup", nil
          ]
        end

        assignment_rows + loan_rows + legacy_rows
      end

      return rows if rows.any?

      [ [ nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil ] ]
    end

    def variable_salary_employees
      @variable_salary_employees ||= employees.select { |employee| employee.payroll_compensation_on(end_date).variable_salary? }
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
        error: "Use the dropdown so Cornerstone can validate this payroll safely.",
        showInputMessage: true,
        promptTitle: "Cornerstone payroll",
        prompt: prompt
      )
    end
  end
end
