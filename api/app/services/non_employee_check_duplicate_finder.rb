# frozen_string_literal: true

# Finds an active payment (not voided, not superseded) that a new payment
# looks like a second copy of, so the form can ask before creating it:
# same company, type, tax period (the same month, quarter, year or pay
# period) and amount. A payment with no tax period matches on type, payee
# (case and spacing ignored), amount and payment date. Checked on the
# server, over every payment, so a list page can't hide the match.
class NonEmployeeCheckDuplicateFinder
  # A possible duplicate the person hasn't answered, or answered about other
  # matches or other payment details. Nothing was saved.
  #
  # token binds an answer to this question: the ids of every match shown and
  # the payment details they were found for. "Create anyway" counts only when
  # it sends back the token of the question as it stands now, so a match that
  # arrives (or goes) after the warning, or a change to the payment, asks
  # again instead of saving.
  class Found < StandardError
    CODE = "possible_duplicate_payment"
    ASKED_AGAIN_PREFIX = "The possible duplicates changed since you answered. Nothing was saved. "

    attr_reader :existing, :matches, :token, :asked_again

    def initialize(matches, token:, asked_again: false)
      @matches = Array(matches)
      @existing = @matches.first
      @token = token
      @asked_again = asked_again
      number = existing.check_number.present? ? " (##{existing.check_number})" : ""
      others = @matches.size > 1 ? " #{@matches.size - 1} more like it #{@matches.size == 2 ? 'exists' : 'exist'}." : ""
      super("#{asked_again ? ASKED_AGAIN_PREFIX : ''}A #{CheckNumberConflict.payment_label(existing)} for #{format_amount(existing.amount)} already exists#{number}.#{others}")
    end

    def payload
      {
        code: CODE,
        error: message,
        asked_again: asked_again,
        duplicate_token: token,
        existing: match_payload(existing),
        matches: matches.map { |match| match_payload(match) }
      }
    end

    private

    def match_payload(match)
      {
        id: match.id,
        check_number: match.check_number,
        description: CheckNumberConflict.payment_label(match),
        amount: match.amount.to_d.round(2).to_s("F"),
        payment_date: match.effective_payment_date,
        status: match.check_status,
        link: { path: CheckNumberConflict.payment_path(match), label: "Open it" }
      }
    end

    def format_amount(amount)
      "$#{ActiveSupport::NumberHelper.number_to_delimited(format('%.2f', amount.to_d))}"
    end
  end

  # Fields a payment is matched on. An edit that changes none of them can't
  # make a new duplicate, so it isn't asked.
  MATCH_FIELDS = %w[
    check_type amount payment_period_type pay_period_id tax_year tax_quarter tax_month payable_to payment_date
  ].freeze

  def self.find(check)
    new(check).find
  end

  # Raises Found unless there is no match, or answer_token is the token of
  # the current matches for these payment details. Returns the matches the
  # answer covered (empty when there were none).
  def self.verify_answer!(check, answer_token:)
    finder = new(check)
    matches = finder.matches
    return [] if matches.empty?

    token = finder.token(matches)
    return matches if answer_token.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(answer_token, token)

    raise Found.new(matches, token:, asked_again: answer_token.present?)
  end

  def initialize(check)
    @check = check
  end

  # The most recent match.
  def find
    matches.first
  end

  # Every active match, most recent first.
  def matches
    scope.order(created_at: :desc, id: :desc).to_a
  end

  # A digest of the match ids and the details they were found for, signed
  # with the app secret so it can only come from a question this server asked.
  def token(matches)
    facts = {
      check_id: check.id, company_id: check.company_id, check_type: check.check_type,
      amount: check.amount.to_d.round(2).to_s("F"), payment_period_type: check.payment_period_type,
      pay_period_id: check.pay_period_id, tax_year: check.tax_year, tax_quarter: check.tax_quarter,
      tax_month: check.tax_month, payee: normalized_payee, payment_date: payment_date.to_s,
      match_ids: matches.map(&:id).sort
    }
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "non_employee_check_duplicate:#{facts.to_json}")
  end

  private

  def scope
    relation = NonEmployeeCheck.active.where(company_id: check.company_id, check_type: check.check_type, amount: check.amount.to_d.round(2))
    relation = relation.where.not(id: check.id) if check.persisted?

    case check.payment_period_type
    when "pay_period" then relation.where(pay_period_id: check.pay_period_id)
    when "month" then relation.where(payment_period_type: "month", tax_year: check.tax_year, tax_month: check.tax_month)
    when "quarter" then relation.where(payment_period_type: "quarter", tax_year: check.tax_year, tax_quarter: check.tax_quarter)
    when "year" then relation.where(payment_period_type: "year", tax_year: check.tax_year)
    else
      relation.where(payment_period_type: "none")
        .where("LOWER(BTRIM(REGEXP_REPLACE(payable_to, '\\s+', ' ', 'g'))) = ?", normalized_payee)
        .where(<<~SQL.squish, payment_date)
          COALESCE(payment_date, (created_at AT TIME ZONE 'UTC' AT TIME ZONE 'Pacific/Guam')::date) = ?
        SQL
    end
  end

  attr_reader :check

  def normalized_payee
    check.payable_to.to_s.strip.gsub(/\s+/, " ").downcase
  end

  def payment_date
    check.payment_date || PayrollBusinessClock.today
  end
end
