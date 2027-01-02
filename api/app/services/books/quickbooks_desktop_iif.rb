# frozen_string_literal: true

require "digest"

module Books
  # Writes QuickBooks Desktop General Journal IIF files (tab-delimited TRNS /
  # SPL / ENDTRNS blocks, MM/DD/YYYY dates, signed decimal amounts summing to
  # 0.00 per journal).
  #
  # References:
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/import-export-data-files/export-import-edit-iif-files/L56LT9Z0Q_US_en_US
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/import-export-data-files/improved-iif-import-quickbooks-2019-later/L1K3ZQDX9_US_en_US
  #
  # Tabs, line breaks, control characters and double quotes are cleaned from
  # every text cell so no name or description can break a tab-delimited row.
  class QuickbooksDesktopIif
    COLUMNS = %w[TRNSTYPE DATE ACCNT NAME AMOUNT DOCNUM MEMO].freeze
    TRNS_HEADER = "!TRNS\t#{COLUMNS.join("\t")}"
    SPL_HEADER = "!SPL\t#{COLUMNS.join("\t")}"
    ENDTRNS_HEADER = "!ENDTRNS"
    CONTENT_TYPE = "text/plain; charset=utf-8"

    OutputFile = QuickbooksOnlineCsv::OutputFile
    Result = QuickbooksOnlineCsv::Result

    def self.write(entries, base_name: nil)
      new(entries, base_name: base_name).write
    end

    def initialize(entries, base_name: nil)
      @entries = entries
      @base_name = base_name
    end

    def write
      raise Write::Invalid, "Choose at least one signed entry to download." if @entries.empty?

      rows = [ TRNS_HEADER, SPL_HEADER, ENDTRNS_HEADER ]
      entry_parts = {}
      data_rows = 0

      @entries.each do |entry|
        entry_parts[entry.signed_entry_id] = 1
        date_str = entry.date.strftime("%m/%d/%Y")
        docnum = clean_field(entry.journal_number)

        entry.lines.each_with_index do |line, index|
          tag = index.zero? ? "TRNS" : "SPL"
          amount = format_signed_cents(line.side, line.amount_cents)
          rows << [
            tag,
            "GENERAL JOURNAL",
            date_str,
            clean_field(line.account_name),
            clean_field(line.name),
            amount,
            docnum,
            clean_field(line.description)
          ].join("\t")
          data_rows += 1
        end
        rows << "ENDTRNS"
      end

      bytes = "#{rows.join("\r\n")}\r\n".encode("UTF-8")
      sha256 = Digest::SHA256.hexdigest(bytes)
      filename = "#{@base_name || default_base_name}.iif"
      file = OutputFile.new(
        filename: filename, bytes: bytes, rows: data_rows, sha256: sha256,
        journal_numbers: @entries.map(&:journal_number)
      )

      Result.new(
        filename: filename, content_type: CONTENT_TYPE, bytes: bytes, files: [ file ],
        row_count: data_rows, file_fingerprint: sha256, entry_parts: entry_parts
      )
    end

    private

    # Replace tabs, line breaks, control characters and double quotes so no
    # account, person, payee or description can break a tab-delimited IIF row.
    def clean_field(value)
      value.to_s.tr('"', "'").gsub(/[[:cntrl:]]+/, " ").gsub(/[ \t]+/, " ").strip
    end

    def format_signed_cents(side, cents)
      sign = side == "credit" ? "-" : ""
      format("%s%d.%02d", sign, cents / 100, cents % 100)
    end

    def default_base_name
      latest = @entries.map(&:date).max.iso8601
      "quickbooks-desktop-journals-#{latest}"
    end
  end
end
