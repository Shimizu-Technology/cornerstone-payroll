# frozen_string_literal: true

require "csv"
require "zip"

# Daily Task Board spreadsheet import (#977): a dry-run preview and an
# execute step over the same parsing and checks, for one ChST board date,
# run inside the organization's Tax staff scope.
#
# File rules (Refused otherwise):
# - CSV: UTF-8 text with no NUL bytes (a byte order mark is ignored), at
#   most MAX_CSV_BYTES.
# - XLSX: recognized by its zip signature, at most MAX_XLSX_BYTES, and read
#   only through SafeXlsx::ValidatedCopy.open_roo, which checks every part
#   (at most MAX_XLSX_PARTS, MAX_XLSX_UNPACKED_BYTES unpacked, no macros,
#   encryption or DOCTYPE, at most MAX_ROWS + 1 rows and MAX_COLUMNS columns)
#   and hands Roo a clean copy. Only the first sheet is read.
# - Nothing is ever evaluated. A row is refused (paste the values instead)
#   when an imported cell is an XLSX formula or its text starts with =, +, -
#   or @, the characters a spreadsheet would read as a formula; a status like
#   "1 - Not Started" starts with a digit and is fine.
# - A header row with a title column (title, task or client), at most
#   MAX_ROWS task rows, and no more than PracticeDailyTask::MAX_PER_DATE
#   tasks on the date once imported. Other known columns: description (comments, notes),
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
  MAX_XLSX_PARTS = 200
  MAX_COLUMNS = 50
  MAX_ROWS = 500
  ZIP_SIGNATURE = "PK\x03\x04".b
  FORMULA_TEXT = /\A[=+\-@]/
  FORMULA_ERROR = "Formulas aren't imported; paste the values instead"
  UNREADABLE = [ "file_malformed", "The XLSX file couldn't be read" ].freeze
  # SafeXlsx::ValidatedCopy refusal reason => [code, message]. The messages
  # are fixed, never the workbook's own sheet or part names.
  XLSX_REFUSALS = {
    macros: [ "file_macros_refused", "Workbooks with macros or ActiveX controls are refused" ],
    too_large: [ "file_too_large", "The XLSX file unpacks to more than #{MAX_XLSX_UNPACKED_BYTES / 1.megabyte} MB" ],
    structure_too_large: [ "file_too_large", "The XLSX file unpacks to more than #{MAX_XLSX_UNPACKED_BYTES / 1.megabyte} MB" ],
    too_many_parts: [ "file_too_large", "The XLSX file has more than #{MAX_XLSX_PARTS} parts" ],
    too_many_rows: [ "file_too_many_rows", "The file has more than #{MAX_ROWS} task rows" ],
    too_many_columns: [ "file_too_many_columns", "The file has more than #{MAX_COLUMNS} columns" ],
    encrypted: [ "file_encrypted", "Encrypted workbooks aren't supported" ]
  }.freeze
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
  # Raises Refused when the date would pass PracticeDailyTask::MAX_PER_DATE.
  def execute!(skip_invalid_rows: false)
    return nil if rows.any? { |row| !row.valid? } && !skip_invalid_rows

    valid = rows.select(&:valid?)
    on_date = PracticeDailyTask.for_organization(@organization).where(task_date: @task_date)
    if on_date.count + valid.size > PracticeDailyTask::MAX_PER_DATE
      refuse!("daily_task_date_full", "A date can hold at most #{PracticeDailyTask::MAX_PER_DATE} tasks")
    end

    last = on_date.maximum(:position) || -10
    valid.each_with_index.map do |row, index|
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
    data = data.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    refuse!("file_encoding_invalid", "The CSV file must be UTF-8 encoded text") unless data.valid_encoding? && !data.include?("\0")
    refuse!("file_empty", "The file is empty") if data.strip.empty?

    csv = CSV.new(data, skip_blanks: true)
    columns = map_headers(csv.shift)
    records = []
    while (values = csv.shift)
      next if values.all?(&:blank?)

      row = row_values(columns, values)
      records << [ csv.lineno, row, formula_text?(row) ? [ FORMULA_ERROR ] : [] ]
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
      SafeXlsx::ValidatedCopy.open_roo(path, max_parts: MAX_XLSX_PARTS, max_total_bytes: MAX_XLSX_UNPACKED_BYTES,
        max_rows: MAX_ROWS + 1, max_columns: MAX_COLUMNS) do |workbook, copy|
        name = workbook.sheets.first
        map_headers(nil) unless name
        sheet = copy.sheet(name)
        formula_rows = sheet&.formulas ? formula_rows(copy.path, sheet.part) : Set.new
        read_xlsx_rows(workbook, name, formula_rows)
      end
    end
  rescue SafeXlsx::ValidatedCopy::Invalid => error
    refuse!(*XLSX_REFUSALS.fetch(error.reason, UNREADABLE))
  rescue Refused
    raise
  rescue StandardError => error
    Rails.logger.info("Daily task import couldn't read an XLSX file (#{error.class.name})")
    refuse!(*UNREADABLE)
  end

  def read_xlsx_rows(workbook, name, formula_rows)
    columns = nil
    records = []
    workbook.each_row_streaming(sheet: name, pad_cells: true) do |cells|
      if columns.nil?
        columns = map_headers(cells.map { |cell| cell&.value })
        next
      end
      next if cells.all? { |cell| cell.nil? || cell.value.to_s.strip.empty? }

      number = cells.compact.first&.coordinate&.row || (records.size + 2)
      row = row_values(columns, cells.map { |cell| cell_text(cell) })
      formula = formula_rows.include?(number) || cells.compact.any?(&:formula?) || formula_text?(row)
      records << [ number, row, formula ? [ FORMULA_ERROR ] : [] ]
      refuse!("file_too_many_rows", "The file has more than #{MAX_ROWS} task rows") if records.size > MAX_ROWS
    end
    map_headers(nil) if columns.nil?
    records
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

  # Row numbers of a worksheet's formula cells, read from the clean copy
  # SafeXlsx wrote (already checked: bounded, no DOCTYPE): Roo drops a formula
  # that has no cached value, and none is ever computed here.
  def formula_rows(copy_path, part)
    Zip::File.open(copy_path) do |zip|
      entry = zip.find_entry(part)
      return Set.new unless entry

      xml = Nokogiri::XML(entry.get_input_stream.read(MAX_XLSX_UNPACKED_BYTES)) { |config| config.strict.nonet }
      xml.remove_namespaces!
      formula_row_numbers(xml)
    end
  end

  # Mirrors SafeXlsx::ValidatedCopy#scan!: a row without a usable "r" follows
  # the one before it, and a cell without "r" sits in its row. Namespaces are
  # already stripped, so a prefixed worksheet reads the same.
  def formula_row_numbers(xml)
    numbers = Set.new
    index = 0
    xml.xpath("//row").each do |row|
      explicit = row["r"].to_s.strip
      index = explicit.match?(/\A\d+\z/) && explicit.to_i.positive? ? explicit.to_i : index + 1
      row.xpath("./c[f]").each do |cell|
        number = cell["r"].to_s[/\d+\z/].to_i
        numbers << (number.positive? ? number : index)
      end
    end
    numbers
  end

  def formula_text?(row)
    row.values.compact.any? { |value| value.match?(FORMULA_TEXT) }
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
