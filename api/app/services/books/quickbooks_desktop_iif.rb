# frozen_string_literal: true

require "digest"

module Books
  # Writes QuickBooks Desktop General Journal IIF files as plain US-ASCII
  # (tab-delimited TRNS / SPL / ENDTRNS blocks, MM/DD/YYYY dates, signed
  # decimal amounts summing to 0.00 per journal).
  #
  # References:
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/list-management/iif-overview-import-kit-sample-files-headers/L5CZIpJne_US_en_US
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/import-export-data-files/export-import-edit-iif-files/L56LT9Z0Q_US_en_US
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/import-export-data-files/improved-iif-import-quickbooks-2019-later/L1K3ZQDX9_US_en_US
  # - https://quickbooks.intuit.com/learn-support/en-us/help-article/accounts-receivable/warning-cannot-use-one-ar-ap-account-transaction/L7xqDWcmE_US_en_US
  #
  # Account names are never quietly altered to fit ASCII or length limits — any
  # account name that does not fit QuickBooks Desktop's rules is refused by
  # name, because Desktop creates a new account when a name does not match.
  # Person and payee names are only written on A/R and A/P lines using a
  # deterministic plain ASCII form (up to 41 characters), shown on the export
  # page before download so nothing is changed quietly. Memos use plain ASCII
  # hyphens.
  class QuickbooksDesktopIif
    COLUMNS = %w[TRNSTYPE DATE ACCNT NAME AMOUNT DOCNUM MEMO].freeze
    TRNS_HEADER = "!TRNS\t#{COLUMNS.join("\t")}"
    SPL_HEADER = "!SPL\t#{COLUMNS.join("\t")}"
    ENDTRNS_HEADER = "!ENDTRNS"
    CONTENT_TYPE = "text/plain; charset=us-ascii"
    MAX_ACCOUNT_SEGMENT_LENGTH = 31
    MAX_NAME_LENGTH = 41
    MAX_MEMO_LENGTH = 4_095

    OutputFile = QuickbooksOnlineCsv::OutputFile
    Result = QuickbooksOnlineCsv::Result

    def self.write(entries, base_name: nil, labels: {})
      new(entries, base_name: base_name, labels: labels).write
    end

    # Pre-download Desktop checks for a single entry, returned as plain-English
    # messages so the export page can warn before a download attempt.
    def self.blockers_for(entry, label: nil)
      blockers = []
      prefix = label.present? ? "#{label}: " : ""

      ar_ap = ExportReader.ar_ap_accounts(entry)
      if ar_ap.size > 1
        blockers << "#{prefix}Uses more than one Accounts Receivable or Accounts Payable account (#{ar_ap.join(', ')}). " \
          "QuickBooks Desktop allows only one A/R or A/P account per journal entry — use a clearing account or " \
          "change one account in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end

      entry.lines.each do |line|
        account_error = account_name_error(line.account_name, label: label)
        blockers << account_error if account_error
      end

      blockers.uniq
    end

    def self.account_name_error(account_name, label: nil)
      text = account_name.to_s
      prefix = label.present? ? "#{label}: " : ""
      return "#{prefix}One of the signed lines is missing an account name." if text.strip.empty?

      if text.match?(/[[:cntrl:]"]/)
        return "#{prefix}Account name \"#{text}\" contains quotes, tabs, or line breaks that can't be exported safely. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end
      if CsvFormulaGuard.formula?(text)
        return "#{prefix}Account name \"#{text}\" starts with a character that isn't safe in a QuickBooks import file. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end
      unless text.ascii_only?
        return "#{prefix}Account name \"#{text}\" has non-ASCII characters that QuickBooks Desktop IIF can't take safely. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end

      segments = text.split(":", -1)
      if segments.any? { |segment| segment.empty? || segment.length > MAX_ACCOUNT_SEGMENT_LENGTH }
        return "#{prefix}Account name \"#{text}\" exceeds QuickBooks Desktop's #{MAX_ACCOUNT_SEGMENT_LENGTH}-character limit per account level. " \
          "Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again."
      end

      nil
    end

    def self.clean_text(value)
      value.to_s
        .tr("\u2013\u2014", "-")
        .tr("\u2018\u2019\u201C\u201D", "''''")
        .tr('"', "'")
        .gsub(/[[:cntrl:]]+/, " ")
        .gsub(/[ \t]+/, " ")
        .strip
    end

    def initialize(entries, base_name: nil, labels: {})
      @entries = entries
      @base_name = base_name
      @labels = labels || {}
    end

    def write
      raise Write::Invalid, "Choose at least one signed entry to download." if @entries.empty?

      @entries.each do |entry|
        blockers = self.class.blockers_for(entry, label: @labels[entry.signed_entry_id])
        raise Write::Invalid, blockers.first if blockers.any?
      end

      rows = [ TRNS_HEADER, SPL_HEADER, ENDTRNS_HEADER ]
      entry_parts = {}
      data_rows = 0

      @entries.each do |entry|
        entry_parts[entry.signed_entry_id] = 1
        date_str = entry.date.strftime("%m/%d/%Y")
        docnum = self.class.clean_text(entry.journal_number)

        entry.lines.each_with_index do |line, index|
          tag = index.zero? ? "TRNS" : "SPL"
          amount = format_signed_cents(line.side, line.amount_cents)
          rows << [
            tag,
            "GENERAL JOURNAL",
            date_str,
            line.account_name,
            ExportReader.plain_name(line.name).to_s,
            amount,
            docnum,
            format_memo(line.description, entry.journal_number)
          ].join("\t")
          data_rows += 1
        end
        rows << "ENDTRNS"
      end

      bytes = "#{rows.join("\r\n")}\r\n".encode(Encoding::US_ASCII)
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

    def format_memo(value, journal_number)
      cleaned = self.class.clean_text(value)
      cleaned = ActiveSupport::Inflector.transliterate(cleaned, "") unless cleaned.ascii_only?
      cleaned = cleaned.gsub(/[ \t]+/, " ").strip
      unless cleaned.ascii_only?
        raise Write::Invalid, "Memo for #{journal_number} (\"#{value}\") has characters QuickBooks Desktop IIF can't take."
      end
      if cleaned.length > MAX_MEMO_LENGTH
        raise Write::Invalid, "Memo for #{journal_number} exceeds QuickBooks Desktop's #{MAX_MEMO_LENGTH}-character limit."
      end

      cleaned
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
