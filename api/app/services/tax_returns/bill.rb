# frozen_string_literal: true

module TaxReturns
  # What a Tax return's client owes, in whole cents: the one calculation behind
  # the staff return page and the portal's "Your bill" (p2.57). Lists, filters
  # and counts use the same rule as SQL (TaxReturns::BillSql): change both.
  #
  # - source "invoice": an issued linked invoice is the bill, so its own total,
  #   payments, credits and balance count, and never the return's as well.
  # - source "voided_invoice": the linked invoice was voided, so nothing is
  #   billed. The amounts are the return's own, for staff to bill again.
  # - source "return": no invoice, or one still a draft. The return's own
  #   amounts count.
  #
  # credit_cents is what credit notes took off; overpaid_cents is money the
  # client paid beyond the bill. They are never the same money.
  Bill = Data.define(:source, :fee_cents, :paid_cents, :credit_cents, :overpaid_cents, :balance_cents, :due_on) do
    # Invoices carry no row level security, so they are read by the return's
    # own link, organization and Tax tag. { invoice id => invoice }
    def self.invoices_for(returns)
      ids = returns.filter_map(&:linked_invoice_id)
      return {} if ids.empty?

      Invoice.where(id: ids, organization_id: returns.map(&:organization_id).uniq, tax_practice_origin: true)
        .preload(:payments, :credit_notes).index_by(&:id)
    end

    def self.for(tax_return, invoices: invoices_for([ tax_return ]))
      invoice = invoices[tax_return.linked_invoice_id]
      return from_return(tax_return, source: "return") if invoice.nil? || invoice.draft?
      return from_return(tax_return, source: "voided_invoice") if invoice.voided?

      fee, paid, credit = [ invoice.total_amount, invoice.amount_paid, invoice.credit_total ].map { |amount| cents(amount) }
      new(source: "invoice", fee_cents: fee, paid_cents: paid, credit_cents: credit,
        overpaid_cents: (paid + credit - fee).clamp(0, paid), balance_cents: cents(invoice.balance_due), due_on: invoice.due_date)
    end

    def self.from_return(tax_return, source:)
      new(source: source, fee_cents: tax_return.final_fee_cents, paid_cents: tax_return.amount_paid_cents.to_i, credit_cents: 0,
        overpaid_cents: tax_return.credit_cents, balance_cents: tax_return.balance_due_cents, due_on: tax_return.bill_due_on)
    end

    def self.cents(value)
      (BigDecimal(value.to_s) * 100).round.to_i
    end

    def invoice? = source == "invoice"
    def voided? = source == "voided_invoice"

    # The return's own status, or the one the invoice's amounts give.
    def payment_status(tax_return)
      return tax_return.payment_status unless invoice?

      balance_cents.zero? ? "paid" : paid_cents.positive? ? "partially_paid" : "unpaid"
    end

    def payload = to_h.merge(due_on: due_on&.iso8601)
  end
end
