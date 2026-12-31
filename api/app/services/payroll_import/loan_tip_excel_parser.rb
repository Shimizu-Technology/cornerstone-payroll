# frozen_string_literal: true

module PayrollImport
  # Parses the MoSa Excel template containing tips and loans
  #
  # Sheet structure:
  #   TIPS - BOH: Row 4=headers, data from row 5. Col C=Last Name, Col D=First Name, Col F=Tip Amount
  #   TIPS - FOH: Row 4=headers, data from row 5. Col C=Last Name, Col D=First Name, Col F=Tip Amount
  #   LOANS (NO INSTALLMENTS): Same structure, Col F=Loan Amount
  #   INSTALLMENT LOANS: Col C=Last, Col D=First, Col F=Beginning Balance,
  #     Col G=New Loan Amount, Col H=Payment This Period, Col I=Estimated Ending Balance
  #   SUMMARY: Skip (broken)
  #
  # Returns array of hashes:
  # - last_name (string)
  # - first_name (string)
  # - total_tips (decimal)
  # - tips_boh (decimal)
  # - tips_foh (decimal)
  # - tip_pool (string): "boh", "foh", or "mixed"
  # - loan_deduction (decimal): one-payroll deduction + installment payment
  # - one_payroll_deduction (decimal): generated-template amount that is not a
  #   recurring setup and remains a direct deduction for this payroll only
  # - recurring_loan_deduction (decimal): legacy LOANS (NO INSTALLMENTS)
  #   amount. It reconciles to a named no-balance deduction ledger when one is
  #   set up; otherwise it is a direct deduction for this payroll only
  # - installment_beginning_balance (decimal)
  # - installment_new_amount (decimal)
  # - installment_payment (decimal)
  # - installment_estimated_ending_balance (decimal)
  # - installment_row_count (integer): installment rows merged into this person
  class LoanTipExcelParser
    class InvalidWorkbook < ArgumentError; end
    # An amount typed with a comma in the wrong place, such as "1,00".
    class MalformedAmount < InvalidWorkbook; end

    # "1,000", "$12,345.67": commas only between groups of three digits.
    GROUPED_AMOUNT = /\A[-+]?\$?\s*[-+]?[1-9]\d{0,2}(?:,\d{3})+(?:\.\d*)?\z/

    TIPS_BOH_SHEET = "TIPS - BOH"
    TIPS_FOH_SHEET = "TIPS - FOH"
    LOANS_SHEET = "LOANS (NO INSTALLMENTS)"
    INSTALLMENT_SHEET = "INSTALLMENT LOANS"
    BONUS_SHEET = "BONUSES"
    SKIP_SHEETS = [ "SUMMARY" ].freeze
    # A change workbook lists one payroll's employees; far more rows than this
    # is not one, and every sheet loop runs to the last row.
    MAX_SHEET_ROWS = 10_000
    # The sheets parse_workbook reads, the only ones held to MAX_SHEET_ROWS.
    # Others, like SUMMARY, are still checked against Excel's own grid.
    READ_SHEETS = [
      "START HERE", TIPS_BOH_SHEET, TIPS_FOH_SHEET, LOANS_SHEET, INSTALLMENT_SHEET, BONUS_SHEET,
      PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET, PayrollImport::MosaSupplementalTemplate::OWNER_PERIOD_PAY_SHEET,
      PayrollImport::MosaSupplementalTemplate::ONE_TIME_COMPONENTS_SHEET, PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET,
      PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET
    ].freeze
    UNREADABLE = "We couldn’t read the change workbook. Open it in Excel, save it as .xlsx, and upload it again."
    # Month/day/year, optionally followed by a time ("11/01/2026 12:00 AM").
    US_DATE = %r{\A(\d{1,2})/(\d{1,2})/(\d{2}|\d{4})(?:\s|\z)}
    GENERATED_COMPONENT_TYPES = {
      "BONUS" => { kind: "addition", tax_treatment: "taxable_addition", default_label: "Bonus", default_category: "other" },
      "REIMBURSEMENT" => { kind: "addition", tax_treatment: "non_taxable_addition", default_label: "Reimbursement", default_category: "reimbursement" },
      "OTHER TAXABLE EARNING" => { kind: "addition", tax_treatment: "taxable_addition", default_label: "Other taxable earning", default_category: "other" },
      "POST-TAX DEDUCTION" => { kind: "deduction", tax_treatment: "post_tax_deduction", default_label: "Post-tax deduction", default_category: "other" }
    }.freeze

    class << self
      def parse(file_path)
        new(file_path).parse
      end

      def parse_with_metadata(file_path)
        new(file_path).parse_with_metadata
      end

      def parse_file(file)
        parse_file_with_metadata(file).fetch(:rows)
      end

      def parse_file_with_metadata(file)
        return parse_with_metadata(file.path) if file.respond_to?(:path)

        tempfile = save_to_temp(file)
        begin
          parse_with_metadata(tempfile.path)
        ensure
          tempfile.unlink if tempfile
        end
      end

      private

      def save_to_temp(file)
        tempfile = Tempfile.new([ "upload", ".xlsx" ])
        tempfile.binmode
        tempfile.write(file.read)
        tempfile.close
        tempfile
      end
    end

    def initialize(file_path)
      @file_path = file_path
      validate_file!
    end

    def parse
      parse_with_metadata.fetch(:rows)
    end

    # Roo reads a clean copy SafeXlsx writes from the upload's checked parts,
    # never the upload itself.
    def parse_with_metadata
      SafeXlsx::ValidatedCopy.open_roo(file_path, max_rows: MAX_SHEET_ROWS, row_limit_sheets: READ_SHEETS) { |xlsx, _copy| parse_workbook(xlsx) }
    rescue SafeXlsx::ValidatedCopy::Invalid => error
      raise InvalidWorkbook, refusal_message(error)
    rescue InvalidWorkbook
      raise
    rescue StandardError => error
      Rails.logger.warn("Change workbook could not be read (#{error.class.name})")
      raise InvalidWorkbook, UNREADABLE
    end

    private

    attr_reader :file_path

    def parse_workbook(xlsx)
      employees = {}
      metadata = workbook_metadata(xlsx)
      if xlsx.sheets.include?("START HERE") &&
          !PayrollImport::MosaSupplementalTemplate::SUPPORTED_SCHEMA_VERSIONS.include?(metadata[:schema_version])
        raise InvalidWorkbook, "This Cornerstone change workbook version is not supported. Download a fresh workbook for this payroll."
      end

      if generated_template?(xlsx, metadata)
        parse_generated_employee_changes(xlsx, employees, schema_version: metadata[:schema_version])
        parse_generated_owner_period_pay(xlsx, employees, pay_date: metadata[:pay_date])
        parse_generated_one_time_components(xlsx, employees, pay_date: metadata[:pay_date])
        parse_generated_deductions_and_loans(xlsx, employees)
        reject_generated_hour_corrections!(xlsx)
      else
        parse_tips_sheet(xlsx, TIPS_BOH_SHEET, "boh", employees)
        parse_tips_sheet(xlsx, TIPS_FOH_SHEET, "foh", employees)
        parse_loans_sheet(xlsx, employees)
        parse_installment_sheet(xlsx, employees)
        parse_bonus_sheet(xlsx, employees)
      end

      if metadata[:no_changes] && employees.values.any? { |employee| supplemental_changes?(employee) }
        raise InvalidWorkbook, "The workbook says there are no supplemental changes but also contains changed rows."
      end

      { rows: employees.values, metadata: metadata }
    end

    def refusal_message(error)
      case error.reason
      when :macros
        "The change workbook contains macros, which Cornerstone does not accept. Save it as an Excel Workbook (.xlsx) and upload it again."
      when :too_many_parts, :too_large, :structure_too_large, :too_many_rows, :too_many_columns, :duplicate_sheet_names
        "The change workbook can’t be read: #{error.message}"
      else UNREADABLE
      end
    end

    def validate_file!
      raise InvalidWorkbook, "The change workbook could not be found. Upload it again." unless File.exist?(file_path)

      unless file_path.match?(/\.xlsx\z/i)
        raise InvalidWorkbook, "The change workbook must be an Excel .xlsx file."
      end
    end

    def employee_key(last_name, first_name, employee_id = nil)
      return "id:#{employee_id}" if employee_id.present?

      "name:#{last_name&.strip&.downcase}|#{first_name&.strip&.downcase}"
    end

    def find_or_init(employees, last_name, first_name, employee_id: nil, employee_name: nil)
      key = employee_key(last_name, first_name, employee_id)
      employees[key] ||= {
        employee_id: employee_id&.to_i,
        employee_name: employee_name.to_s.strip.presence,
        last_name: last_name&.strip,
        first_name: first_name&.strip,
        total_tips: 0.0,
        tips_boh: 0.0,
        tips_foh: 0.0,
        tip_pool: nil,
        loan_deduction: 0.0,
        one_payroll_deduction: 0.0,
        recurring_loan_deduction: 0.0,
        installment_beginning_balance: 0.0,
        installment_new_amount: 0.0,
        installment_payment: 0.0,
        installment_estimated_ending_balance: 0.0,
        installment_row_count: 0,
        payroll_components: []
      }
    end

    def generated_template?(xlsx, metadata)
      return false unless xlsx.sheets.include?("START HERE")

      PayrollImport::MosaSupplementalTemplate::SUPPORTED_SCHEMA_VERSIONS.include?(metadata[:schema_version])
    end

    def workbook_metadata(xlsx)
      if xlsx.sheets.include?("START HERE")
        sheet = xlsx.sheet("START HERE")
        values = (1..sheet.last_row.to_i).each_with_object({}) do |row, result|
          label = sheet.cell(row, 1).to_s.strip.downcase
          result[label] = sheet.cell(row, 2) if label.present?
        end
        {
          schema_version: values["schema version"].to_s.strip.presence,
          company_id: integer(values["company id"]),
          period_start: date(values["pay period start"]),
          period_end: date(values["pay period end"]),
          pay_date: date(values["pay date"]),
          template_revision: integer(values["template revision"]),
          prior_revision_replaced: values["prior revision replaced"].to_s.strip.presence,
          submitter: values["submitter"].to_s.strip.presence,
          submitted_at: values["submitted at"].to_s.strip.presence,
          revel_filename: values["revel filename"].to_s.strip.presence,
          no_changes: yes?(values[PayrollImport::MosaSupplementalTemplate::NOTHING_TO_REPORT_LABEL.downcase] ||
            values[PayrollImport::MosaSupplementalTemplate::EARLIER_NOTHING_TO_REPORT_LABEL.downcase]),
          attestation: values["attestation"].to_s.strip.presence
        }
      else
        legacy_metadata(xlsx)
      end
    end

    def legacy_metadata(xlsx)
      candidate = [ TIPS_BOH_SHEET, TIPS_FOH_SHEET, LOANS_SHEET, INSTALLMENT_SHEET, BONUS_SHEET ]
        .find { |sheet_name| xlsx.sheets.include?(sheet_name) }
      return {} unless candidate

      sheet = xlsx.sheet(candidate)
      # MoSa's current template keeps the dates in C2/C3; older copies used F2/F3.
      {
        schema_version: "mosa-legacy-workbook",
        period_end: exact_date(sheet.cell(2, 3)) || date(sheet.cell(2, 6)),
        pay_date: exact_date(sheet.cell(3, 3)) || date(sheet.cell(3, 6)),
        no_changes: false
      }
    end

    def parse_generated_employee_changes(xlsx, employees, schema_version:)
      sheet = xlsx.sheet(PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET)
      each_data_row(sheet, 2) do |row_num|
        employee_id = integer(sheet.cell(row_num, 1))
        employee_name = sheet.cell(row_num, 2).to_s.strip
        last_column = schema_version == PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION ? 8 : 12
        values = (4..last_column).map { |column| sheet.cell(row_num, column) }
        next if values.all?(&:blank?)
        raise InvalidWorkbook, "EMPLOYEE CHANGES row #{row_num}: Employee ID is required." unless employee_id

        names = employee_name.split
        employee = find_or_init(
          employees,
          names.last,
          names[0...-1].join(" "),
          employee_id: employee_id,
          employee_name: employee_name
        )
        employee[:tips_boh] += to_decimal(sheet.cell(row_num, 4))
        employee[:tips_foh] += to_decimal(sheet.cell(row_num, 5))
        employee[:total_tips] = employee[:tips_boh] + employee[:tips_foh]
        employee[:tip_pool] = tip_pool(employee)
        employee[:tips_already_paid] = yes_no(sheet.cell(row_num, 6), row_num: row_num)
        if schema_version == PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION
          employee[:source] = sheet.cell(row_num, 7).to_s.strip.presence
          employee[:notes] = sheet.cell(row_num, 8).to_s.strip.presence
        else
          bonus = sheet.cell(row_num, 7)
          employee[:bonus] = PayrollBonusInput.amount(plain_amount(bonus)) unless bonus.blank?
          deduction = to_decimal(sheet.cell(row_num, 8))
          employee[:one_payroll_deduction] += deduction
          employee[:loan_deduction] += deduction
          employee[:effective_date] = date(sheet.cell(row_num, 9))
          employee[:recipient] = sheet.cell(row_num, 10).to_s.strip.presence
          employee[:source] = sheet.cell(row_num, 11).to_s.strip.presence
          employee[:notes] = sheet.cell(row_num, 12).to_s.strip.presence
        end
      rescue InvalidWorkbook => e
        raise InvalidWorkbook, "EMPLOYEE CHANGES row #{row_num}: #{e.message}" unless e.message.start_with?("EMPLOYEE CHANGES row")

        raise
      end
    end

    def parse_generated_owner_period_pay(xlsx, employees, pay_date:)
      return unless xlsx.sheets.include?(PayrollImport::MosaSupplementalTemplate::OWNER_PERIOD_PAY_SHEET)

      sheet = xlsx.sheet(PayrollImport::MosaSupplementalTemplate::OWNER_PERIOD_PAY_SHEET)
      each_data_row(sheet, 2) do |row_num|
        amount_cell = sheet.cell(row_num, 3)
        next if amount_cell.blank?

        employee_id = integer(sheet.cell(row_num, 1))
        employee_name = sheet.cell(row_num, 2).to_s.strip
        amount = positive_decimal!(amount_cell, "OWNER PERIOD PAY row #{row_num}: Pay this employee")
        scope = sheet.cell(row_num, 4).to_s.strip.upcase
        effective_pay_date = date(sheet.cell(row_num, 5))
        source = sheet.cell(row_num, 6).to_s.strip
        raise InvalidWorkbook, "OWNER PERIOD PAY row #{row_num}: Employee ID is required." unless employee_id
        unless scope == "THIS EMPLOYEE ONLY"
          raise InvalidWorkbook, "OWNER PERIOD PAY row #{row_num}: confirm THIS EMPLOYEE ONLY. Combined owner amounts are not accepted."
        end
        unless effective_pay_date && pay_date && effective_pay_date == pay_date
          raise InvalidWorkbook, "OWNER PERIOD PAY row #{row_num}: Effective pay date must match the workbook pay date."
        end
        raise InvalidWorkbook, "OWNER PERIOD PAY row #{row_num}: Source / reason is required." if source.blank?

        names = employee_name.split
        employee = find_or_init(employees, names.last, names[0...-1].join(" "), employee_id: employee_id, employee_name: employee_name)
        raise InvalidWorkbook, "OWNER PERIOD PAY row #{row_num}: Duplicate period pay for #{employee_name}." if employee[:period_pay].present?

        employee[:period_pay] = amount
        employee[:period_pay_evidence] = {
          scope: scope,
          effective_pay_date: effective_pay_date.iso8601,
          source: source,
          notes: sheet.cell(row_num, 7).to_s.strip.presence
        }
      end
    end

    def parse_generated_one_time_components(xlsx, employees, pay_date:)
      return unless xlsx.sheets.include?(PayrollImport::MosaSupplementalTemplate::ONE_TIME_COMPONENTS_SHEET)

      sheet = xlsx.sheet(PayrollImport::MosaSupplementalTemplate::ONE_TIME_COMPONENTS_SHEET)
      each_data_row(sheet, 2) do |row_num|
        type = sheet.cell(row_num, 3).to_s.strip.upcase
        label = sheet.cell(row_num, 4).to_s.strip
        amount_cell = sheet.cell(row_num, 5)
        next if type.blank? && label.blank? && amount_cell.blank?

        employee_id = integer(sheet.cell(row_num, 1))
        employee_name = sheet.cell(row_num, 2).to_s.strip
        rule = GENERATED_COMPONENT_TYPES[type]
        raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Employee ID is required." unless employee_id
        raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Type is not supported." unless rule

        amount = positive_decimal!(amount_cell, "ONE-TIME COMPONENTS row #{row_num}: Amount")
        category = sheet.cell(row_num, 6).to_s.strip.downcase.tr(" ", "_").presence || rule.fetch(:default_category)
        payee = sheet.cell(row_num, 7).to_s.strip.presence
        effective_pay_date = date(sheet.cell(row_num, 8))
        source = sheet.cell(row_num, 9).to_s.strip
        raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Category is not supported." unless PayrollFieldDefinition::CATEGORIES.include?(category)
        if category.in?(%w[loan retirement])
          raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Manage #{category} in Cornerstone so balances and annual limits stay correct."
        end
        if type == "REIMBURSEMENT" && category != "reimbursement"
          raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Reimbursements must use the reimbursement category."
        end
        if type.in?([ "BONUS", "OTHER TAXABLE EARNING" ]) && category != "other"
          raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: #{type.titleize} must use the other category."
        end
        if rule[:kind] == "deduction" && payee.blank?
          raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Recipient / payee is required for this type."
        end
        unless effective_pay_date && pay_date && effective_pay_date == pay_date
          raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Effective pay date must match the workbook pay date."
        end
        raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Source / reason is required." if source.blank?

        names = employee_name.split
        employee = find_or_init(employees, names.last, names[0...-1].join(" "), employee_id: employee_id, employee_name: employee_name)
        component = {
          component_type: type,
          label: label.presence || rule.fetch(:default_label),
          amount: amount,
          kind: rule.fetch(:kind),
          tax_treatment: rule.fetch(:tax_treatment),
          category: category,
          reporting_group: nil,
          payee_name: payee,
          effective_pay_date: effective_pay_date.iso8601,
          source: source,
          notes: sheet.cell(row_num, 10).to_s.strip.presence
        }
        duplicate = employee[:payroll_components].any? do |existing|
          existing[:label].casecmp?(component[:label]) && existing[:tax_treatment] == component[:tax_treatment]
        end
        raise InvalidWorkbook, "ONE-TIME COMPONENTS row #{row_num}: Duplicate component #{component[:label]} for #{employee_name}." if duplicate

        employee[:payroll_components] << component
      end
    end

    def parse_generated_deductions_and_loans(xlsx, employees)
      sheet = xlsx.sheet(PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET)
      each_data_row(sheet, 2) do |row_num|
        action = sheet.cell(row_num, 7).to_s.strip.upcase
        amount = to_decimal(sheet.cell(row_num, 8))
        opening = to_decimal(sheet.cell(row_num, 11))
        addition = to_decimal(sheet.cell(row_num, 12))
        payment = to_decimal(sheet.cell(row_num, 13))
        ending = to_decimal(sheet.cell(row_num, 14))
        next if action.blank? && [ amount, addition, payment ].all?(&:zero?)
        next if action == "KEEP" && [ amount, addition, payment ].all?(&:zero?)

        employee_id = integer(sheet.cell(row_num, 1))
        raise InvalidWorkbook, "DEDUCTIONS & LOANS row #{row_num}: Employee ID is required." unless employee_id
        raise InvalidWorkbook, "DEDUCTIONS & LOANS row #{row_num}: Action must be KEEP, CHANGE, or STOP." unless action.in?(%w[KEEP CHANGE STOP])
        if ending.positive? && (opening + addition - payment - ending).abs > 0.01
          raise InvalidWorkbook, "DEDUCTIONS & LOANS row #{row_num}: Opening balance + new advance - payment must equal ending balance."
        end
        unless action == "KEEP" && addition.zero?
          raise InvalidWorkbook,
                "DEDUCTIONS & LOANS row #{row_num}: recurring setup changes and new loan advances must be made and reviewed in Cornerstone before this payroll is imported."
        end

        employee_name = sheet.cell(row_num, 2).to_s.strip
        names = employee_name.split
        employee = find_or_init(
          employees,
          names.last,
          names[0...-1].join(" "),
          employee_id: employee_id,
          employee_name: employee_name
        )
        employee[:recurring_loan_deduction] += amount
        employee[:installment_beginning_balance] = [ employee[:installment_beginning_balance], opening ].max
        employee[:installment_new_amount] += addition
        employee[:installment_payment] += payment
        employee[:installment_estimated_ending_balance] = [ employee[:installment_estimated_ending_balance], ending ].max
        employee[:installment_row_count] += 1 if [ opening, addition, payment, ending ].any?(&:positive?)
        employee[:loan_deduction] += amount + payment
        employee[:loan_action] = action
        employee[:component_reference] = sheet.cell(row_num, 3).to_s.strip.presence
        employee[:effective_date] ||= date(sheet.cell(row_num, 9))
        employee[:recipient] ||= sheet.cell(row_num, 15).to_s.strip.presence
        employee[:source] ||= sheet.cell(row_num, 16).to_s.strip.presence
      end
    end

    def reject_generated_hour_corrections!(xlsx)
      return unless xlsx.sheets.include?(PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET)

      sheet = xlsx.sheet(PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET)
      each_data_row(sheet, 2) do |row_num|
        next if (1..10).all? { |column| sheet.cell(row_num, column).blank? }

        raise InvalidWorkbook,
              "HOUR CORRECTIONS row #{row_num}: review hour corrections in Cornerstone before importing; this workbook cannot silently change Revel hours."
      end
    end

    def tip_pool(employee)
      return "mixed" if employee[:tips_boh].positive? && employee[:tips_foh].positive?
      return "boh" if employee[:tips_boh].positive?
      return "foh" if employee[:tips_foh].positive?

      nil
    end

    def yes_no(value, row_num:)
      normalized = value.to_s.strip.upcase
      return nil if normalized.blank?
      return true if normalized == "YES"
      return false if normalized == "NO"

      raise InvalidWorkbook, "Tips already paid must be YES or NO (row #{row_num})."
    end

    def yes?(value)
      value.to_s.strip.casecmp("YES").zero?
    end

    def positive_decimal!(value, label)
      number = begin
        BigDecimal(plain_amount(value), exception: false)
      rescue MalformedAmount => e
        raise InvalidWorkbook, "#{label}: #{e.message}"
      end
      raise InvalidWorkbook, "#{label} must be a positive amount." unless number&.finite? && number.positive?

      number.round(2)
    end

    def supplemental_changes?(employee)
      employee[:total_tips].to_d.nonzero? ||
        employee[:loan_deduction].to_d.nonzero? ||
        employee[:bonus].present? ||
        employee[:period_pay].present? ||
        Array(employee[:payroll_components]).any?
    end

    def integer(value)
      return nil if value.blank?

      Integer(Float(value))
    rescue ArgumentError, TypeError
      nil
    end

    # Older templates keep a label such as "May 2026" in C2/C3; only a full date
    # there counts, so those copies fall through to F2/F3.
    def exact_date(value)
      return value.to_date if value.is_a?(Date) || value.is_a?(Time)
      return unless value.is_a?(String)

      text = value.strip
      date(text) if text.match?(US_DATE) || text.match?(/\A\d{4}-\d{2}-\d{2}(?:[\sT]|\z)/)
    end

    def date(value)
      return nil if value.blank?
      # Typed dates are US month/day; String#to_date would read them day/month.
      if value.is_a?(String) && (match = value.strip.match(US_DATE))
        year = match[3].length == 2 ? 2000 + match[3].to_i : match[3].to_i
        return Date.new(year, match[1].to_i, match[2].to_i)
      end
      return value.to_date if value.respond_to?(:to_date)

      Date.parse(value.to_s)
    rescue Date::Error
      nil
    end

    def parse_tips_sheet(xlsx, sheet_name, pool, employees)
      return unless xlsx.sheets.include?(sheet_name)

      sheet = xlsx.sheet(sheet_name)
      # Row 4 is the header row in both BOH and FOH; data starts at row 5.
      start_row = 5

      each_data_row(sheet, start_row) do |row_num|
        last_name = sheet.cell(row_num, 3)   # Col C
        first_name = sheet.cell(row_num, 4)  # Col D
        tip_amount = sheet.cell(row_num, 6)  # Col F

        next if last_name.blank?

        amount = to_decimal(tip_amount)
        next if amount.zero?

        emp = find_or_init(employees, last_name, first_name)
        emp[:total_tips] += amount
        emp[pool == "boh" ? :tips_boh : :tips_foh] += amount

        # Preserve dual-pool visibility when an employee appears in both BOH and FOH sheets.
        if emp[:tip_pool].nil?
          emp[:tip_pool] = pool
        elsif emp[:tip_pool] != pool
          emp[:tip_pool] = "mixed"
        end
      end
    end

    def parse_loans_sheet(xlsx, employees)
      return unless xlsx.sheets.include?(LOANS_SHEET)

      sheet = xlsx.sheet(LOANS_SHEET)

      each_data_row(sheet, 5) do |row_num|
        last_name = sheet.cell(row_num, 3)   # Col C
        first_name = sheet.cell(row_num, 4)  # Col D
        loan_amount = sheet.cell(row_num, 6) # Col F

        next if last_name.blank?

        amount = to_decimal(loan_amount)
        next if amount.zero?

        emp = find_or_init(employees, last_name, first_name)
        emp[:recurring_loan_deduction] += amount
        emp[:loan_deduction] += amount
      end
    end

    def parse_installment_sheet(xlsx, employees)
      return unless xlsx.sheets.include?(INSTALLMENT_SHEET)

      sheet = xlsx.sheet(INSTALLMENT_SHEET)

      each_data_row(sheet, 5) do |row_num|
        last_name = sheet.cell(row_num, 3)          # Col C
        first_name = sheet.cell(row_num, 4)         # Col D
        beginning_balance = sheet.cell(row_num, 6)  # Col F
        new_amount = sheet.cell(row_num, 7)         # Col G
        payment = sheet.cell(row_num, 8)            # Col H = Payment This Period
        estimated_ending = sheet.cell(row_num, 9)   # Col I

        next if last_name.blank?

        beginning_balance_amount = to_decimal(beginning_balance)
        new_amount_value = to_decimal(new_amount)
        payment_amount = to_decimal(payment)
        estimated_ending_amount = to_decimal(estimated_ending)
        next if [ beginning_balance_amount, new_amount_value, payment_amount, estimated_ending_amount ].all?(&:zero?)

        emp = find_or_init(employees, last_name, first_name)
        emp[:installment_beginning_balance] = [ emp[:installment_beginning_balance], beginning_balance_amount ].max
        emp[:installment_new_amount] += new_amount_value
        emp[:installment_payment] += payment_amount
        emp[:installment_estimated_ending_balance] = [ emp[:installment_estimated_ending_balance], estimated_ending_amount ].max
        emp[:installment_row_count] += 1
        emp[:loan_deduction] += payment_amount
      end
    end

    # Optional explicit bonus sheet: row 4 headers, C last name, D first name,
    # F one-time bonus. Blank is absent; zero explicitly clears an imported bonus.
    def parse_bonus_sheet(xlsx, employees)
      return unless xlsx.sheets.include?(BONUS_SHEET)

      sheet = xlsx.sheet(BONUS_SHEET)
      each_data_row(sheet, 5) do |row_num|
        last_name = sheet.cell(row_num, 3)
        first_name = sheet.cell(row_num, 4)
        value = sheet.cell(row_num, 6)
        next if last_name.blank? || value.blank?

        employee = find_or_init(employees, last_name, first_name)
        raise InvalidWorkbook, "Duplicate bonus row for #{first_name} #{last_name}." if employee.key?(:bonus)

        employee[:bonus] = begin
          PayrollBonusInput.amount(plain_amount(value))
        rescue ArgumentError => e
          raise InvalidWorkbook, e.message
        end
      rescue InvalidWorkbook => e
        raise InvalidWorkbook, "BONUSES row #{row_num}: #{e.message}"
      end
    end

    def to_decimal(value)
      case value
      when Numeric
        value.to_f.round(2)
      when String
        Float(plain_amount(value)).round(2)
      else
        0.0
      end
    rescue MalformedAmount
      raise
    rescue ArgumentError, TypeError
      0.0
    end

    # A typed amount without its dollar sign and thousands commas. "1,000.00"
    # is 1000.00, but "1,00" could be 1.00 or 100, so it is refused.
    def plain_amount(value)
      text = value.to_s.strip
      plain = text.delete("$,")
      if text.include?(",") && BigDecimal(plain, exception: false) && !text.match?(GROUPED_AMOUNT)
        raise MalformedAmount,
              "\u201C#{text.truncate(40)}\u201D has a comma in the wrong place. Type only the number, like 1000.00."
      end

      plain
    end

    def each_data_row(sheet, start_row)
      last_row = sheet.last_row.to_i
      return if last_row < start_row

      (start_row..last_row).each do |row_num|
        yield row_num
      rescue MalformedAmount => e
        raise InvalidWorkbook, "#{sheet.default_sheet} row #{row_num}: #{e.message}"
      end
    end
  end
end
