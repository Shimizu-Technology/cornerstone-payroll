# frozen_string_literal: true

require "csv"
require "roo"
require "zip"

# Daily Task Board spreadsheet import (#977): a dry-run preview and an
# execute step over the same parsing and checks, for one ChST board date,
# run inside the organization's Tax staff scope.
#
# File rules (Refused otherwise):
# - CSV: UTF-8 text with no NUL bytes (a byte order mark is ignored), at
#   most MAX_CSV_BYTES. XLSX: recognized by its zip signature, at most
#   MAX_XLSX_BYTES, its parts at most MAX_XLSX_UNPACKED_BYTES unpacked in at
#   most MAX_XLSX_ENTRIES entries, and no macro or ActiveX parts. Only the
#   first sheet is read. Nothing is ever evaluated: a formula cell is refused
#   for its row (paste values instead), never computed.
# - A header row with a title column (title, task or client), at most
#   MAX_ROWS task rows. Other known columns: description (comments, notes),
#   priority, status, due_on (due_date), assigned_to_id, tax_client_id,
#   practice_service_type_id, tax_return_id. Unknown columns are listed and
#   ignored.
#
# Each row is validated as a PracticeDailyTask of this organization: the
# optional client, service type and return IDs must be this organization's
# (a return must be the client's) and an assignee must hold a Tax grant.
# Execute imports nothing while any row fails unless skip_invalid_rows is set.
class PracticeDailyTaskImport
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  MAX_CSV_BYTES = 1.megabyte
  MAX_XLSX_BYTES = 2.megabytes
  MAX_XLSX_UNPACKED_BYTES = 20.megabytes
  MAX_XLSX_ENTRIES = 200
  MAX_ROWS = 500
  ZIP_SIGNATURE = "PK\x03\x04".b
  MACRO_PART = %r{(vbaProject|activeX|\.bin\z)}i
  RELATIONSHIP_NS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  HEADER_ALIASES = {
    "title" => %w[title task client client_name],
    "description" => %w[description comments comment notes note],
    "priority" => %w[priority],
    "status" => %w[status],
    "due_on" => %w[due_on due_date due],
    "assigned_to_id" => %w[assigned_to_id assignee_id],
    "tax_client_id" => %w[tax_client_id],
    "practice_service_type_id" => %w[practice_service_type_id service_type_id],
    "tax_return_id" => %w[tax_return_id return_id]
  }.freeze
  ID_COLUMNS = %w[assigned_to_id tax_client_id practice_service_type_id tax_return_id].freeze
  # Spreadsheet wording for a status => its key ("1 - Not Started" works).
  STATUS_ALIASES = {
    "done" => "completed", "complete" => "completed", "completed_filed_with_drt" => "filed_with_drt",
    "completed_filed_with_irs" => "filed_with_irs", "ready_for_client_signature" => "ready_for_signature",
    "pending_information" => "pending_info", "ready_to_collate_prep_for_filing" => "ready_to_file",
    "reviewing" => "in_review", "review" => "in_review"
  }.freeze

  Row = Struct.new(:number, :task, :errors, keyword_init: true) do
    def valid?
      errors.empty?
    end
  end

  attr_reader :rows, :format, :ignored_columns

  def initialize(organization:, upload:, task_date:, user:)
    @organization = organization
    @upload = upload
    @task_date = task_date
    @user = user
    @rows = []
  end

  def preview
    parse!
    check!
  end

  # The file-level checks, which need no database. Raises Refused.
  def parse!
    refuse!("file_missing", "Attach a CSV or XLSX file as file") unless @upload.respond_to?(:read) && @upload.respond_to?(:size)
    head = @upload.read(4).to_s.b
    @upload.rewind if @upload.respond_to?(:rewind)
    @format = head == ZIP_SIGNATURE ? "xlsx" : "csv"
    @records = @format == "xlsx" ? parse_xlsx : parse_csv
    refuse!("file_no_rows", "The file has no task rows") if @records.empty?
    self
  end

  # Validates every parsed row as a task of this organization. Call it
  # inside the organization's Tax staff scope, after parse!.
  def check!
    raise ArgumentError, "Call parse! before check!" unless @records

    @rows = @records.map { |number, values, errors| build_row(number, values, errors) }
    self
  end

  def summary
    {
      format: format, task_date: @task_date, total_rows: rows.size, valid_rows: rows.count(&:valid?),
      invalid_rows: rows.count { |row| !row.valid? }, ignored_columns: ignored_columns,
      rows: rows.map do |row|
        { row_number: row.number, status: row.valid? ? "valid" : "invalid", title: row.task.title,
          task_status: row.task.status, priority: row.task.priority, errors: row.errors }
      end
    }
  end

  # Saves the passing rows after the date's existing tasks, in file order.
  # Returns the created tasks, or nil when rows fail and skip_invalid_rows
  # isn't set. Call it inside a transaction holding the organization's lock.
  def execute!(skip_invalid_rows: false)
    return nil if rows.any? { |row| !row.valid? } && !skip_invalid_rows

    last = PracticeDailyTask.for_organization(@organization).where(task_date: @task_date).maximum(:position) || -10
    rows.select(&:valid?).each_with_index.map do |row, index|
      row.task.position = [ last + ((index + 1) * 10), PracticeDailyTask::MAX_POSITION ].min
      row.task.save!
      row.task
    end
  end

  private

  def refuse!(code, message)
    raise Refused.new(code, message)
  end

  def parse_csv
    refuse!("file_too_large", "The CSV file is larger than #{MAX_CSV_BYTES / 1.megabyte} MB") if @upload.size > MAX_CSV_BYTES
    data = @upload.read(MAX_CSV_BYTES + 1).to_s
    refuse!("file_too_large", "The CSV file is larger than #{MAX_CSV_BYTES / 1.megabyte} MB") if data.bytesize > MAX_CSV_BYTES
    data = data.dup.force_encoding(Encoding::UTF_8).delete_prefix("﻿")
    refuse!("file_encoding_invalid", "The CSV file must be UTF-8 encoded text") unless data.valid_encoding? && !data.include?("\0")
    refuse!("file_empty", "The file is empty") if data.strip.empty?

    csv = CSV.new(data, skip_blanks: true)
    columns = map_headers(csv.shift)
    records = []
    while (values = csv.shift)
      next if values.all?(&:blank?)

      records << [ csv.lineno, row_values(columns, values), [] ]
      refuse!("file_too_many_rows", "The file has more than #{MAX_ROWS} task rows") if records.size > MAX_ROWS
    end
    records
  rescue CSV::MalformedCSVError => error
    line = error.message[/line (\d+)/, 1]
    refuse!("file_malformed", "The CSV file couldn't be read#{" near line #{line}" if line}")
  end

  def parse_xlsx
    refuse!("file_too_large", "The XLSX file is larger than #{MAX_XLSX_BYTES / 1.megabyte} MB") if @upload.size > MAX_XLSX_BYTES
    with_xlsx_path do |path|
      check_zip!(path)
      formula_rows = first_sheet_formula_rows(path)
      workbook = Roo::Excelx.new(path, file_warning: :ignore, no_hyperlinks: true)
      columns = nil
      records = []
      workbook.each_row_streaming(sheet: workbook.sheets.first, pad_cells: true, max_rows: MAX_ROWS + 2) do |cells|
        if columns.nil?
          columns = map_headers(cells.map { |cell| cell&.value })
          next
        end
        next if cells.all? { |cell| cell.nil? || cell.value.to_s.strip.empty? }

        number = cells.compact.first&.coordinate&.row || (records.size + 2)
        formula = formula_rows.include?(number) || cells.compact.any?(&:formula?)
        errors = formula ? [ "Formulas aren't imported; paste the values instead" ] : []
        records << [ number, row_values(columns, cells.map { |cell| cell_text(cell) }), errors ]
        refuse!("file_too_many_rows", "The file has more than #{MAX_ROWS} task rows") if records.size > MAX_ROWS
      end
      map_headers(nil) if columns.nil?
      records
    end
  rescue Zip::Error, ArgumentError, Nokogiri::XML::SyntaxError, TypeError
    refuse!("file_malformed", "The XLSX file couldn't be read")
  end

  # The upload's own file when it has one, else a private temporary copy.
  def with_xlsx_path
    return yield(@upload.path) if @upload.respond_to?(:path) && @upload.path.present? && File.file?(@upload.path)

    Tempfile.create([ "daily-task-import", ".xlsx" ], binmode: true) do |file|
      file.write(@upload.read(MAX_XLSX_BYTES + 1))
      file.flush
      yield file.path
    end
  end

  # Refuses a zip bomb or a workbook carrying macros before anything is
  # unpacked.
  def check_zip!(path)
    total = 0
    count = 0
    Zip::File.open(path) do |zip|
      zip.each do |entry|
        count += 1
        total += entry.size.to_i
        refuse!("file_macros_refused", "Workbooks with macros or ActiveX controls are refused") if entry.name.match?(MACRO_PART)
        if count > MAX_XLSX_ENTRIES || total > MAX_XLSX_UNPACKED_BYTES
          refuse!("file_too_large", "The XLSX file unpacks to more than #{MAX_XLSX_UNPACKED_BYTES / 1.megabyte} MB")
        end
      end
    end
  end

  # Row numbers of the first worksheet's formula cells, read from its XML:
  # roo drops a formula that has no cached value, and a formula is never
  # computed here either way. Network access and DTD loading stay off.
  def first_sheet_formula_rows(path)
    Zip::File.open(path) do |zip|
      workbook = xml(zip, "xl/workbook.xml")
      relation = workbook&.at_xpath("//xmlns:sheets/xmlns:sheet")&.attribute_with_ns("id", RELATIONSHIP_NS)&.value
      target = xml(zip, "xl/_rels/workbook.xml.rels")&.at_xpath("//xmlns:Relationship[@Id=$id]", nil, id: relation.to_s)&.[]("Target")
      sheet = target && xml(zip, target.start_with?("/") ? target.delete_prefix("/") : "xl/#{target}")
      refuse!("file_malformed", "The XLSX file couldn't be read") unless sheet

      sheet.xpath("//xmlns:c[xmlns:f]").to_set { |cell| cell["r"].to_s[/\d+\z/].to_i }
    end
  end

  def xml(zip, name)
    entry = zip.find_entry(name)
    entry && Nokogiri::XML(entry.get_input_stream.read(MAX_XLSX_UNPACKED_BYTES)) { |config| config.strict.nonet }
  end

  def cell_text(cell)
    return nil if cell.nil? || cell.formula?

    value = cell.value
    case value
    when Date then value.iso8601
    when Float then value == value.floor ? value.to_i.to_s : value.to_s
    else value.to_s
    end
  end

  # Field => column index. Raises Refused without a title column.
  def map_headers(headers)
    refuse!("file_headers_missing", "The file needs a header row") if headers.blank?

    columns = {}
    @ignored_columns = []
    headers.each_with_index do |header, index|
      key = header.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").delete_prefix("_").delete_suffix("_")
      next if key.empty?

      field = HEADER_ALIASES.find { |_field, aliases| aliases.include?(key) }&.first
      if field.nil? || columns.key?(field)
        @ignored_columns << header.to_s.strip.first(60)
      else
        columns[field] = index
      end
    end
    refuse!("file_headers_missing", "The file needs a title column (title, task or client)") unless columns.key?("title")

    @ignored_columns = @ignored_columns.uniq.first(20)
    columns
  end

  def row_values(columns, values)
    columns.to_h { |field, index| [ field, values[index].to_s.strip.presence ] }
  end

  def build_row(number, values, errors)
    errors = errors.dup
    attributes = { "title" => values["title"], "description" => values["description"] }
    attributes["priority"] = values["priority"]&.downcase || "normal"
    attributes["status"] = values["status"] ? normalized_status(values["status"]) : "not_started"
    if values["due_on"]
      due_on = parse_date(values["due_on"])
      due_on ? attributes["due_on"] = due_on : errors << "due_on must be a date (YYYY-MM-DD or M/D/YYYY)"
    end
    ID_COLUMNS.each do |column|
      next unless values[column]

      id = values[column].match?(TenantScope::POSITIVE_ID) && values[column].to_i <= 2**63 - 1 ? values[column].to_i : nil
      id ? attributes[column] = id : errors << "#{column} must be a record ID"
    end
    task = PracticeDailyTask.new(attributes.merge(organization: @organization, task_date: @task_date, created_by: @user))
    task.completed_by = @user if task.done?
    errors.concat(task.errors.full_messages) unless task.valid?
    Row.new(number: number, task: task, errors: errors.uniq)
  end

  def normalized_status(text)
    key = text.to_s.sub(/\A\s*\d+\s*-\s*/, "").strip.downcase.gsub(/[^a-z0-9]+/, "_").delete_prefix("_").delete_suffix("_")
    STATUS_ALIASES.fetch(key, key)
  end

  def parse_date(text)
    if text.match?(TaxPracticeRecord::ISO_DATE)
      Date.iso8601(text)
    elsif (match = text.match(%r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}))
      Date.new(match[3].to_i, match[1].to_i, match[2].to_i)
    end
  rescue Date::Error
    nil
  end
end
