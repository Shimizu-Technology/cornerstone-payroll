# frozen_string_literal: true

require "csv"
require "date"
require "zip"

# Strict parsers following Intuit's documented import rules, used by specs to
# verify generated QuickBooks Online (CSV / ZIP) and QuickBooks Desktop (IIF)
# files round-trip cleanly and balance to the cent.
module QuickbooksFileParsers
  QBO_HEADERS = %w[JournalNo JournalDate AccountName Description Debits Credits Name].freeze
  QBO_MAX_ROWS_INCLUDING_HEADER = 1_000
  QBO_MAX_JOURNAL_NO_LENGTH = 21
  QBD_MAX_DOCNUM_LENGTH = 11
  QBD_MAX_ACCOUNT_SEGMENT_LENGTH = 31
  QBD_MAX_NAME_LENGTH = 41
  AMOUNT_FORMAT = /\A\d+\.\d{2}\z/
  SIGNED_AMOUNT_FORMAT = /\A-?\d+\.\d{2}\z/
  DATE_FORMAT = /\A\d{2}\/\d{2}\/\d{4}\z/

  ParsedLine = Data.define(:account, :description, :debit_cents, :credit_cents, :name)
  ParsedJournal = Data.define(:journal_number, :date, :lines) do
    def debit_cents
      lines.sum(&:debit_cents)
    end

    def credit_cents
      lines.sum(&:credit_cents)
    end

    def balanced?
      debit_cents == credit_cents && debit_cents.positive?
    end
  end

  module_function

  def parse_qbo_csv(bytes)
    text = bytes.dup.force_encoding("UTF-8")
    raise "CSV is not valid UTF-8" unless text.valid_encoding?
    raise "CSV must not contain a UTF-8 BOM" if text.start_with?("\uFEFF")

    rows = CSV.parse(text, row_sep: "\r\n")
    raise "CSV exceeds QuickBooks Online 1,000-row limit (#{rows.size})" if rows.size > QBO_MAX_ROWS_INCLUDING_HEADER
    raise "CSV header mismatch: #{rows.first.inspect}" unless rows.first == QBO_HEADERS

    journals = {}
    rows.drop(1).each_with_index do |row, index|
      line_no = index + 2
      raise "Row #{line_no} has #{row.size} columns (expected #{QBO_HEADERS.size})" unless row.size == QBO_HEADERS.size

      journal_no, date_str, account, description, debit_str, credit_str, name = row
      raise "Row #{line_no} missing JournalNo" if journal_no.to_s.empty?
      raise "Row #{line_no} JournalNo too long: #{journal_no}" if journal_no.length > QBO_MAX_JOURNAL_NO_LENGTH
      raise "Row #{line_no} invalid date format: #{date_str}" unless date_str.to_s.match?(DATE_FORMAT)

      date = Date.strptime(date_str, "%m/%d/%Y")
      raise "Row #{line_no} missing AccountName" if account.to_s.empty?

      [ journal_no, account, description, name ].each do |cell|
        next if cell.to_s.empty?
        raise "Row #{line_no} has unguarded formula cell: #{cell.inspect}" if CsvFormulaGuard.formula?(cell)
      end

      has_debit = !debit_str.to_s.empty?
      has_credit = !credit_str.to_s.empty?
      raise "Row #{line_no} must have either Debits or Credits, not both or neither" unless has_debit ^ has_credit

      debit_cents = has_debit ? parse_cents(debit_str, line_no) : 0
      credit_cents = has_credit ? parse_cents(credit_str, line_no) : 0

      entry = journals[journal_no] ||= { date: date, lines: [] }
      raise "Journal #{journal_no} mixes dates (#{entry[:date]} vs #{date})" unless entry[:date] == date

      entry[:lines] << ParsedLine.new(
        account: account, description: description.to_s, debit_cents: debit_cents, credit_cents: credit_cents, name: name.to_s
      )
    end

    parsed = journals.map do |number, data|
      journal = ParsedJournal.new(journal_number: number, date: data[:date], lines: data[:lines])
      raise "Journal #{number} is out of balance (#{journal.debit_cents} != #{journal.credit_cents})" unless journal.balanced?

      journal
    end
    parsed
  end

  def parse_qbo_zip(bytes)
    parts = {}
    Zip::InputStream.open(StringIO.new(bytes)) do |io|
      while (entry = io.get_next_entry)
        parts[entry.name] = parse_qbo_csv(io.read)
      end
    end

    seen = {}
    parts.each do |filename, journals|
      journals.each do |journal|
        raise "Journal #{journal.journal_number} was split across #{seen[journal.journal_number]} and #{filename}" if seen.key?(journal.journal_number)

        seen[journal.journal_number] = filename
      end
    end
    parts
  end

  def parse_qbd_iif(bytes)
    text = bytes.dup.force_encoding(Encoding::US_ASCII)
    raise "IIF is not valid US-ASCII" unless text.valid_encoding? && text.ascii_only?
    raise "IIF must not contain a UTF-8 BOM" if bytes.b.start_with?("\xEF\xBB\xBF".b)

    lines = text.split("\r\n")
    raise "IIF missing header rows" if lines.size < 4

    trns_header = lines[0].split("\t", -1)
    spl_header = lines[1].split("\t", -1)
    raise "Invalid !TRNS header: #{lines[0].inspect}" unless trns_header.first == "!TRNS"
    raise "Invalid !SPL header: #{lines[1].inspect}" unless spl_header.first == "!SPL"
    raise "Invalid !ENDTRNS header: #{lines[2].inspect}" unless lines[2] == "!ENDTRNS"

    expected_cols = trns_header.size
    raise "!TRNS and !SPL columns differ" unless spl_header.drop(1) == trns_header.drop(1)

    journals = []
    current = nil

    lines.drop(3).each_with_index do |raw, index|
      line_no = index + 4
      raise "IIF row #{line_no} contains raw double quotes: #{raw.inspect}" if raw.include?('"')

      fields = raw.split("\t", -1)
      tag = fields.first
      case tag
      when "TRNS"
        raise "Unexpected TRNS before ENDTRNS on row #{line_no}" if current
        raise "TRNS row #{line_no} has #{fields.size} columns (expected #{expected_cols})" unless fields.size == expected_cols

        row = trns_header.drop(1).zip(fields.drop(1)).to_h
        current = build_iif_journal(row, line_no)
      when "SPL"
        raise "SPL without open TRNS on row #{line_no}" unless current
        raise "SPL row #{line_no} has #{fields.size} columns (expected #{expected_cols})" unless fields.size == expected_cols

        row = spl_header.drop(1).zip(fields.drop(1)).to_h
        append_iif_line!(current, row, line_no)
      when "ENDTRNS"
        raise "ENDTRNS without open TRNS on row #{line_no}" unless current
        raise "ENDTRNS row #{line_no} has extra columns" unless fields.size == 1
        raise "Journal #{current[:journal_number]} needs at least 2 lines" if current[:lines].size < 2

        journal = ParsedJournal.new(journal_number: current[:journal_number], date: current[:date], lines: current[:lines])
        raise "IIF journal #{journal.journal_number} is out of balance (#{journal.debit_cents} != #{journal.credit_cents})" unless journal.balanced?

        journals << journal
        current = nil
      else
        raise "Unexpected IIF tag #{tag.inspect} on row #{line_no}"
      end
    end

    raise "Unclosed TRNS block at end of IIF" if current

    journals
  end

  def build_iif_journal(row, line_no)
    validate_iif_common!(row, line_no)
    state = { journal_number: row.fetch("DOCNUM"), date: Date.strptime(row.fetch("DATE"), "%m/%d/%Y"), lines: [] }
    append_iif_line!(state, row, line_no)
    state
  end

  def append_iif_line!(state, row, line_no)
    validate_iif_common!(row, line_no)
    raise "IIF row #{line_no} DOCNUM mismatch" unless row.fetch("DOCNUM") == state[:journal_number]
    raise "IIF row #{line_no} DATE mismatch" unless Date.strptime(row.fetch("DATE"), "%m/%d/%Y") == state[:date]

    signed = parse_signed_cents(row.fetch("AMOUNT"), line_no)
    raise "IIF row #{line_no} AMOUNT must be non-zero" if signed.zero?

    state[:lines] << ParsedLine.new(
      account: row.fetch("ACCNT"),
      description: row.fetch("MEMO"),
      debit_cents: signed.positive? ? signed : 0,
      credit_cents: signed.negative? ? signed.abs : 0,
      name: row.fetch("NAME")
    )
  end

  def validate_iif_common!(row, line_no)
    raise "IIF row #{line_no} TRNSTYPE must be GENERAL JOURNAL" unless row.fetch("TRNSTYPE") == "GENERAL JOURNAL"
    raise "IIF row #{line_no} invalid DATE: #{row['DATE']}" unless row["DATE"].to_s.match?(DATE_FORMAT)
    raise "IIF row #{line_no} missing ACCNT" if row["ACCNT"].to_s.empty?
    if row["ACCNT"].split(":", -1).any? { |seg| seg.empty? || seg.length > QBD_MAX_ACCOUNT_SEGMENT_LENGTH }
      raise "IIF row #{line_no} ACCNT segment exceeds #{QBD_MAX_ACCOUNT_SEGMENT_LENGTH} chars: #{row['ACCNT']}"
    end
    if row["NAME"].to_s.length > QBD_MAX_NAME_LENGTH
      raise "IIF row #{line_no} NAME exceeds #{QBD_MAX_NAME_LENGTH} chars: #{row['NAME']}"
    end
    raise "IIF row #{line_no} missing DOCNUM" if row["DOCNUM"].to_s.empty?
    raise "IIF row #{line_no} DOCNUM exceeds #{QBD_MAX_DOCNUM_LENGTH} chars: #{row['DOCNUM']}" if row["DOCNUM"].length > QBD_MAX_DOCNUM_LENGTH
  end

  def parse_cents(str, line_no)
    raise "Row #{line_no} invalid amount #{str.inspect}" unless str.match?(AMOUNT_FORMAT)

    dollars, cents = str.split(".").map(&:to_i)
    (dollars * 100) + cents
  end

  def parse_signed_cents(str, line_no)
    raise "Row #{line_no} invalid signed amount #{str.inspect}" unless str.match?(SIGNED_AMOUNT_FORMAT)

    negative = str.start_with?("-")
    dollars, cents = str.delete_prefix("-").split(".").map(&:to_i)
    total = (dollars * 100) + cents
    negative ? -total : total
  end
end
