# frozen_string_literal: true

require "prawn"

module TaxReturns
  # The same public amounts as the portal, with the office's payment instructions.
  # Nothing from fee lines, payment notes or the tax form goes on the page.
  class BillPdf
    class RenderError < StandardError; end

    FILENAME = "your-bill.pdf"

    def initialize(tax_return, organization:, bill: Bill.for(tax_return), created_at: Time.current)
      @tax_return = tax_return
      @organization = organization
      @bill = bill
      @created_at = created_at
      @settings = TaxPracticeSetting.current_for(organization)
    end

    def render
      pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: 48, info: { Title: "Your bill", CreationDate: @created_at })
      pdf.text "Your bill", size: 25, style: :bold
      pdf.move_down 16
      pdf.text(@settings.firm_display_name.presence || @organization.name, size: 15, style: :bold)
      if firm_contact.present?
        pdf.move_down 5
        pdf.text firm_contact, size: 11, leading: 3
      end
      pdf.move_down 18
      pdf.text "For: #{@tax_return.tax_client.spoken_name}", size: 14, style: :bold
      pdf.move_down 4
      pdf.text return_label, size: 12
      pdf.move_down 18

      rows.each do |label, value|
        pdf.text [ label, value ].compact.join(": "), size: 13, style: label == "Still owed" ? :bold : :normal
        pdf.move_down 9
      end

      if @bill.balance_cents.positive?
        # The same words as the portal, so nobody takes the fee for what they owe the tax office.
        pdf.text "This is our fee for #{TaxPortal::ReturnPresenter::Words.for(@tax_return).fee_for}. It isn’t your tax.", size: 11
        pdf.start_new_page if pdf.cursor < 52
        pdf.move_down 10
        pdf.text "How to pay", size: 13, style: :bold
        pdf.move_down 6
        pdf.text(@settings.payment_instructions.presence || "Contact the office for payment instructions.", size: 11, leading: 3)
      end
      DemoPdfFooter.draw_prawn_footer(pdf, demo: @organization.demo?, font_size: 9, text: TaxTransmittalPdfGenerator::DEMO_TEXT)
      pdf.render
    rescue StandardError => error
      PayrollTelemetry.log(:warn, "tax_bill_pdf_render_failed", tax_return_id: @tax_return.id, error_class: error.class.name)
      raise RenderError, "Bill PDF could not be rendered", cause: nil
    end

    private

    def firm_contact
      [ @settings.firm_address, @settings.firm_phone, @settings.firm_email, @settings.firm_hours ].compact_blank.join("\n")
    end

    def return_label
      return @tax_return.display_form_type if @tax_return.notice?

      StageNoticeEmail.return_label(@tax_return).delete_prefix("your ").capitalize
    end

    def rows
      return [ [ "Fee waived", nil ] ] if @bill.payment_status(@tax_return) == "waived"

      amounts = [
        [ "Fee", StageNoticeEmail.dollars(@bill.fee_cents) ],
        [ "Paid", StageNoticeEmail.dollars(@bill.paid_cents) ],
        [ "Still owed", StageNoticeEmail.dollars(@bill.balance_cents) ]
      ]
      amounts << [ "Pay by", @bill.due_on.strftime("%B %-d, %Y") ] if @bill.due_on && @bill.balance_cents.positive?
      amounts
    end
  end
end
