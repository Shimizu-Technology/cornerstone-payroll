# frozen_string_literal: true

require "prawn"

module TaxReturns
  # The same public amounts as the portal, with the office's payment instructions.
  # Nothing from fee lines, payment notes or the tax form goes on the page.
  class BillPdf
    FILENAME = "tax-bill.pdf"

    def initialize(tax_return, organization:, bill: Bill.for(tax_return), created_at: Time.current)
      @tax_return = tax_return
      @organization = organization
      @bill = bill
      @created_at = created_at
      @settings = TaxPracticeSetting.current_for(organization)
    end

    def render
      pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: 48, info: { Title: "Tax bill", CreationDate: @created_at })
      pdf.text "Tax bill", size: 25, style: :bold
      pdf.move_down 14
      pdf.text(@settings.firm_display_name.presence || @organization.name, size: 15, style: :bold)
      pdf.text_box(firm_contact, at: [ 0, pdf.cursor - 5 ], width: pdf.bounds.width, height: 120,
        size: 11, overflow: :shrink_to_fit)
      pdf.move_down 135
      pdf.text_box("For: #{@tax_return.tax_client.display_name}", at: [ 0, pdf.cursor ], width: pdf.bounds.width,
        height: 42, size: 14, style: :bold, overflow: :shrink_to_fit)
      pdf.move_down 46
      pdf.text StageNoticeEmail.return_label(@tax_return).delete_prefix("your ").capitalize, size: 12
      pdf.move_down 18

      rows.each do |label, value|
        pdf.text "#{label}: #{value}", size: 13, style: label == "Still owed" ? :bold : :normal
        pdf.move_down 9
      end

      pdf.move_down 10
      pdf.text "How to pay", size: 13, style: :bold
      pdf.text_box(@settings.payment_instructions.presence || "Contact the office for payment instructions.",
        at: [ 0, pdf.cursor - 6 ], width: pdf.bounds.width, height: pdf.cursor - 35, size: 11, overflow: :shrink_to_fit)
      DemoPdfFooter.draw_prawn_footer(pdf, demo: @organization.demo?, text: TaxTransmittalPdfGenerator::DEMO_TEXT)
      pdf.render
    end

    private

    def firm_contact
      [ @settings.firm_address, @settings.firm_phone, @settings.firm_email, @settings.firm_hours ].compact_blank.join("\n")
    end

    def rows
      [
        [ "Fee", StageNoticeEmail.dollars(@bill.fee_cents) ],
        [ "Paid", StageNoticeEmail.dollars(@bill.paid_cents) ],
        [ "Still owed", StageNoticeEmail.dollars(@bill.balance_cents) ],
        [ "Pay by", @bill.due_on&.strftime("%B %-d, %Y") || "No date set" ]
      ]
    end
  end
end
