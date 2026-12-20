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
  # token binds an answer to this question: every match shown (its id,
  # number, status and saved version), the payment details they were found
  # for, the person asked, and a time it expires (TOKEN_TTL). "Create anyway"
  # counts only when it sends back the token of the question as it stands
  # now, so a match that arrives, goes or changes after the warning, a change
  # to the payment, another person's answer or an old one asks again instead
  # of saving.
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

  # How long an answer to the question stays good.
  TOKEN_TTL = 15.minutes

  def self.find(check)
    new(check).find
  end

  # Raises Found unless there is no match, or answer_token is a current
  # token this person was given for the current matches, as they are now,
  # and these payment details. Returns the matches the answer covered (empty
  # when there were none).
  def self.verify_answer!(check, answer_token:, user:, now: Time.current)
    finder = new(check)
    matches = finder.matches
    return [] if matches.empty?
    return matches if finder.answered?(answer_token, matches, user:, now:)

    raise Found.new(matches, token: finder.token(matches, user:, now:), asked_again: answer_token.present?)
  end

  def initialize(check)
    @check = check
  end

  # The most recent match.
  def find
    matches.first
  end

  # Every active match, most recent first. Read past the query cache: the
  # caller holds the check write lock, and a copy from before it could hide
  # a payment saved meanwhile.
  def matches
    ActiveRecord::Base.uncached { scope.order(created_at: :desc, id: :desc).to_a }
  end

  # "<expires at>.<signature>": the signature covers the details the matches
  # were found for, each match as it is now, the person asked and the expiry,
  # signed with the app secret so it can only come from a question this
  # server asked.
  def token(matches, user:, now: Time.current)
    expires_at = (now + TOKEN_TTL).to_i
    "#{expires_at}.#{signature(matches, user:, expires_at:)}"
  end

  # Whether answer_token is a token this person was given, not yet expired,
  # for these matches as they are now.
  def answered?(answer_token, matches, user:, now: Time.current)
    return false unless answer_token.is_a?(String)

    expires_at, given = answer_token.split(".", 2)
    return false unless expires_at.to_s.match?(/\A\d{1,12}\z/) && given.present?
    return false unless Integer(expires_at, 10) > now.to_i

    ActiveSupport::SecurityUtils.secure_compare(given, signature(matches, user:, expires_at: Integer(expires_at, 10)))
  end

  private

  def signature(matches, user:, expires_at:)
    facts = {
      check_id: check.id, company_id: check.company_id, check_type: check.check_type,
      amount: check.amount.to_d.round(2).to_s("F"), payment_period_type: check.payment_period_type,
      pay_period_id: check.pay_period_id, tax_year: check.tax_year, tax_quarter: check.tax_quarter,
      tax_month: check.tax_month, payee: normalized_payee, payment_date: payment_date.to_s,
      matches: matches.sort_by(&:id).map { |match|
        [ match.id, match.check_number.to_s, match.check_status, match.paid_at.present?, match.review_version ]
      },
      user_id: user&.id, expires_at: expires_at
    }
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "non_employee_check_duplicate:#{facts.to_json}")
  end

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

  # The candidate's date as payments are stored and compared: its own
  # payment date, else the day it was created (an edit of an older undated
  # payment keeps its own day), else today for a new one.
  def payment_date
    check.effective_payment_date
  end
end
