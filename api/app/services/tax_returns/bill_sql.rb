# frozen_string_literal: true

module TaxReturns
  # What a Tax return's client still owes, as SQL over tax_returns: the same
  # rule as TaxReturns::Bill, for the places that filter, count or list many
  # returns at once. It is the only place that rule is written in SQL.
  #
  # An issued linked invoice is the bill: its total, less payments that weren't
  # reversed and credits that weren't voided. With no invoice, or a draft or
  # voided one, the return's own fee and payments count. Invoices carry no row
  # level security, so they are read by the return's own link, organization
  # and Tax tag, as Bill.invoices_for does.
  module BillSql
    # The fee after line items and discount, never below zero, as stored. The
    # tax_returns_fee_line_items_check constraint keeps every amount_cents a
    # whole, non-negative number.
    FINAL_FEE = <<~SQL.squish.freeze
      GREATEST(tax_returns.base_fee_cents + COALESCE((SELECT SUM((item ->> 'amount_cents')::numeric)
        FROM jsonb_array_elements(tax_returns.fee_line_items) AS item), 0) - tax_returns.discount_amount_cents, 0)
    SQL

    INVOICE_PAID = <<~SQL.squish.freeze
      COALESCE((SELECT SUM(invoice_payments.amount) FROM invoice_payments
        WHERE invoice_payments.invoice_id = invoices.id AND invoice_payments.reversed_at IS NULL), 0)
    SQL
    INVOICE_CREDITS = <<~SQL.squish.freeze
      COALESCE((SELECT SUM(invoice_credit_notes.total_amount) FROM invoice_credit_notes
        WHERE invoice_credit_notes.invoice_id = invoices.id AND invoice_credit_notes.status <> 'voided'), 0)
    SQL
    INVOICE_BALANCE = "GREATEST(invoices.total_amount - #{INVOICE_PAID} - #{INVOICE_CREDITS}, 0)".freeze
    ISSUED_INVOICE = <<~SQL.squish.freeze
      FROM invoices WHERE invoices.id = tax_returns.linked_invoice_id
        AND invoices.organization_id = tax_returns.organization_id AND invoices.tax_practice_origin
        AND invoices.status NOT IN ('draft', 'voided')
    SQL

    # Whole cents still owed; never NULL.
    BALANCE_CENTS = <<~SQL.squish.freeze
      COALESCE((SELECT #{INVOICE_BALANCE} * 100 #{ISSUED_INVOICE}),
        CASE WHEN tax_returns.payment_status = 'waived' THEN 0
          ELSE GREATEST(#{FINAL_FEE} - tax_returns.amount_paid_cents, 0) END)::bigint
    SQL

    # The payment status that goes with that balance.
    PAYMENT_STATUS = <<~SQL.squish.freeze
      COALESCE((SELECT CASE WHEN #{INVOICE_BALANCE} = 0 THEN 'paid' WHEN #{INVOICE_PAID} > 0 THEN 'partially_paid'
        ELSE 'unpaid' END #{ISSUED_INVOICE}), tax_returns.payment_status)
    SQL

    # The same returns, each row carrying its bill for TaxReturnPayload.summary,
    # so a list never reads invoices one by one.
    def self.with_bill(scope)
      scope.select("tax_returns.*", Arel.sql("#{BALANCE_CENTS} AS bill_balance_cents"),
        Arel.sql("#{PAYMENT_STATUS} AS bill_payment_status"))
    end
  end
end
