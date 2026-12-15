# frozen_string_literal: true

# Saving a check number at or past a client's next check number moves that
# automatic counter forward, and every later pay period starts from it. The
# move never happens silently: the person saving confirms the exact change,
# from the counter they last saw, and the change is audited.
#
# Callers hold CheckWriteLock with the company reloaded, and call confirm!
# only after their own validation, so real errors surface first.
class NextCheckNumberAdvance
  class ConfirmationRequired < StandardError
    CODE = "next_check_number_advance_confirmation_required"

    attr_reader :current_next_check_number, :proposed_next_check_number

    def initialize(current_next_check_number:, proposed_next_check_number:)
      @current_next_check_number = current_next_check_number
      @proposed_next_check_number = proposed_next_check_number
      super("Next check number will change from #{current_next_check_number} to #{proposed_next_check_number}. Confirm to save these check numbers.")
    end

    def payload
      {
        code: CODE,
        error: message,
        current_next_check_number: current_next_check_number,
        proposed_next_check_number: proposed_next_check_number
      }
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

  def initialize(company:, numbers:, confirm_next_check_number_advance: false, expected_next_check_number: nil, confirmed_next_check_number: nil)
    @company = company
    @numbers = Array(numbers)
    @confirmed = ActiveModel::Type::Boolean.new.cast(confirm_next_check_number_advance) == true
    @expected = whole_number(expected_next_check_number)
    @confirmed_number = whole_number(confirmed_next_check_number)
  end

  # The next check number these numbers move the counter to, by identity
  # (CheckNumberIdentity: "05001" is 5001), or nil when none reaches it.
  def proposed
    highest = numbers.filter_map { |number| CheckNumberIdentity.numeric(number)&.to_i }.max
    highest + 1 if highest && highest + 1 > company.next_check_number.to_i
  end

  def required?
    !proposed.nil?
  end

  # Raises unless the request confirmed this exact change from the counter
  # it holds now. A counter someone else moved since makes it ask again.
  def confirm!
    return unless required?
    return if confirmed && expected == company.next_check_number.to_i && (confirmed_number.nil? || confirmed_number == proposed)

    raise ConfirmationRequired.new(current_next_check_number: company.next_check_number.to_i, proposed_next_check_number: proposed)
  end

  # Moves the counter to the confirmed number and audits the change.
  def apply!(actor:, pay_period_id: nil, reason: nil, ip_address: nil, user_agent: nil, request_id: nil)
    confirm!
    target = proposed
    return unless target

    before = company.next_check_number.to_i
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

  attr_reader :company, :numbers, :confirmed, :expected, :confirmed_number

  def whole_number(value)
    text = value.to_s.strip
    text.match?(/\A\d+\z/) ? text.to_i : nil
  end
end
