# frozen_string_literal: true

# Finds an active payment (not voided, not superseded) that a new payment
# looks like a second copy of, so the form can ask before creating it:
# same company, type, tax period (the same month, quarter, year or pay
# period) and amount. A payment with no tax period matches on type, payee
# (case and spacing ignored), amount and payment date. Checked on the
# server, over every payment, so a list page can't hide the match.
class NonEmployeeCheckDuplicateFinder
  # A possible duplicate the person hasn't answered. Nothing was saved.
  class Found < StandardError
    CODE = "possible_duplicate_payment"

    attr_reader :existing

    def initialize(existing)
      @existing = existing
      number = existing.check_number.present? ? " (##{existing.check_number})" : ""
      super("A #{CheckNumberConflict.payment_label(existing)} for #{format_amount(existing.amount)} already exists#{number}.")
    end

    def payload
      {
        code: CODE,
        error: message,
        existing: {
          id: existing.id,
          check_number: existing.check_number,
          description: CheckNumberConflict.payment_label(existing),
          amount: existing.amount.to_d.round(2).to_s("F"),
          payment_date: existing.effective_payment_date,
          status: existing.check_status,
          link: { path: CheckNumberConflict.payment_path(existing), label: "Open it" }
        }
      }
    end

    private

    def format_amount(amount)
      "$#{ActiveSupport::NumberHelper.number_to_delimited(format('%.2f', amount.to_d))}"
    end
  end

  def self.find(check)
    new(check).find
  end

  def initialize(check)
    @check = check
  end

  def find
    scope = NonEmployeeCheck.active.where(company_id: check.company_id, check_type: check.check_type, amount: check.amount.to_d.round(2))
    scope = scope.where.not(id: check.id) if check.persisted?

    scope = case check.payment_period_type
    when "pay_period" then scope.where(pay_period_id: check.pay_period_id)
    when "month" then scope.where(payment_period_type: "month", tax_year: check.tax_year, tax_month: check.tax_month)
    when "quarter" then scope.where(payment_period_type: "quarter", tax_year: check.tax_year, tax_quarter: check.tax_quarter)
    when "year" then scope.where(payment_period_type: "year", tax_year: check.tax_year)
    else
      scope.where(payment_period_type: "none")
        .where("LOWER(REGEXP_REPLACE(BTRIM(payable_to), '\\s+', ' ', 'g')) = ?", normalized_payee)
        .where(<<~SQL.squish, payment_date)
          COALESCE(payment_date, (created_at AT TIME ZONE 'UTC' AT TIME ZONE 'Pacific/Guam')::date) = ?
        SQL
    end
    scope.order(created_at: :desc).first
  end

  private

  attr_reader :check

  def normalized_payee
    check.payable_to.to_s.strip.gsub(/\s+/, " ").downcase
  end

  def payment_date
    check.payment_date || PayrollBusinessClock.today
  end
end
