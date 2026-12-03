# frozen_string_literal: true

module Parity
  module Extractors
    # Extracts canonical check entries directly from FirstHawaiianFourUpCheckGenerator
    # PDF bytes using pdf-reader and exact slot coordinate rectangles (no ActiveRecord).
    class FourUpCheckPdfExtractor
      include Parity::CanonicalSchema
      include PdfBoxText

      SLOT_COUNT = FirstHawaiianFourUpCheckGenerator::SLOT_COUNT
      SLOT_HEIGHT = FirstHawaiianFourUpCheckGenerator::SLOT_HEIGHT
      PAGE_HEIGHT = FirstHawaiianFourUpCheckGenerator::PAGE_HEIGHT
      PAGE_WIDTH = FirstHawaiianFourUpCheckGenerator::PAGE_WIDTH
      LAYOUT = FirstHawaiianFourUpCheckGenerator::DEFAULT_LAYOUT

      def extract(pdf_bytes)
        reader = PDF::Reader.new(StringIO.new(pdf_bytes))
        reader.pages.flat_map { |page| extract_page(page) }
      end

      def extract_page(page)
        large_runs = page.runs(merge: false).select { |run| run.font_size >= MAX_FONT_SIZE }
        preview_watermarked = large_runs.map(&:text).join.include?("PREVIEW")

        SLOT_COUNT.times.filter_map do |slot_index|
          slot_bottom = (PAGE_HEIGHT - SLOT_HEIGHT) - (slot_index * SLOT_HEIGHT)
          slot_top = slot_bottom + SLOT_HEIGHT

          face_payee = field_text(page, :check_face, :payee, slot_bottom)
          face_amount = field_text(page, :check_face, :amount, slot_bottom)
          next if face_payee.empty? && face_amount.empty?

          face_date = field_text(page, :check_face, :date, slot_bottom)
          face_memo = field_text(page, :check_face, :memo, slot_bottom)
          face_words = field_text(page, :check_face, :amount_words, slot_bottom)

          reg_date = field_text(page, :register, :date, slot_bottom)
          reg_payee = field_text(page, :register, :payee, slot_bottom)
          reg_memo = field_text(page, :register, :memo, slot_bottom)
          reg_amount = field_text(page, :register, :amount, slot_bottom)

          face_check_number = parse_check_number(face_memo)
          register_check_number = parse_check_number(reg_memo)
          slot_large_text = large_runs.select { |run| run.y >= slot_bottom && run.y <= slot_top }.map(&:text).join
          slot_voided = slot_large_text.include?("VOID")

          {
            slot: slot_index + 1,
            employee_name: face_payee,
            net_pay: money(face_amount),
            amount_words: face_words,
            memo: face_memo,
            dates: {
              pay_date: iso_date(face_date)
            },
            payment: check_number_fields(face_check_number),
            register: {
              employee_name: reg_payee,
              net_pay: money(reg_amount),
              pay_date: iso_date(reg_date),
              memo: reg_memo,
              payment: check_number_fields(register_check_number)
            },
            status: {
              voided: slot_voided,
              preview: preview_watermarked
            }
          }
        end
      end

      private

      def field_text(page, section, field, slot_bottom)
        cfg = LAYOUT.fetch(section).fetch(field)
        left = cfg.fetch(:x) - 2.0
        right = cfg.fetch(:x) + cfg.fetch(:width) + 4.0
        top = slot_bottom + cfg.fetch(:y) + 4.0
        bottom = top - 20.0
        text_in_box(page, [ left, bottom, right, top ]).squish
      end

      def parse_check_number(text)
        match = text.to_s.match(/Check\s*#\s*(\S.*?)\s*\z/i)
        match && match[1].presence
      end
    end
  end
end
