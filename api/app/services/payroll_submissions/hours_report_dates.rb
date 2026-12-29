# frozen_string_literal: true

module PayrollSubmissions
  # The dates a Revel payroll report prints about itself, read before the
  # client sends it, so the portal can warn about last period's report.
  # Read-only and cheap: a real PDF signature, only the first pages, and only
  # when they show Revel's payroll table, so another PDF never gives a false
  # warning. The report's own words win over its file name, which a client
  # may have changed. nil whenever the report can't tell us.
  class HoursReportDates
    PAGES = 2

    def self.call(file) = new(file).call

    def initialize(file)
      @file = file
    end

    def call
      return unless pdf_signature?

      text = first_pages_text
      return unless text&.match?(PayrollImport::RevelPdfParser::HEADER)

      PayrollImport::RevelPdfParser.period_in(text) || PayrollImport::RevelPdfParser.period_in(@file.original_filename.to_s)
    rescue Date::Error
      nil
    end

    private

    def pdf_signature?
      io = @file.respond_to?(:tempfile) ? @file.tempfile : @file
      io.rewind
      signature = io.read(5)
      io.rewind
      signature == "%PDF-"
    end

    # A broken or locked PDF makes the reader raise almost anything (cipher,
    # index and missing-method errors included). This check is only advice, so
    # none of them may stop the client.
    def first_pages_text
      reader = PDF::Reader.new(@file.path)
      (1..[ reader.page_count, PAGES ].min).map { |number| PdfText.text(reader.page(number)) }.join("\n")
    rescue StandardError => e
      Rails.logger.warn("Hours report dates unreadable: #{e.class}")
      nil
    end
  end
end
