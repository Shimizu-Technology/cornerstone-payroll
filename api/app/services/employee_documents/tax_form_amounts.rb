# frozen_string_literal: true

require "pdf/reader"

module EmployeeDocuments
  # The money boxes printed on a posted W-2GU or 1099-NEC employee copy, read
  # back out of that copy's own frozen PDF. The employee app shows them beside
  # Download, so what it shows is what the PDF prints, never worked out again
  # from payroll. Only money boxes are read: never the SSN, TIN, names or
  # address. Nil when the file can't be read or its first box isn't there, and
  # the app then shows Download alone.
  module TaxFormAmounts
    class Unreadable < StandardError; end

    # Anything larger is a watermark, not form content.
    MAX_FONT_SIZE = 20
    MONEY = /\A\d+\.\d{2}\z/
    # The copy's first page holds Copy B in each form's own layout: the W-2GU
    # at the top of the sheet, the 1099-NEC alone on its page.
    BOXES = {
      EmployeeDocument::W2GU => %i[box1 box2 box3 box4 box5 box6].index_with { |box| W2GuOfficialCopies::FIELDS.fetch(box) },
      EmployeeDocument::FORM_1099_NEC => {
        box1: Form1099NecOfficialCopies::FIELDS.fetch(:box1a),
        box4: Form1099NecOfficialCopies::FIELDS.fetch(:box4)
      }
    }.freeze

    module_function

    # { box1: "48024.00", box2: "3582.78", ... } for a posted copy; a box the
    # form leaves empty is left out.
    def for_document(document)
      return unless document.tax_form? && document.posted?

      bytes = R2StorageService.new.download(document.storage_key)
      raise Unreadable, "stored file changed" unless bytes && Digest::SHA256.hexdigest(bytes) == document.sha256

      read(bytes, document.tax_form)
    rescue Unreadable, R2StorageService::DownloadError => error
      Rails.error.report(error, handled: true, context: { employee_document_id: document.id })
      nil
    end

    def read(bytes, tax_form)
      page = PDF::Reader.new(StringIO.new(bytes)).pages.first
      raise Unreadable, "no pages" unless page

      runs = page.runs(merge: false).select { |run| run.font_size < MAX_FONT_SIZE }
      amounts = BOXES.fetch(tax_form).filter_map do |box, rect|
        text = text_in(runs, rect)
        [ box, text ] if text.match?(MONEY)
      end.to_h
      raise Unreadable, "first box missing" unless amounts.key?(BOXES.fetch(tax_form).keys.first)

      amounts
    rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError, PDF::Reader::InvalidPageError, ArgumentError => error
      raise Unreadable, error.class.name
    end

    # The glyphs whose baseline sits in the box, left to right. Values are
    # drawn a little above the box's widget rectangle (TEXT_LIFT).
    def text_in(runs, rect)
      left, bottom, right, top = rect
      runs.select { |run| run.x >= left - 0.5 && run.x + run.width <= right + 0.5 && run.y >= bottom - 0.5 && run.y <= top + 2 }
        .sort_by(&:x).map(&:text).join.delete(" ")
    end
  end
end
