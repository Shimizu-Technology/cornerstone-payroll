# frozen_string_literal: true

require "bigdecimal"
require "csv"
require "nokogiri"
require "set"
require "zip"

module PriorProviderHistory
  # Reads an uploaded register into pay periods of per-paycheck rows for
  # RegisterImport. Two layouts are accepted:
  #
  # - the Cornerstone Register CSV (RegisterTemplate), and
  # - a QuickBooks Payroll Register export (the Payroll Details report, the
  #   layout QuickbooksHistory::BundleParser reads), as .csv or .xlsx.
  #
  # Nothing missing is ever filled: an amount whose column the file lacks, or
  # whose cell is blank, stays nil so the operator confirms it before Plan
  # accepts the history. Every register total the file states as a plain
  # number (a QuickBooks Total row column, or a template register_* column)
  # must tie to all of its paycheck rows to the cent, or the file is refused;
  # totals that can't be checked (a formula or blank total, or paychecks with
  # the amount blank) are reported as unchecked, never as matching.
  #
  # Files are bounded before anything is built from them: size, rows, columns
  # and cell length, strict UTF-8 text with no control characters, and a
  # workbook is only ever read through SafeXlsx (archive, part and inflated
  # size limits). Formula cells and formula-like text in amount and date
  # columns are refused; imported text that a spreadsheet would run as a
  # formula is neutralized with a leading apostrophe.
  class RegisterFileParser
    class Invalid < ArgumentError
      attr_reader :problems

      def initialize(message, problems = [])
        super(message)
        @problems = problems
      end
    end

    class CellError < StandardError; end

    # A workbook number exactly as the file stores it, never a Float, plus its
    # formatted display text for identifier columns (zero-padded check numbers / SSNs).
    Num = Data.define(:raw, :formatted) do
      def initialize(raw:, formatted: nil)
        super
      end
    end
    # A workbook formula cell, at its spreadsheet reference.
    Formula = Data.define(:ref)
    # A workbook cell that is neither text, a number nor a date (a time or a boolean).
    Odd = Data.define(:text)
    Row = Data.define(:row_number, :source_name, :ssn_last4, :payment_reference, :amounts, :breakdowns, :column_amounts) do
      def initialize(row_number:, source_name:, ssn_last4:, payment_reference:, amounts:, breakdowns:, column_amounts: {})
        super
      end
    end
    Period = Data.define(:start_date, :end_date, :pay_date, :source_reference, :register_totals, :rows)
    # source: "total_row", "register_columns" or "none". checked and unchecked
    # list { "pay_date" (nil for a whole-file Total row), "field", "reason" }.
    # register_totals: a single pay period's register totals from a Total row,
    # only for the fields whose every column was checked.
    Tieout = Data.define(:source, :checked, :unchecked, :register_totals)
    Result = Data.define(:format, :periods, :present_fields, :ssn_column, :tieout, :warnings) do
      def row_count = periods.sum { |period| period.rows.size }
    end

    CORNERSTONE = "cornerstone_register_csv"
    QUICKBOOKS = "quickbooks_payroll_register"
    FORMAT_LABELS = { CORNERSTONE => "Cornerstone Register CSV", QUICKBOOKS => "QuickBooks Payroll Register" }.freeze
    EXTENSIONS = %w[.csv .xlsx].freeze
    MAX_BYTES = 5.megabytes
    MAX_ROWS = SourceAdapter::MAX_PAYCHECKS
    # Paycheck rows plus a report's title, header, subtotal, total and footer rows.
    MAX_SHEET_ROWS = MAX_ROWS + 100
    MAX_COLUMNS = 200
    MAX_CELL_TEXT = 1_000
    MAX_NAME = 200
    MAX_REFERENCE = 500
    MAX_PAYMENT_REFERENCE = 255
    MAX_LABEL = 160
    MAX_BREAKDOWN_LINES = 100
    MAX_HEADER_SCAN = 25
    MAX_PROBLEMS = 25
    MAX_ECHO = 40
    MAX_XLSX_PARTS = 100
    MAX_XLSX_PART_BYTES = 15.megabytes
    MAX_XLSX_TOTAL_BYTES = 20.megabytes
    ZIP_MAGIC = "PK\x03\x04".b.freeze
    CONTROL_CHARACTERS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/
    XML_PARSE_OPTIONS = Nokogiri::XML::ParseOptions::STRICT | Nokogiri::XML::ParseOptions::NONET
    FORMULA_CELLS = "//*[local-name()='sheetData']/*[local-name()='row']/*[local-name()='c'][*[local-name()='f']]"
    MONEY_TEXT = /\A(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?\z/
    DATE_TEXT = %r{\d{1,2}/\d{1,2}/\d{4}|\d{4}-\d{2}-\d{2}}
    DATE_RANGE = /\A\s*(#{DATE_TEXT})\s*(?:-|–|to)\s*(#{DATE_TEXT})\s*\z/i
    # A QuickBooks row spanning more than this is a year-to-date or opening
    # summary (QuickbooksHistory::BundleParser#opening_summary?), not a pay period.
    MAX_PERIOD_DAYS = 45
    # The amount fields each register total adds up.
    REGISTER_PARTS = {
      "gross_pay" => %w[gross_pay], "federal_income_tax" => %w[federal_income_tax],
      "social_security_tax" => %w[social_security_tax], "medicare_tax" => %w[medicare_tax],
      "deductions" => %w[pretax_deductions after_tax_deductions], "net_pay" => %w[net_pay],
      "employer_taxes" => %w[employer_social_security_tax employer_medicare_tax],
      "employer_contributions" => %w[employer_contributions]
    }.freeze
    MAX_MONEY = BigDecimal("9999999999.99")

    QB_REQUIRED = [ "Name", "Pay date", "Time period", "Gross pay - total", "Net pay" ].freeze
    # Cornerstone field => [QuickBooks columns summed into it, shown negative in QuickBooks].
    QB_FIELDS = {
      "gross_pay" => [ [ "Gross pay - total" ], false ],
      "federal_income_tax" => [ [ "Employee taxes - FIT", "Employee taxes - Federal Income Tax" ], true ],
      "social_security_tax" => [ [ "Employee taxes - SS", "Employee taxes - Social Security" ], true ],
      "medicare_tax" => [ [ "Employee taxes - Med", "Employee taxes - Medicare", "Employee taxes - Additional Medicare" ], true ],
      "pretax_deductions" => [ [ "Pretax deductions - total" ], true ],
      "after_tax_deductions" => [ [ "Employee Aftertax deductions - total" ], true ],
      "net_pay" => [ [ "Net pay" ], false ],
      "employer_social_security_tax" => [ [ "Employer taxes - SS", "Employer taxes - Social Security", "Employer taxes - Social Security Employer" ], false ],
      "employer_medicare_tax" => [ [ "Employer taxes - Med", "Employer taxes - Medicare", "Employer taxes - Medicare Employer" ], false ],
      "employer_contributions" => [ [ "Company contributions - total" ], false ]
    }.freeze
    # Breakdown => [column prefix, total column, shown negative in QuickBooks].
    QB_BREAKDOWNS = {
      "earnings_breakdown" => [ "Gross pay - ", "Gross pay - total", false ],
      "pretax_deduction_breakdown" => [ "Pretax deductions - ", "Pretax deductions - total", true ],
      "after_tax_deduction_breakdown" => [ "Employee Aftertax deductions - ", "Employee Aftertax deductions - total", true ],
      "employer_contribution_breakdown" => [ "Company contributions - ", "Company contributions - total", false ]
    }.freeze
    QB_SSN_COLUMNS = [ "SSN last 4", "SSN (last 4)", "Last 4 of SSN", "ssn_last4" ].freeze
    QB_CHECK_COLUMNS = [ "Check Number", "Check number", "Check No.", "Check no." ].freeze
    # Medicare is blank when its own column is, whatever Additional Medicare shows.
    QB_BASE_COLUMNS = { "medicare_tax" => [ "Employee taxes - Med", "Employee taxes - Medicare" ] }.freeze
    # Tax column groups whose other columns aren't Guam payroll fields: prefix => shown negative.
    QB_TAX_PREFIXES = { "Employee taxes - " => true, "Employer taxes - " => false }.freeze

    def self.neutralize(value) = SpreadsheetText.neutralize(value)

    def initialize(path:, filename:, byte_size: nil)
      @path = path.to_s
      @filename = filename.to_s
      @byte_size = byte_size
      @problems = []
      @problem_count = 0
      @warnings = []
    end

    def call
      extension = File.extname(@filename).downcase
      raise Invalid, "Upload the register as a .csv or .xlsx file" unless EXTENSIONS.include?(extension)

      size = @byte_size || File.size(@path)
      raise Invalid, "The register file is empty" if size.to_i.zero?
      raise Invalid, "Register files must be 5 MB or smaller" if size.to_i > MAX_BYTES || File.size(@path) > MAX_BYTES

      grid = extension == ".csv" ? csv_grid : xlsx_grid
      header_index, format = detect_format(grid)
      periods, present_fields, ssn_column, total = format == CORNERSTONE ? parse_cornerstone(grid, header_index) : parse_quickbooks(grid, header_index)
      # Unreadable rows are reported as themselves before any tie-out runs.
      refuse_problems!
      row_count = periods.sum { |period| period.rows.size }
      raise Invalid, "The register has no paycheck rows" if row_count.zero?
      raise Invalid, "The register has #{row_count} paycheck rows; import at most #{MAX_ROWS} at a time" if row_count > MAX_ROWS
      if periods.size > SourceAdapter::MAX_RUNS
        raise Invalid, "The register has #{periods.size} pay periods; one history can include at most #{SourceAdapter::MAX_RUNS}"
      end

      tieout = format == CORNERSTONE ? register_column_tieout(periods) : total_row_tieout(periods, total)
      Result.new(format: format, periods: periods, present_fields: present_fields, ssn_column: ssn_column,
        tieout: tieout, warnings: @warnings.uniq)
    end

    private

    # ---- Reading the file -------------------------------------------------

    def csv_grid
      bytes = File.binread(@path)
      raise Invalid, "This file is a workbook. Upload it with the .xlsx extension" if bytes.start_with?(ZIP_MAGIC)

      text = bytes.force_encoding(Encoding::UTF_8)
      raise Invalid, "The register isn't UTF-8 text. Save it as “CSV UTF-8” and upload it again" unless text.valid_encoding?

      text = text.delete_prefix("\uFEFF")
      raise Invalid, "The register contains binary or control characters. Save it as “CSV UTF-8” and upload it again" if text.match?(CONTROL_CHARACTERS)

      rows = []
      CSV.new(text).each do |row|
        raise Invalid, "The register has more than #{MAX_SHEET_ROWS} rows; import at most #{MAX_ROWS} paychecks at a time" if rows.size >= MAX_SHEET_ROWS
        raise Invalid, "Row #{rows.size + 1} has more than #{MAX_COLUMNS} columns" if row.size > MAX_COLUMNS
        if row.any? { |cell| cell.to_s.length > MAX_CELL_TEXT }
          raise Invalid, "Row #{rows.size + 1} has a cell longer than #{MAX_CELL_TEXT} characters"
        end

        rows << row.map { |cell| cell.nil? || cell.strip.empty? ? nil : cell }
      end
      rows
    rescue CSV::MalformedCSVError => error
      raise Invalid, "The CSV couldn't be read (#{error.message}). Export it again and upload the new file"
    end

    # Roo only ever opens the clean copy SafeXlsx writes after checking the
    # archive, and only the first worksheet is read.
    def xlsx_grid
      raise Invalid, "This file isn't an .xlsx workbook. Export the register again" unless File.binread(@path, 4) == ZIP_MAGIC

      SafeXlsx::ValidatedCopy.open_roo(@path, max_parts: MAX_XLSX_PARTS, max_part_bytes: MAX_XLSX_PART_BYTES,
        max_total_bytes: MAX_XLSX_TOTAL_BYTES, max_rows: MAX_SHEET_ROWS, max_columns: MAX_COLUMNS,
        rewrite_worksheet: method(:without_formula_caches)) do |xlsx, copy|
        info = copy.sheets.first
        raise Invalid, "The workbook has no worksheets" unless info

        formulas = info.formulas ? formula_cells(copy, info) : Set.new
        sheet = xlsx.sheet(info.name)
        # A formula cell with no saved result can lie past Roo's last value cell.
        last_row = [ sheet.last_row.to_i, formulas.map(&:first).max.to_i ].max
        last_column = [ sheet.last_column.to_i, formulas.map(&:last).max.to_i ].max
        raise Invalid, "The worksheet has more than #{MAX_SHEET_ROWS} rows" if last_row > MAX_SHEET_ROWS
        raise Invalid, "The worksheet has more than #{MAX_COLUMNS} columns" if last_column > MAX_COLUMNS
        (1..last_row).map do |row|
          (1..last_column).map { |column| xlsx_cell(sheet, row, column, formulas) }
        end
      end
    rescue SafeXlsx::ValidatedCopy::Invalid => error
      raise Invalid, "The workbook couldn't be read safely: #{error.message}"
    rescue Zip::Error, Nokogiri::XML::SyntaxError
      raise Invalid, "The workbook is damaged. Export the register again"
    end

    # Formula results are never read: a formula cell is only located, so it
    # can be refused (or, on a QuickBooks Total row, left out of the tie-out).
    def without_formula_caches(xml)
      doc = Nokogiri::XML(xml, nil, nil, XML_PARSE_OPTIONS)
      doc.xpath(FORMULA_CELLS).each { |cell| cell.xpath("*[local-name()='v']").each(&:remove) }
      doc.to_xml
    end

    def formula_cells(copy, info)
      xml = Zip::File.open(copy.path) { |zip| zip.read(info.part) }
      Nokogiri::XML(xml, nil, nil, XML_PARSE_OPTIONS).xpath(FORMULA_CELLS).each_with_object(Set.new) do |cell, cells|
        match = /\A([A-Z]+)(\d+)\z/i.match(cell["r"].to_s.strip)
        # A formula Cornerstone can't place could sit in any column; refuse it.
        raise Invalid, "The workbook has a formula cell without a cell reference. Paste values only and upload again" unless match

        column = match[1].upcase.each_char.reduce(0) { |sum, char| (sum * 26) + (char.ord - "A".ord + 1) }
        cells << [ match[2].to_i, column ]
      end
    end

    def xlsx_cell(sheet, row, column, formulas)
      return Formula.new(ref: "#{column_letters(column)}#{row}") if formulas.include?([ row, column ])

      case sheet.celltype(row, column)
      when nil then nil
      when :float, :percentage then Num.new(raw: sheet.excelx_value(row, column).to_s.strip, formatted: sheet.formatted_value(row, column).to_s.strip.presence)
      when :date then sheet.cell(row, column)
      when :datetime
        value = sheet.cell(row, column)
        midnight = value.respond_to?(:to_date) && [ value.hour, value.min, value.sec ].all?(&:zero?)
        midnight ? value.to_date : Odd.new(text: value.to_s)
      when :string
        text = sheet.cell(row, column).to_s
        raise Invalid, "Cell #{column_letters(column)}#{row} is longer than #{MAX_CELL_TEXT} characters" if text.length > MAX_CELL_TEXT

        text.strip.empty? ? nil : text
      else Odd.new(text: sheet.cell(row, column).to_s)
      end
    end

    def column_letters(column)
      letters = +""
      while column.positive?
        column, remainder = (column - 1).divmod(26)
        letters.prepend((remainder + "A".ord).chr)
      end
      letters
    end

    def detect_format(grid)
      grid.first(MAX_HEADER_SCAN).each_with_index do |cells, index|
        labels = cells.map { |cell| cell.is_a?(String) ? cell.squish : nil }
        lower = labels.map { |label| label&.downcase }
        return [ index, CORNERSTONE ] if lower.include?("employee_name") && lower.include?("pay_date")
        return [ index, QUICKBOOKS ] if labels.include?("Gross pay - total") && labels.include?("Name")
      end
      raise Invalid, "This file isn't a Cornerstone Register CSV or a QuickBooks Payroll Register. Download the Register CSV " \
        "template, or export the Payroll Details report from QuickBooks, and upload that file"
    end

    def headers_for(cells, row_number)
      cells.each_with_index.map do |cell, index|
        raise Invalid, "Heading cell #{column_letters(index + 1)}#{row_number} has a formula. Paste values only and upload again" if cell.is_a?(Formula)

        cell.is_a?(String) ? cell.squish : nil
      end
    end

    # ---- Cornerstone Register CSV -------------------------------------------

    def parse_cornerstone(grid, header_index)
      headers = headers_for(grid.fetch(header_index), header_index + 1).map { |header| header&.downcase }
      duplicates = headers.compact.tally.select { |_header, count| count > 1 }.keys
      raise Invalid, "Columns appear more than once: #{duplicates.map { |header| echo(header) }.join(', ')}" if duplicates.any?

      missing = RegisterTemplate::REQUIRED_COLUMNS - headers
      raise Invalid, "The register is missing column(s): #{missing.join(', ')}. Start from the Register CSV template" if missing.any?

      ignored = headers.compact - RegisterTemplate::COLUMNS
      @warnings << "Ignored columns that aren’t in the template: #{ignored.first(10).map { |header| echo(header) }.join(', ')}" if ignored.any?
      index = headers.each_with_index.filter_map { |header, position| [ header, position ] if header }.to_h
      present = Amounts::FIELDS & headers
      entries = grid.drop(header_index + 1).each_with_index.filter_map do |cells, offset|
        next if blank_row?(cells)

        row_number = header_index + offset + 2
        next if formula_row?(cells, row_number)

        get = ->(column) { index.key?(column) ? cells[index.fetch(column)] : nil }
        dates = %w[start_date end_date pay_date].map { |column| required_value(row_number, column) { date(get.call(column), "Row #{row_number} #{column}") } }
        name = required_value(row_number, "employee_name") { text(get.call("employee_name"), "Row #{row_number} employee_name", MAX_NAME) }
        amounts = present.to_h { |field| [ field, cell_value { money(get.call(field), "Row #{row_number} #{field}") } ] }
        breakdowns = Amounts::BREAKDOWNS.to_h { |field| [ field, cell_value { breakdown(get.call(field), "Row #{row_number} #{field}") } ] }
        register = Amounts::REGISTER_FIELDS.to_h { |field| [ field, cell_value { money(get.call("register_#{field}"), "Row #{row_number} register_#{field}") } ] }.compact
        row = Row.new(row_number: row_number, source_name: name,
          ssn_last4: cell_value { ssn(get.call("ssn_last4"), "Row #{row_number} ssn_last4") },
          payment_reference: cell_value { text(get.call("provider_payment_reference"), "Row #{row_number} provider_payment_reference", MAX_PAYMENT_REFERENCE, preserve_format: true) },
          amounts: amounts, breakdowns: breakdowns.compact)
        reference = cell_value { text(get.call("source_reference"), "Row #{row_number} source_reference", MAX_REFERENCE) }
        { dates: dates, row: row, reference: reference, register: register }
      end
      [ group_periods(entries), present, headers.include?("ssn_last4"), nil ]
    end

    # Rows of one pay period must agree on its reference and register totals.
    def group_periods(entries)
      entries.reject { |entry| entry[:dates].any?(&:nil?) }.group_by { |entry| entry[:dates] }
        .sort_by { |(start_date, end_date, pay_date), _rows| [ pay_date, start_date, end_date ] }
        .map do |(start_date, end_date, pay_date), rows|
          label = "Pay date #{pay_date.iso8601}"
          problem("#{label}: the period starts after it ends or ends after the pay date") unless start_date <= end_date && end_date <= pay_date
          references = rows.filter_map { |entry| entry[:reference] }.uniq
          problem("#{label}: rows give different source_reference values; use one per pay period") if references.size > 1
          register = {}
          rows.each do |entry|
            entry[:register].each do |field, value|
              next unless value.is_a?(String)

              if register.key?(field) && register[field] != value
                problem("#{label}: rows give different register_#{field} values (#{register[field]} and #{value}); repeat the same total or leave it blank")
              end
              register[field] ||= value
            end
          end
          Period.new(start_date: start_date, end_date: end_date, pay_date: pay_date, source_reference: references.first,
            register_totals: register, rows: rows.map { |entry| entry[:row] })
        end
    end

    # ---- QuickBooks Payroll Register (Payroll Details) ---------------------

    def parse_quickbooks(grid, header_index)
      headers = headers_for(grid.fetch(header_index), header_index + 1)
      duplicates = headers.compact.tally.select { |_header, count| count > 1 }.keys
      raise Invalid, "Columns appear more than once: #{duplicates.first(10).map { |header| echo(header) }.join(', ')}" if duplicates.any?

      missing = QB_REQUIRED - headers
      raise Invalid, "The QuickBooks register is missing column(s): #{missing.join(', ')}. Export the Payroll Details report again" if missing.any?

      index = headers.each_with_index.filter_map { |header, position| [ header, position ] if header }.to_h
      mapped = QB_FIELDS.filter_map { |field, (columns, _negative)| field if columns.any? { |column| index.key?(column) } }
      # A column named exactly like a Cornerstone field (added after export) is read as that field.
      extra = (Amounts::FIELDS - mapped).select { |field| index.key?(field) }
      ssn_column = QB_SSN_COLUMNS.find { |column| index.key?(column) }
      check_column = QB_CHECK_COLUMNS.find { |column| index.key?(column) }
      known_columns = QB_FIELDS.values.flat_map(&:first)
      other_taxes = headers.compact.filter_map do |header|
        prefix = QB_TAX_PREFIXES.keys.find { |candidate| header.start_with?(candidate) }
        [ header, QB_TAX_PREFIXES.fetch(prefix) ] if prefix && header != "#{prefix}total" && !known_columns.include?(header)
      end
      amount_columns = headers.compact.select { |header| header.start_with?(*QB_BREAKDOWNS.values.map(&:first), *QB_TAX_PREFIXES.keys) } + [ "Net pay" ]
      numeric_columns = quickbooks_numeric_columns(headers, index, mapped, extra, other_taxes)
      entries = []
      total = nil
      grid.drop(header_index + 1).each_with_index do |cells, offset|
        next if blank_row?(cells)

        row_number = header_index + offset + 2
        get = ->(column) { index.key?(column) ? cells[index.fetch(column)] : nil }
        paid = get.call("Pay date") || amount_columns.any? { |column| get.call(column) }
        if total
          # Paychecks after the Total row would be silently left out of it.
          problem("Row #{row_number} comes after the Total row. Export one register with a single Total row and upload it again") if paid
          next
        end
        name_cell = get.call("Name")
        if name_cell.is_a?(Formula)
          problem("Row #{row_number} Name has a formula (cell #{name_cell.ref}). Paste values only and upload again")
          next
        end
        name = cell_value { text(name_cell, "Row #{row_number} Name", MAX_NAME) }
        next if name == :invalid
        if name.nil?
          problem("Row #{row_number} has a pay date or amounts but no employee name") if paid
          next
        end
        next if name.casecmp?("Historical Checks")
        # Summary/subtotal rows carry no Pay date or Time period; dated employee
        # rows whose name starts with "Total" (e.g. "Total, Ana") must be read.
        has_dates = get.call("Pay date").present? || get.call("Time period").present?
        if name.casecmp?("Total") && !has_dates
          total = quickbooks_total(get, numeric_columns, mapped + extra, row_number)
          next
        end
        next if name.match?(/\ATotal\b/i) && !has_dates
        next if formula_row?(cells, row_number)

        pay_date = required_value(row_number, "Pay date") { date(get.call("Pay date"), "Row #{row_number} Pay date") }
        period = required_value(row_number, "Time period") { time_period(get.call("Time period"), "Row #{row_number} Time period") }
        if period && (period.last - period.first).to_i > MAX_PERIOD_DAYS
          problem("Row #{row_number} covers #{period.first.iso8601} to #{period.last.iso8601}, more than #{MAX_PERIOD_DAYS} days: that’s a QuickBooks " \
            "year-to-date or opening summary, not a pay period. Remove it and import each pay period instead")
          period = nil
        end
        column_amounts = numeric_columns.to_h do |spec|
          [ spec[:column], cell_value { money(get.call(spec[:column]), "Row #{row_number} #{spec[:column]}", negate: spec[:negate], quickbooks: spec[:quickbooks]) } ]
        end
        amounts = mapped.to_h { |field| [ field, quickbooks_field_from_columns(field, column_amounts) ] }
        extra.each { |field| amounts[field] = column_amounts[field] }
        other_taxes.each do |column, _negative|
          value = column_amounts[column]
          next if value.nil? || value == :invalid || BigDecimal(value).zero?

          @warnings << "QuickBooks column “#{echo(column)}” isn’t a Guam payroll field and wasn’t imported; net pay won’t balance on those paychecks until it’s reviewed"
        end
        breakdowns = QB_BREAKDOWNS.to_h { |field, (prefix, total_column, _negative)| [ field, cell_value { quickbooks_breakdown(headers, column_amounts, prefix, total_column, row_number) } ] }
        row = Row.new(row_number: row_number, source_name: name,
          ssn_last4: ssn_column && cell_value { ssn(get.call(ssn_column), "Row #{row_number} #{ssn_column}") },
          payment_reference: check_column && cell_value { text(get.call(check_column), "Row #{row_number} #{check_column}", MAX_PAYMENT_REFERENCE, preserve_format: true) },
          amounts: amounts, breakdowns: breakdowns.compact, column_amounts: column_amounts)
        dates = period && pay_date ? [ period.first, period.last, pay_date ] : [ nil ]
        entries << { dates: dates, row: row, reference: nil, register: {} }
      end
      present = (mapped + extra).uniq
      [ group_periods(entries), Amounts::FIELDS & present, ssn_column.present?, total ]
    end

    # Every numeric source column present in a QuickBooks export, kept
    # individually so each column ties out before any multi-column field sums.
    def quickbooks_numeric_columns(headers, index, mapped, extra, other_taxes)
      seen = Set.new
      specs = []
      mapped.each do |field|
        columns, negative = QB_FIELDS.fetch(field)
        columns.each do |column|
          next unless index.key?(column) && seen.add?(column)

          specs << { column: column, field: field, negate: negative, quickbooks: true }
        end
      end
      extra.each do |field|
        next unless index.key?(field) && seen.add?(field)

        specs << { column: field, field: field, negate: false, quickbooks: false }
      end
      QB_BREAKDOWNS.each_value do |prefix, total_column, negative|
        headers.compact.each do |header|
          next unless header.start_with?(prefix) && header != total_column && seen.add?(header)

          specs << { column: header, field: nil, negate: negative, quickbooks: true }
        end
      end
      QB_TAX_PREFIXES.each do |prefix, negative|
        column = "#{prefix}total"
        next unless index.key?(column) && seen.add?(column)

        specs << { column: column, field: nil, negate: negative, quickbooks: true }
      end
      other_taxes.each do |column, negative|
        next unless seen.add?(column)

        specs << { column: column, field: nil, negate: negative, quickbooks: true }
      end
      specs
    end

    def quickbooks_field_from_columns(field, column_amounts)
      columns, = QB_FIELDS.fetch(field)
      values = columns.to_h { |column| [ column, column_amounts[column] ] }
      return :invalid if values.values.include?(:invalid)

      base = QB_BASE_COLUMNS[field]
      return nil if base ? values.values_at(*base).none? : values.values.none?

      money_string(values.values.compact.sum(BigDecimal("0")) { |value| BigDecimal(value) })
    end

    def quickbooks_breakdown(headers, column_amounts, prefix, total_column, row_number)
      lines = headers.filter_map do |header|
        next unless header&.start_with?(prefix) && header != total_column

        amount = column_amounts[header]
        next if amount.nil? || amount == :invalid || BigDecimal(amount).zero?

        { "label" => label(header.delete_prefix(prefix), "Row #{row_number} #{header}"), "amount" => amount }
      end
      raise CellError, "Row #{row_number}: more than #{MAX_BREAKDOWN_LINES} #{prefix.strip.delete_suffix(' -')} columns" if lines.size > MAX_BREAKDOWN_LINES

      lines.empty? ? nil : lines
    end

    # Each numeric source column's Total row value: a plain number, or why it
    # can't be checked (a formula, or blank).
    def quickbooks_total(get, numeric_columns, fields, row_number)
      columns = numeric_columns.map do |spec|
        cell = get.call(spec[:column])
        stated = if cell.is_a?(Formula)
          :formula
        else
          value = cell_value { money(cell, "Row #{row_number} #{spec[:column]}", negate: spec[:negate], quickbooks: spec[:quickbooks]) }
          value.nil? ? :blank_total : value
        end
        spec.merge(stated: stated)
      end
      { fields: fields.uniq, columns: columns }
    end

    # Every plain-number column of the Total row must equal the sum of all its
    # paycheck rows to the cent, column by column, before any field combines
    # multiple columns into draft register totals.
    def total_row_tieout(periods, total)
      return Tieout.new(source: "none", checked: [], unchecked: [], register_totals: {}) unless total

      rows = periods.flat_map(&:rows)
      checked = []
      unchecked = []
      differences = []
      columns_by_field = total.fetch(:columns).group_by { |spec| spec[:field] }
      column_results = {}

      total.fetch(:columns).each do |spec|
        column = spec[:column]
        stated = spec[:stated]
        sum = sum_of_column(rows, column)
        if stated.is_a?(Symbol) || sum.nil?
          column_results[column] = stated.is_a?(Symbol) ? stated : :blank_paychecks
        elsif BigDecimal(stated) == sum
          column_results[column] = stated
        else
          column_results[column] = :mismatch
          label = if spec[:field] && columns_by_field[spec[:field]].one?
            "#{spec[:field].humanize}: Total row"
          else
            "#{echo(column)}: Total row"
          end
          differences << difference_text(label, stated, sum)
        end
      end
      refuse_differences!("The register’s Total row doesn’t match its paycheck rows", differences)

      verified_totals = {}
      total.fetch(:fields).each do |field|
        specs = Array(columns_by_field[field])
        results = specs.map { |spec| column_results[spec[:column]] }
        if results.any? && results.all? { |value| value.is_a?(String) }
          checked << { "pay_date" => nil, "field" => field }
          verified_totals[field] = money_string(results.sum(BigDecimal("0")) { |value| BigDecimal(value) })
        else
          reason = results.find { |value| value == :formula } ||
            results.find { |value| value == :blank_total } ||
            results.find { |value| value.is_a?(Symbol) } || :blank_paychecks
          unchecked << { "pay_date" => nil, "field" => field, "reason" => reason.to_s }
        end
      end
      Array(columns_by_field[nil]).each do |spec|
        result = column_results[spec[:column]]
        next if result.is_a?(String)

        unchecked << { "pay_date" => nil, "field" => echo(spec[:column]), "reason" => result.to_s }
      end

      verified = checked.map { |entry| entry["field"] }
      register = if periods.one?
        REGISTER_PARTS.filter_map do |field, parts|
          next unless (parts - verified).empty?

          [ field, money_string(parts.sum(BigDecimal("0")) { |part| BigDecimal(verified_totals.fetch(part)) }) ]
        end.to_h
      else
        {}
      end
      Tieout.new(source: "total_row", checked: checked, unchecked: unchecked, register_totals: register)
    end

    # Every template register_* total must equal its pay period's paycheck
    # rows to the cent wherever those rows give every amount it adds up.
    def register_column_tieout(periods)
      checked = []
      unchecked = []
      differences = []
      periods.each do |period|
        pay_date = period.pay_date.iso8601
        period.register_totals.each do |field, value|
          sum = sum_of(period.rows, REGISTER_PARTS.fetch(field))
          if sum.nil?
            unchecked << { "pay_date" => pay_date, "field" => field, "reason" => "blank_paychecks" }
          elsif BigDecimal(value) == sum
            checked << { "pay_date" => pay_date, "field" => field }
          else
            differences << difference_text("Pay date #{pay_date}: register_#{field}", value, sum)
          end
        end
      end
      refuse_differences!("The register totals don’t match their paycheck rows", differences)
      source = periods.any? { |period| period.register_totals.any? } ? "register_columns" : "none"
      Tieout.new(source: source, checked: checked, unchecked: unchecked, register_totals: {})
    end

    # The total of these fields over every row, or nil when any row lacks one.
    def sum_of(rows, fields)
      values = rows.flat_map { |row| fields.map { |field| row.amounts[field] } }
      return nil if values.empty? || values.any? { |value| !value.is_a?(String) }

      values.sum(BigDecimal("0")) { |value| BigDecimal(value) }
    end

    def sum_of_column(rows, column)
      values = rows.map { |row| row.column_amounts[column] }
      return nil if values.empty? || values.any? { |value| !value.is_a?(String) }

      values.sum(BigDecimal("0")) { |value| BigDecimal(value) }
    end

    def difference_text(label, stated, sum)
      difference = BigDecimal(stated) - sum
      "#{label} #{stated}, paycheck rows #{money_string(sum)} (difference #{difference.negative? ? '-' : '+'}#{money_string(difference.abs)})"
    end

    def refuse_differences!(message, differences)
      return if differences.empty?

      raise Invalid.new("#{message}. Correct the register and upload it again; history is never recorded from a register " \
        "that doesn’t tie to the cent", differences.first(MAX_PROBLEMS))
    end

    # ---- Cells ---------------------------------------------------------------

    # A paycheck row may hold no formula in any cell, read or not.
    def formula_row?(cells, row_number)
      formulas = cells.grep(Formula)
      formulas.each { |cell| problem("Row #{row_number} has a formula in cell #{cell.ref}. Paste values only and upload again") }
      formulas.any?
    end

    def blank_row?(cells)
      cells.all? { |cell| cell.nil? || (cell.is_a?(String) && cell.strip.empty?) }
    end

    # A cell's value, or :invalid after recording why it can't be read.
    def cell_value
      yield
    rescue CellError => error
      problem(error.message)
      :invalid
    end

    # A value the row can't do without: blank or unreadable is a problem,
    # and nil leaves the row out of its pay period.
    def required_value(row_number, column)
      value = cell_value { yield }
      problem("Row #{row_number}: #{column} is blank") if value.nil?
      value == :invalid ? nil : value
    end

    def problem(message)
      @problem_count += 1
      @problems << message if @problems.size < MAX_PROBLEMS
    end

    def refuse_problems!
      return if @problem_count.zero?

      extra = @problem_count - @problems.size
      message = "#{@problem_count} #{@problem_count == 1 ? 'problem' : 'problems'} in the register file. Fix #{@problem_count == 1 ? 'it' : 'them'} and upload the file again"
      raise Invalid.new(message, extra.positive? ? @problems + [ "…and #{extra} more" ] : @problems)
    end

    def formula_text?(text)
      text.match?(/\A[=+@]/) || (text.start_with?("-") && !text.match?(/\A-\$?[\d.,]+\z/))
    end

    def cell_error!(message)
      raise CellError, message
    end

    # A nonnegative amount with at most two decimals, as a "1234.50" string,
    # or nil for a blank cell. QuickBooks shows withheld amounts as negative
    # (negate: true reads them as positive) and a dash for zero.
    def money(cell, context, negate: false, quickbooks: false)
      value = case cell
      when nil then return nil
      when Formula then cell_error!("#{context} has a formula (cell #{cell.ref}). Paste values only and upload again")
      when Num
        begin
          BigDecimal(cell.raw).mult(1, 15)
        rescue ArgumentError, TypeError
          cell_error!("#{context} isn't an amount")
        end
      when String
        string = cell.strip
        return nil if string.empty?
        return money_string(BigDecimal("0")) if quickbooks && string == "-"
        cell_error!("#{context} looks like a formula. Enter a plain amount like 1234.56") if formula_text?(string)

        negative = false
        if quickbooks && string.start_with?("(") && string.end_with?(")")
          negative = true
          string = string[1..-2]
        end
        if string.start_with?("-")
          negative = true
          string = string.delete_prefix("-")
        end
        string = string.delete_prefix("$")
        cell_error!("#{context} isn't an amount like 1234.56 (#{echo(cell)})") unless string.match?(MONEY_TEXT)

        BigDecimal(string.delete(",")) * (negative ? -1 : 1)
      else cell_error!("#{context} isn't an amount")
      end
      value = -value if negate
      value = BigDecimal("0") if value.zero?
      cell_error!("#{context} has more than two decimal places") unless value == value.round(2)
      if value.negative?
        cell_error!(negate ? "#{context} should be a withheld (negative) amount in the QuickBooks export" : "#{context} is negative; enter amounts as positive numbers")
      end
      cell_error!("#{context} is too large") if value > MAX_MONEY
      money_string(value)
    end

    def money_string(value)
      RegisterConfirmation.money_string(value)
    end

    def date(cell, context)
      value = case cell
      when nil then return nil
      when Date then cell
      when Formula then cell_error!("#{context} has a formula (cell #{cell.ref}). Paste values only and upload again")
      when String
        string = cell.strip
        cell_error!("#{context} looks like a formula. Enter a date like 2026-01-15") if formula_text?(string)
        parse_date(string) || cell_error!("#{context} isn't a date like 2026-01-15 or 01/15/2026 (#{echo(cell)})")
      else cell_error!("#{context} isn't a date. Format the column as dates or type dates like 2026-01-15")
      end
      cell_error!("#{context} must be between 2000 and 2200") unless PriorProviderHistoryDraft::TAX_YEARS.cover?(value.year)
      value
    end

    def parse_date(string)
      if (match = string.match(/\A(\d{4})-(\d{2})-(\d{2})\z/))
        Date.new(match[1].to_i, match[2].to_i, match[3].to_i)
      elsif (match = string.match(%r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}))
        Date.new(match[3].to_i, match[1].to_i, match[2].to_i)
      end
    rescue Date::Error
      nil
    end

    def time_period(cell, context)
      return nil if cell.nil?
      cell_error!("#{context} has a formula (cell #{cell.ref}). Paste values only and upload again") if cell.is_a?(Formula)
      cell_error!("#{context} isn't a date range like 01/01/2026 - 01/15/2026") unless cell.is_a?(String)
      cell_error!("#{context} looks like a formula. Enter a date range like 01/01/2026 - 01/15/2026") if formula_text?(cell.strip)
      match = cell.match(DATE_RANGE)
      cell_error!("#{context} isn't a date range like 01/01/2026 - 01/15/2026 (#{echo(cell)})") unless match

      [ date(match[1], context), date(match[2], context) ]
    end

    def text(cell, context, max, preserve_format: false)
      value = case cell
      when nil then return nil
      when Formula then cell_error!("#{context} has a formula (cell #{cell.ref}). Paste values only and upload again")
      when Date then cell.iso8601
      when Num then preserve_format && cell.formatted ? cell.formatted : cell.raw
      when Odd then cell.text
      else cell.to_s
      end
      value = value.gsub(/[\u0000-\u001F\u007F]/, " ").squish
      return nil if value.empty?

      cell_error!("#{context} is longer than #{max} characters") if value.length > max
      value
    end

    def ssn(cell, context)
      value = text(cell, context, 20, preserve_format: true)
      return nil unless value

      digits = value.match?(/\A[Xx*#\-\s\d]+\z/) ? value.delete("^0-9") : ""
      # The value is never echoed: it may be a full SSN.
      cell_error!("#{context} must be the last four digits of the SSN (keep any leading zero)") unless digits.length == 4
      digits
    end

    def label(value, context)
      text = value.to_s.gsub(/[\u0000-\u001F\u007F]/, " ").squish
      cell_error!("#{context}: every breakdown line needs a label") if text.empty?
      cell_error!("#{context}: a breakdown label is longer than #{MAX_LABEL} characters") if text.length > MAX_LABEL

      self.class.neutralize(text)
    end

    # "Regular: 1500.00; Overtime: 250.00", or nil for a blank cell.
    def breakdown(cell, context)
      value = text(cell, context, MAX_CELL_TEXT)
      return nil unless value

      entries = value.split(";").map(&:strip).reject(&:empty?)
      cell_error!("#{context} has more than #{MAX_BREAKDOWN_LINES} lines") if entries.size > MAX_BREAKDOWN_LINES

      entries.map do |entry|
        name, separator, amount = entry.rpartition(":")
        cell_error!("#{context}: write each line as “Label: 12.34” and separate lines with “;”") if separator.empty?
        line_amount = money(amount, "#{context} (#{echo(name)})")
        cell_error!("#{context}: “#{echo(name)}” has no amount") if line_amount.nil?

        { "label" => label(name, context), "amount" => line_amount }
      end
    end

    def echo(value)
      text = value.to_s.gsub(/[\u0000-\u001F\u007F]/, " ").squish
      text = "#{text.first(MAX_ECHO)}…" if text.length > MAX_ECHO
      self.class.neutralize(text)
    end
  end
end
