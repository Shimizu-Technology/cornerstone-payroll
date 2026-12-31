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
  # An issued invoice is the bill, so its live total, payments and credits are
  # shown. A draft or voided invoice isn't a bill yet: the return's own
  # amounts are. The two are never added together.
  #
  # Call it inside the portal scope. Invoices carry no row level security, so
  # they are read by the return's own linked_invoice_id, organization and tag.
  class BillPresenter
    # A bill the invoice has issued; a voided one is no longer owed.
    ISSUED_STATUSES = %w[open uncollectible].freeze

    def initialize(link:, tax_client:, returns:)
      @link = link
      @tax_client = tax_client
      @returns = returns
    end

    # The bill payload, or nil.
    def bill(tax_return)
      return unless tax_return.bill_shared && tax_return.portal_visible && allowed?
      return { status: "waived" } if tax_return.payment_status == "waived"

      amounts = invoice_amounts(tax_return) || return_amounts(tax_return)
      return unless amounts[:fee_cents].positive?

      owed = amounts[:balance_cents].positive?
      amounts.merge(status: status_for(amounts), due_on: (amounts[:due_on]&.iso8601 if owed),
        how_to_pay: (how_to_pay if owed))
    end

    private

    def allowed?
      return @allowed if defined?(@allowed)

      @allowed = @tax_client.present? && @tax_client.id == @link.tax_client_id &&
        ActingLinkAuthority.new(link: @link, tax_client: @tax_client).taxpayer_decision.allowed?
    end

    def status_for(amounts)
      return "paid" unless amounts[:balance_cents].positive?

      amounts[:paid_cents].positive? ? "partially_paid" : "due"
    end

    def return_amounts(tax_return)
      { fee_cents: tax_return.final_fee_cents, paid_cents: tax_return.amount_paid_cents.to_i, credit_cents: 0,
        balance_cents: tax_return.balance_due_cents, due_on: tax_return.bill_due_on }
    end

    def invoice_amounts(tax_return)
      invoice = invoices[tax_return.linked_invoice_id]
      return unless invoice

      { fee_cents: cents(invoice.total_amount), paid_cents: cents(invoice.amount_paid),
        credit_cents: cents(invoice.credit_total), balance_cents: cents(invoice.balance_due), due_on: invoice.due_date }
    end

    def invoices
      @invoices ||= Invoice.where(organization_id: @link.organization_id, tax_practice_origin: true,
        status: ISSUED_STATUSES, id: @returns.filter_map { |row| row.linked_invoice_id if row.bill_shared })
        .preload(:payments, :credit_notes).index_by(&:id)
    end

    def how_to_pay
      return @how_to_pay if defined?(@how_to_pay)

      @how_to_pay = TaxPracticeSetting.portal_payment_instructions
    end

    def cents(value)
      (BigDecimal(value.to_s) * 100).round.to_i
    end
  end
end
