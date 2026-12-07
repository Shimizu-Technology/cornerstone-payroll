# frozen_string_literal: true

require "csv"
require "zip"

# Synthetic register files for the p3.04 (#871) importer specs.
module RegisterFileHelpers
  QUICKBOOKS_HEADERS = [
    "Name", "Pay date", "Time period", "Gross pay - Regular", "Gross pay - total",
    "Pretax deductions - total", "Employee taxes - FIT", "Employee taxes - SS", "Employee taxes - Med",
    "Employee Aftertax deductions - total", "Net pay", "Employer taxes - SS", "Employer taxes - Med", "Company contributions - total"
  ].freeze

  # One Cornerstone template row with every amount explicit (2,000 gross).
  def template_row(name:, ssn:, pay_date: "2027-01-15", start_date: "2027-01-01", end_date: "2027-01-14", overrides: {})
    values = PriorProviderHistory::Amounts::FIELDS.index_with { "0.00" }.merge(
      "gross_pay" => "2000.00", "federal_income_tax" => "200.00", "social_security_tax" => "124.00", "medicare_tax" => "29.00",
      "net_pay" => "1647.00", "employer_social_security_tax" => "124.00", "employer_medicare_tax" => "29.00",
      "fit_taxable_wages" => "2000.00", "social_security_taxable_wages" => "2000.00", "medicare_taxable_wages" => "2000.00"
    )
    values.merge(
      "start_date" => start_date, "end_date" => end_date, "pay_date" => pay_date, "source_reference" => "",
      "employee_name" => name, "ssn_last4" => ssn, "provider_payment_reference" => ""
    ).merge(overrides)
  end

  def template_csv(rows, columns: PriorProviderHistory::RegisterTemplate::COLUMNS)
    CSV.generate do |csv|
      csv << columns
      rows.each { |row| csv << columns.map { |column| row[column] } }
    end
  end

  # A QuickBooks Payroll Details export: title rows, the header, paycheck rows
  # (withheld amounts negative) and a Total row.
  def quickbooks_rows(employees, pay_date: "01/15/2027", period: "01/01/2027 - 01/14/2027", total: :match)
    rows = employees.map do |name|
      [ name, pay_date, period, "2000.00", "2000.00", "0.00", "-200.00", "-124.00", "-29.00", "0.00", "1647.00", "124.00", "29.00", "0.00" ]
    end
    count = employees.size
    gross = 2000 * count
    totals = [ "Total", "", "", gross, gross, 0, -200 * count, -124 * count, -29 * count, 0, 1647 * count, 124 * count, 29 * count, 0 ].map(&:to_s)
    totals[10] = (1647 * count - 0.01).round(2).to_s if total == :off_by_a_cent
    [ [ "Synthetic Employer Co." ], [ "Payroll Details" ], [ "January 2027" ], QUICKBOOKS_HEADERS ] + rows + (total ? [ totals ] : [])
  end

  def quickbooks_csv(employees, **options)
    rows_csv(quickbooks_rows(employees, **options))
  end

  def rows_csv(rows)
    CSV.generate { |csv| rows.each { |row| csv << row } }
  end

  # The same export as an .xlsx workbook (numbers as numbers).
  def quickbooks_xlsx(employees, formula_cell: nil, **options)
    formulas = formula_cell ? { [ 4, formula_cell ] => "=SUM(D5:D6)" } : {}
    rows_xlsx(quickbooks_rows(employees, **options), formulas: formulas)
  end

  # formulas: { [row index, column index] => "=..." } written as formula cells.
  def rows_xlsx(rows, formulas: {})
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "Payroll Details") do |sheet|
      width = [ rows.map(&:size).max.to_i, *formulas.keys.map { |(_row, column)| column + 1 } ].max
      rows.each_with_index do |row, index|
        values = Array.new(width) { |column| row[column] }
        values = values.map { |value| value.is_a?(String) && value.match?(/\A-?\d+(\.\d+)?\z/) && index > 3 ? BigDecimal(value).to_f : value }
        formulas.each { |(row_index, column), formula| values[column] = formula if row_index == index }
        sheet.add_row(values, escape_formulas: false)
      end
    end
    package.to_stream.read
  end

  def register_tempfile(content, extension)
    file = Tempfile.new([ "synthetic-register", extension ])
    file.binmode
    file.write(content)
    file.flush
    (@register_tempfiles ||= []) << file
    file
  end

  def register_upload(content, extension, content_type = extension == ".csv" ? "text/csv" : "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    Rack::Test::UploadedFile.new(register_tempfile(content, extension).path, content_type, original_filename: "synthetic-register#{extension}")
  end

  def parse_register(content, extension, filename: "synthetic-register#{extension}")
    file = register_tempfile(content, extension)
    PriorProviderHistory::RegisterFileParser.new(path: file.path, filename: filename).call
  end

  # An .xlsx whose one worksheet inflates far past the workbook limits.
  def zip_bomb_xlsx
    buffer = Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry("[Content_Types].xml")
      zip.write(%(<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>))
      zip.put_next_entry("xl/worksheets/sheet1.xml")
      chunk = " " * 1.megabyte
      30.times { zip.write(chunk) }
    end
    buffer.string
  end
end

RSpec.configure do |config|
  config.include RegisterFileHelpers
  config.after do
    @register_tempfiles&.each(&:close!)
  end
end
