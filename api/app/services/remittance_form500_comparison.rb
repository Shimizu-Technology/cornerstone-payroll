# frozen_string_literal: true

class RemittanceForm500Comparison
  def self.call(ledger_paid_amount, filing)
    amount = filing.payment_amount if filing&.status.in?(%w[paid filed])
    state = if amount
      case amount <=> ledger_paid_amount.to_d
      when 1 then "form_500_higher"
      when -1 then "payroll_higher"
      else "matches"
      end
    elsif filing&.status.in?(%w[paid filed])
      "form_500_amount_unknown"
    elsif ledger_paid_amount.positive?
      "payroll_only"
    else
      "no_payment_record"
    end

    { state:, payroll_paid_amount: ledger_paid_amount, form_500_paid_amount: amount&.to_f, form_500_status: filing&.status }
  end
end
