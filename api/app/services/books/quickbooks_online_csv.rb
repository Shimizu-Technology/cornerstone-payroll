# frozen_string_literal: true

require "csv"
require "digest"
require "zip"

module Books
  # Writes QuickBooks Online journal entry CSV files in Intuit's documented
  # column order and MM/DD/YYYY date format.
  #
  # Reference: https://quickbooks.intuit.com/learn-support/en-us/help-article/import-export-data-files/import-journal-entries-quickbooks-online/L4tQBwbs7_US_en_US
  #
  # Respects Intuit's 1,000-row CSV limit (header + up to 999 data rows per
  # file) by splitting whole entries across files inside a ZIP archive — never
  # splitting a single entry across files. Guards spreadsheet formula cells on
  # descriptions and names, and refuses unsafe account names rather than
  # quietly changing them.
  class QuickbooksOnlineCsv
    HEADERS = %w[JournalNo JournalDate AccountName Description Debits Credits Name].freeze
    MAX_DATA_ROWS_PER_FILE = 999
    CSV_CONTENT_TYPE = "text/csv; charset=utf-8"
    ZIP_CONTENT_TYPE = "application/zip"

    OutputFile = Data.define(:filename, :bytes, :rows, :sha256, :journal_numbers)
    Result = Data.define(:filename, :content_type, :bytes, :files, :row_count, :file_fingerprint, :entry_parts)

    def self.write(entries, base_name: nil, labels: {})
      new(entries, base_name: base_name, labels: labels).write
    end

    def self.blockers_for(entry, label: nil)
      entry.lines.filter_map { |line| account_name_error(line.account_name, label: label) }.uniq
    end

    def self.account_name_error(account_name, label: nil)
      text = account_name.to_s
      prefix = label.present? ? "#{label}: " : ""
      if text.strip.empty?
        return "#{prefix}One of the signed lines is missing an account name."
      end
      if text.match?(/[[:cntrl:]"]/)
        return "#{prefix}Account name \"#{text}\" contains quotes, tabs, or line breaks that can't be exported safely. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end
      if CsvFormulaGuard.formula?(text)
        return "#{prefix}Account name \"#{text}\" starts with a character that isn't safe in a QuickBooks import file. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end

      nil
    end

    def self.validate_account_name!(account_name, label: nil)
      error = account_name_error(account_name, label: label)
      raise Write::Invalid, error if error

      account_name.to_s
    end

    def initialize(entries, base_name: nil, labels: {})
      @entries = entries
      @base_name = base_name
      @labels = labels || {}
    end

    def write
      raise Write::Invalid, "Choose at least one signed entry to download." if @entries.empty?

      @entries.each do |entry|
        label = @labels[entry.signed_entry_id]
        entry.lines.each { |line| self.class.validate_account_name!(line.account_name, label: label) }
      end

      chunks = split_entries(@entries)
      entry_parts = {}
      stem = @base_name || default_base_name

      files = chunks.each_with_index.map do |chunk, index|
        part_index = index + 1
        chunk.each { |entry| entry_parts[entry.signed_entry_id] = part_index }
        name = chunks.one? ? "#{stem}.csv" : "#{stem}-part-#{part_index}.csv"
        bytes = render_csv(chunk)
        rows = chunk.sum { |entry| entry.lines.size }
        OutputFile.new(
          filename: name, bytes: bytes, rows: rows, sha256: Digest::SHA256.hexdigest(bytes),
          journal_numbers: chunk.map(&:journal_number)
        )
      end

      if files.one?
        file = files.first
        Result.new(
          filename: file.filename, content_type: CSV_CONTENT_TYPE, bytes: file.bytes, files: files,
          row_count: file.rows, file_fingerprint: file.sha256, entry_parts: entry_parts
        )
      else
        zip_bytes = build_zip(files)
        Result.new(
          filename: "#{stem}.zip", content_type: ZIP_CONTENT_TYPE, bytes: zip_bytes, files: files,
          row_count: files.sum(&:rows), file_fingerprint: Digest::SHA256.hexdigest(zip_bytes), entry_parts: entry_parts
        )
      end
    end

    private

    def split_entries(entries)
      chunks = []
      current = []
      current_rows = 0

      entries.each do |entry|
        count = entry.lines.size
        if count > MAX_DATA_ROWS_PER_FILE
          raise Write::Invalid,
            "Entry #{entry.journal_number} has #{count} lines, which is over QuickBooks Online's 1,000-row CSV limit."
        end
        if current.any? && current_rows + count > MAX_DATA_ROWS_PER_FILE
          chunks << current
          current = []
          current_rows = 0
        end
        current << entry
        current_rows += count
      end
      chunks << current if current.any?
      chunks
    end

    def render_csv(entries)
      CSV.generate(row_sep: "\r\n") do |csv|
        csv << HEADERS
        entries.each do |entry|
          date_str = entry.date.strftime("%m/%d/%Y")
          journal_no = safe_cell(entry.journal_number)
          entry.lines.each do |line|
            amount = format_cents(line.amount_cents)
            debit = line.side == "debit" ? amount : nil
            credit = line.side == "credit" ? amount : nil
            csv << [
              journal_no,
              date_str,
              line.account_name,
              safe_cell(line.description),
              debit,
              credit,
              safe_cell(line.name)
            ]
          end
        end
      end.encode("UTF-8")
    end

    def safe_cell(value)
      text = value.to_s.gsub(/[[:cntrl:]]+/, " ").strip
      return nil if text.empty?

      CsvFormulaGuard.neutralize(text)
    end

    def format_cents(cents)
      format("%d.%02d", cents / 100, cents % 100)
    end

    def default_base_name
      latest = @entries.map(&:date).max.iso8601
      "quickbooks-online-journals-#{latest}"
    end

    def build_zip(files)
      stamp = Zip::DOSTime.new(*@entries.map(&:date).max.then { |date| [ date.year, date.month, date.day, 0, 0, 0 ] })
      buffer = Zip::OutputStream.write_buffer do |zip|
        files.each do |file|
          entry = Zip::Entry.new(nil, file.filename, time: stamp)
          zip.put_next_entry(entry)
          zip.write(file.bytes)
        end
      end
      buffer.string.b
    end
  end
end
