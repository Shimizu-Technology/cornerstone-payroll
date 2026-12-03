# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts canonical check and pay-stub pages from PayrollPreviewPdf bytes,
    # delegating page parsing to CheckStubPdfExtractor, FourUpCheckPdfExtractor,
    # and PayStubPdfExtractor.
    class PayrollPreviewPdfExtractor
      include Parity::CanonicalSchema
      include PdfBoxText

      def initialize(
        pay_stub_extractor: PayStubPdfExtractor.new,
        check_stub_extractor: CheckStubPdfExtractor.new,
        four_up_extractor: FourUpCheckPdfExtractor.new
      )
        @pay_stub_extractor = pay_stub_extractor
        @check_stub_extractor = check_stub_extractor
        @four_up_extractor = four_up_extractor
      end

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        checks = []
        four_up_checks = []
        stubs = []
        preview_watermarked_pages = []

        reader.pages.each do |page|
          large_text = page.runs(merge: false).select { |run| run.font_size >= MAX_FONT_SIZE }.map(&:text).join
          watermarked = large_text.include?("PREVIEW")
          preview_watermarked_pages << watermarked

          rows = pdf_rows(page)
          joined = rows.join("\n")

          if joined.include?("EARNINGS STATEMENT")
            stubs << @pay_stub_extractor.extract_pages([ page ])
          elsif joined.include?("NET PAY:") && joined.include?("SUMMARY")
            checks << @check_stub_extractor.extract_page(page)
          else
            four_up_checks.concat(@four_up_extractor.extract_page(page))
          end
        end

        {
          page_count: reader.pages.size,
          all_pages_preview_watermarked: preview_watermarked_pages.any? && preview_watermarked_pages.all?,
          checks: checks,
          four_up_checks: four_up_checks,
          stubs: stubs
        }
      end
    end
  end
end
