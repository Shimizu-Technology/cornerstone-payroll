# frozen_string_literal: true

module PortalUploadFixtures
  def portal_upload(name, bytes, mime = "application/octet-stream")
    file = Tempfile.new([ "portal-safety", File.extname(name) ])
    file.binmode
    file.write(bytes)
    file.rewind
    @portal_tempfiles ||= []
    @portal_tempfiles << file
    Rack::Test::UploadedFile.new(file.path, mime, original_filename: name)
  end

  # The client portal takes only this period's hours template, so portal specs
  # send their CSV rows inside a workbook with matching START HERE metadata.
  def portal_hours_workbook(csv_text, company:, start_date:, end_date:, pay_date: nil, start_sheet: true)
    template = PayrollIntake::UniversalWorkbook::Template
    package = Axlsx::Package.new
    if start_sheet
      package.workbook.add_worksheet(name: template::START_SHEET) do |sheet|
        [ [ "Schema version", template::SCHEMA_VERSION ], [ "Company ID", company.id ], [ "Company", company.name ],
          [ "Pay period start", start_date.to_date ], [ "Pay period end", end_date.to_date ], [ "Pay date", pay_date&.to_date || "" ] ]
          .each { |row| sheet.add_row(row) }
      end
    end
    package.workbook.add_worksheet(name: template::PAYROLL_SHEET) do |sheet|
      CSV.parse(csv_text).each { |row| sheet.add_row(row.map { |cell| cell.to_s.match?(/\A\d+(\.\d+)?\z/) ? BigDecimal(cell).then { |n| n.frac.zero? ? n.to_i : n.to_f } : cell }) }
    end
    package.to_stream.read
  end

  def portal_hours_upload(csv_text, period:, name: "hours.xlsx")
    bytes = portal_hours_workbook(csv_text, company: period.company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    portal_upload(name, bytes, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
  end

  def office_zip(extension: "xlsx", extra: {})
    main = extension == "docx" ? "word/document.xml" : "xl/workbook.xml"
    type = extension == "docx" ? "wordprocessingml.document" : "spreadsheetml.sheet"
    entries = {
      "[Content_Types].xml" => %(<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Override PartName="/#{main}" ContentType="application/vnd.openxmlformats-officedocument.#{type}.main+xml"/></Types>),
      "_rels/.rels" => "<Relationships/>",
      main => extension == "docx" ? '<document xmlns="http://schemas.openxmlformats.org/wordprocessingml/2006/main"/>' : '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>'
    }.merge(extra)
    Zip::OutputStream.write_buffer do |zip|
      entries.each do |name, bytes|
        zip.put_next_entry(name)
        zip.write(bytes)
      end
    end.string
  end
end

RSpec.configure do |config|
  config.include PortalUploadFixtures
  config.after do
    @portal_tempfiles&.each(&:close!)
  end
end
