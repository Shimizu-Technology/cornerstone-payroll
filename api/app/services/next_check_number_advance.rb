# frozen_string_literal: true

# Saving a check number at or past a client's next check number moves that
# automatic counter forward, and every later pay period starts from it. The
# move never happens silently: the person saving confirms the exact change,
# from the counter they last saw, and the change is audited.
#
# Callers hold CheckWriteLock with the company reloaded, and call confirm!
# only after their own validation, so real errors surface first.
class NextCheckNumberAdvance
  # The highest check number the app supports. The counter stops here: saving
  # check 9,999,999 leaves the next check number at 9,999,999, never at an
  # unsupported 10,000,000.
  MAX_CHECK_NUMBER = 9_999_999
  # The only values that confirm a move. Anything else ("no", "false", "0",
  # {}, []) is not a confirmation.
  AFFIRMATIVE = [ true, "true", "1", 1 ].freeze

  # A save the person has not confirmed against the counter as it is now.
  # Nothing was written. The payload is the 409 body.
  class Conflict < StandardError
    attr_reader :current_next_check_number, :proposed_next_check_number

    def initialize(message, current_next_check_number:, proposed_next_check_number:)
      @current_next_check_number = current_next_check_number
      @proposed_next_check_number = proposed_next_check_number
      super(message)
    end

    def payload
      {
        code: self.class::CODE,
        error: message,
        current_next_check_number: current_next_check_number,
        proposed_next_check_number: proposed_next_check_number
      }
    end
  end

  # The save would move the counter; ask, with the numbers as they are now.
  class ConfirmationRequired < Conflict
    CODE = "next_check_number_advance_confirmation_required"

    def initialize(current_next_check_number:, proposed_next_check_number:)
      super("Next check number will change from #{current_next_check_number} to #{proposed_next_check_number}. Confirm to save these check numbers.",
        current_next_check_number: current_next_check_number, proposed_next_check_number: proposed_next_check_number)
    end
  end

  # The person confirmed a move from a counter someone else has since moved
  # past what this save needs. The save no longer moves it, but the person
  # decided against numbers that are gone, so it isn't saved either.
  class Changed < Conflict
    CODE = "next_check_number_changed"

    def initialize(current_next_check_number:)
      super("This client's next check number changed to #{current_next_check_number} before you confirmed. " \
            "Your check numbers were not saved—review the updated list and save again.",
        current_next_check_number: current_next_check_number, proposed_next_check_number: nil)
    end
  end

  # The confirmation a request carries, from its params.
  def self.confirmation_from(params)
    {
      confirm_next_check_number_advance: params[:confirm_next_check_number_advance],
      expected_next_check_number: params[:expected_next_check_number],
      confirmed_next_check_number: params[:confirmed_next_check_number]
    }
  end

  # Whether a request sent any confirmation at all, even an invalid one. A
  # submitted confirmation is always checked against the counter, even by a
  # save that turns out to change nothing.
  def self.confirmation_submitted?(confirm_next_check_number_advance: nil, expected_next_check_number: nil, confirmed_next_check_number: nil)
    [ confirm_next_check_number_advance, expected_next_check_number, confirmed_next_check_number ].any? { |value| !value.nil? && value != "" }
  end

  # A whole number greater than 0, given as an Integer or as digits only;
  # nil for anything else ("5005abc", "12.5", blanks, floats, hashes, arrays).
  def self.positive_integer(value)
    number = case value
    when Integer then value
    when String then value.to_i if value.match?(/\A\d+\z/)
    end
    number if number&.positive?
  end

  def initialize(company:, numbers:, confirm_next_check_number_advance: nil, expected_next_check_number: nil, confirmed_next_check_number: nil)
    @company = company
    @numbers = Array(numbers)
    @attempted = self.class.confirmation_submitted?(confirm_next_check_number_advance: confirm_next_check_number_advance,
      expected_next_check_number: expected_next_check_number, confirmed_next_check_number: confirmed_next_check_number)
    @confirmed = AFFIRMATIVE.any? { |value| value.eql?(confirm_next_check_number_advance) }
    @expected = self.class.positive_integer(expected_next_check_number)
    @confirmed_number = self.class.positive_integer(confirmed_next_check_number)
  end

  # The next check number these numbers move the counter to, by identity
  # (CheckNumberIdentity: "05001" is 5001) and never past MAX_CHECK_NUMBER,
  # or nil when none moves it.
  def proposed
    highest = numbers.filter_map { |number| CheckNumberIdentity.numeric(number)&.to_i }.max
    return unless highest

    target = [ highest + 1, MAX_CHECK_NUMBER ].min
    target if target > current
  end

  def required?
    !proposed.nil?
  end

  # Raises unless this save may go ahead: a move must be confirmed, exactly,
  # from the counter as it is now; and a confirmation made against a counter
  # that has since changed is refused even when no move is left to make.
  def confirm!
    stale = attempted && expected != current
    if required?
      return if confirmed && !stale && confirmed_number == proposed

      raise ConfirmationRequired.new(current_next_check_number: current, proposed_next_check_number: proposed)
    end
    raise Changed.new(current_next_check_number: current) if stale
  end

  # For a save that changes no check number: a confirmation it carries must
  # still have been made against the counter as it is now.
  def verify_current!
    raise Changed.new(current_next_check_number: current) if attempted && expected != current
  end

  # Moves the counter to the confirmed number and audits the change.
  def apply!(actor:, pay_period_id: nil, reason: nil, ip_address: nil, user_agent: nil, request_id: nil, non_employee_check_id: nil)
    confirm!
    target = proposed
    return unless target

    before = current
    company.update!(next_check_number: target)
    AuditLog.record!(
      user: actor,
      organization_id: company.organization_id,
      company_id: company.id,
      action: "checks#next_check_number_advanced",
      record_type: "Company",
      record_id: company.id,
      subject_name: company.name,
      metadata: {
        pay_period_id: pay_period_id,
        non_employee_check_id: non_employee_check_id,
        changed_fields: [ "next_check_number" ],
        before_values: { "next_check_number" => before },
        after_values: { "next_check_number" => target },
        next_check_number_before: before,
        next_check_number_after: target,
        direction: "raised",
        confirmed: true,
        reason: reason
      }.compact,
      ip_address: ip_address,
      user_agent: user_agent,
      request_id: request_id,
      event_category: "activity"
    )
  end

  private

  attr_reader :company, :numbers, :attempted, :confirmed, :expected, :confirmed_number

  def current
    company.next_check_number.to_i
  end
end
