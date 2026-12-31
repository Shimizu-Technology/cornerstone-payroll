# frozen_string_literal: true

module TaxPortal
  # "Your bill" on a published return in the Tax Client Portal (p2.57): the
  # fee, what's paid, what's left, when it's due and how to pay. Nothing else
  # about the fee ever leaves this class: no fee lines, discount or its
  # reason, payment list, receipt numbers or staff notes.
  #
  # There is a bill only when staff chose to show it (tax_returns.bill_shared)
  # and the acting link carries the taxpayer's own authority
  # (ActingLinkAuthority#taxpayer_decision). Everyone else, and every return
  # whose bill isn't shared, gets nil, with nothing to tell the two apart.
  #
  # TaxReturns::Bill decides the amounts, as it does for staff: an issued
  # invoice is the bill, and a voided one means there is none.
  #
  # Call it inside the portal scope.
  class BillPresenter
    def initialize(link:, tax_client:, returns:)
      @link = link
      @tax_client = tax_client
      @returns = returns
    end

    # The bill payload, or nil.
    def bill(tax_return)
      return unless tax_return.bill_shared && tax_return.portal_visible && allowed?
      bill = TaxReturns::Bill.for(tax_return, invoices: invoices)
      return if bill.voided?
      return { status: "waived" } if tax_return.payment_status == "waived" && !bill.invoice?
      return unless bill.fee_cents.positive?

      owed = bill.balance_cents.positive?
      bill.payload.except(:source).merge(status: status_for(bill), due_on: (bill.due_on&.iso8601 if owed),
        how_to_pay: (how_to_pay if owed))
    end

    private

    def allowed?
      return @allowed if defined?(@allowed)

      @allowed = @tax_client.present? && @tax_client.id == @link.tax_client_id &&
        ActingLinkAuthority.new(link: @link, tax_client: @tax_client).taxpayer_decision.allowed?
    end

    def status_for(bill)
      return "paid" unless bill.balance_cents.positive?

      bill.paid_cents.positive? ? "partially_paid" : "due"
    end

    def invoices
      @invoices ||= TaxReturns::Bill.invoices_for(@returns.select(&:bill_shared))
    end

    def how_to_pay
      return @how_to_pay if defined?(@how_to_pay)

      @how_to_pay = TaxPracticeSetting.portal_payment_instructions
    end
  end
end
