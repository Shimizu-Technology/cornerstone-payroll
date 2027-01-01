# frozen_string_literal: true

module TaxReturns
  # Payments on one Tax return (p2.57). tax_returns.amount_paid_cents is always
  # the whole total. What it holds beyond the recorded payments is "Paid
  # before": what the return was already paid when payments began to be listed,
  # including every amount brought from the old Tax app.
  #
  #   total = paid before + payments recorded here
  #
  # A return with a linked invoice is paid on that invoice, and only there: its
  # total is copied from the invoice (TaxReturnInvoiceLinksController#sync_payment)
  # and nothing is recorded here, so no payment is ever counted twice.
  #
  # Every change needs the caller's open transaction. It locks the return, so
  # two people recording at once are both counted. The caller audits.
  class PaymentLedger
    # payment: the one already saved, when a resend doesn't match it.
    Refusal = Data.define(:code, :error, :fields, :payment)
    Recorded = Data.define(:payment, :repeated)

    DETAILS = %i[amount_cents received_on payment_method reference note].freeze
    ON_INVOICE = "This return has an invoice. Record payments on the invoice, not here."
    CLOSE_ON_INVOICE = "This return has an invoice. Record the payment on the invoice, then close the return by moving it to your finished stage."

    attr_reader :tax_return

    def initialize(tax_return)
      @tax_return = tax_return
    end

    def payments
      @payments ||= TaxReturnPayment.uncached do
        TaxReturnPayment.where(organization_id: tax_return.organization_id, tax_return_id: tax_return.id)
          .includes(:recorded_by, :removed_by).newest_first.to_a
      end
    end

    def recorded_cents
      payments.reject(&:removed?).sum(&:amount_cents)
    end

    def paid_before_cents
      [ tax_return.amount_paid_cents.to_i - recorded_cents, 0 ].max
    end

    # A Recorded payment, or a Refusal. The same request_key sent again (a
    # retry after a lost response) returns the payment it already made. If the
    # details changed in between, or that payment was since removed, the
    # Refusal says what was saved instead. expected_balance, when given, is
    # what the person saw as still owed: a payment somebody else recorded
    # meanwhile is never taken a second time without a look.
    def record(attributes, actor:, expected_balance: nil)
      lock!
      payment = TaxReturnPayment.new(attributes.merge(organization_id: tax_return.organization_id, tax_return: tax_return,
        tax_client_id: tax_return.tax_client_id, recorded_by: actor))
      valid = payment.valid?
      earlier = payments.find { |row| row.request_key == payment.request_key }
      return resent(earlier, payment) if earlier
      return on_invoice if tax_return.linked_invoice_id
      if tax_return.payment_status == "waived"
        return refuse("payment_fee_waived", "The fee on this return is waived. Turn the waiver off before you record a payment.")
      end

      return invalid(payment) unless valid
      unless expected_balance.nil? || expected_balance == tax_return.balance_due_cents
        return refuse("payment_balance_changed", "What’s owed changed while you had this open: it’s #{dollars(tax_return.balance_due_cents)} now.")
      end

      before = paid_before_cents
      if before + recorded_cents + payment.amount_cents > TaxReturn::MAX_CENTS
        return refuse("payment_invalid", "That is more than one return can hold.", %w[amount_cents])
      end

      payment.save!
      settle!(before)
      Recorded.new(payment: payment, repeated: false)
    end

    # The removed payment, or a Refusal. The line stays in the list.
    def remove(id, reason:, actor:)
      lock!
      payment = payments.find { |row| row.id == id }
      return refuse("payment_missing", "That payment isn't on this return.") unless payment
      return payment if payment.removed?

      reason = reason.is_a?(String) ? reason.strip : ""
      return refuse("payment_reason_required", "Say why you're removing it.", %w[reason]) unless reason.length.between?(1, 500)

      before = paid_before_cents
      payment.update!(removed_at: Time.current, removed_by: actor, removal_reason: reason)
      settle!(before)
      payment
    end

    # Corrects "Paid before". expected is the amount the person was looking at,
    # so a correction never lands on a figure that has moved. nil, or a Refusal.
    def correct_paid_before(cents, expected:)
      lock!
      return on_invoice if tax_return.linked_invoice_id
      unless cents.is_a?(Integer) && cents.between?(0, TaxReturn::MAX_CENTS - recorded_cents)
        return refuse("payment_invalid", "Enter an amount from 0.", %w[paid_before_cents])
      end
      unless expected == paid_before_cents
        return refuse("payment_changed", "This amount changed while you had it open. Check it and try again.", %w[paid_before_cents])
      end

      settle!(cents)
      nil
    end

    private

    def lock!
      raise ArgumentError, "Payments need an open transaction" unless TaxReturn.connection.transaction_open?

      tax_return.lock!
      @payments = nil
    end

    # Writes the total; TaxReturn derives the payment status from it. The paid
    # date is the last recorded payment's day, not the day it was typed in.
    def settle!(before)
      @payments = nil
      last_day = payments.reject(&:removed?).map(&:received_on).max
      tax_return.amount_paid_cents = before + recorded_cents
      tax_return.paid_at = last_day.in_time_zone if last_day
      tax_return.save!
    end

    def resent(saved, sent)
      amount = dollars(saved.amount_cents)
      if saved.removed?
        return refuse("payment_already_removed", "#{amount} was recorded and then removed. Close this and record it again.", payment: saved)
      end
      return Recorded.new(payment: saved, repeated: true) if DETAILS.all? { |field| saved[field] == sent[field] }

      refuse("payment_already_recorded", "#{amount} was already recorded. Remove it to change it.", payment: saved)
    end

    def dollars(cents)
      ActiveSupport::NumberHelper.number_to_currency(BigDecimal(cents) / 100)
    end

    def on_invoice
      refuse("payment_on_invoice", ON_INVOICE)
    end

    def invalid(payment)
      messages = { amount_cents: "Enter an amount above 0.", payment_method: "Choose how it was paid.",
        received_on: "Enter the day it was paid. It can't be in the future.",
        reference: "Keep the receipt or check number under 100 characters.", note: "Keep the note under 500 characters." }
      fields = payment.errors.attribute_names
      refuse("payment_invalid", fields.filter_map { |field| messages[field] }.first || "The payment couldn't be recorded.",
        fields.map(&:to_s).uniq.sort)
    end

    def refuse(code, error, fields = nil, payment: nil)
      Refusal.new(code: code, error: error, fields: fields, payment: payment)
    end
  end
end
