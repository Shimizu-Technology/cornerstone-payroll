# frozen_string_literal: true

# Sets a client's next check number, forward or back down. The one rule: it
# must stay above every check number the client has issued, used or retired,
# compared by number identity (CheckNumberIdentity: "03005" is 3005). Numbers
# a check was only renumbered through are not a floor, so a mistaken
# renumber that was put back never blocks setting the counter back down.
class UpdateCompanyNextCheckNumberService
  class Error < StandardError; end

  # Someone changed the next check number after this person loaded it. Nothing
  # was written; the payload is the 409 body.
  class Changed < StandardError
    attr_reader :current_next_check_number

    def initialize(current_next_check_number:)
      @current_next_check_number = current_next_check_number
      super("Someone changed this client's next check number to #{current_next_check_number} while you were working. " \
            "Nothing was saved. Review the number, then update it again.")
    end

    def payload
      { code: "next_check_number_changed", error: message, current_next_check_number: current_next_check_number }
    end
  end

  MAX_CHECK_NUMBER = NextCheckNumberAdvance::MAX_CHECK_NUMBER
  # No starting number was sent at all (older callers). Anything sent,
  # blank and null included, must be a whole number.
  UNSET = Object.new.freeze

  # expected_next_check_number, when given, is the number the person started
  # from; the update goes ahead only if it is still the client's number.
  def initialize(company:, next_check_number:, actor:, expected_next_check_number: UNSET, ip_address: nil, user_agent: nil, request_id: nil)
    @company = company
    @raw_number = next_check_number
    @raw_expected = expected_next_check_number
    @actor = actor
    @ip_address = ip_address
    @user_agent = user_agent
    @request_id = request_id
  end

  # Returns { before:, after: }.
  def call
    new_number = parse_number!
    expected = parse_expected!
    ApplicationRecord.transaction do
      CheckWriteLock.lock!(company_id: company.id)
      company.reload
      before = company.next_check_number.to_i
      raise Changed.new(current_next_check_number: before) if expected && expected != before

      validate_floor!(new_number)
      if new_number != before
        company.update!(next_check_number: new_number)
        record_audit!(before, new_number)
      end
      { before: before, after: new_number }
    end
  end

  # The highest numeric identity among the client's issued and in-use check
  # numbers and its retired ones (voided, reprinted or replaced). Renumbered
  # history is left out on purpose. Check printing setup reads it too, so it
  # can say a number is too low before asking to confirm it.
  def self.highest_blocked_number(company)
    payroll_items = PayrollItem.where(company_id: company.id)
    [
      CheckNumberIdentity.maximum_numeric(payroll_items, :check_number),
      CheckNumberIdentity.maximum_numeric(NonEmployeeCheck.where(company_id: company.id), :check_number),
      CheckNumberIdentity.maximum_numeric(CheckEvent.where(company_id: company.id, event_type: "voided"), :check_number),
      CheckNumberIdentity.maximum_numeric(payroll_items, :reprint_of_check_number),
      CheckNumberIdentity.maximum_numeric(payroll_items, :replaced_check_number)
    ].compact.max
  end

  private

  attr_reader :company, :raw_number, :raw_expected, :actor, :ip_address, :user_agent, :request_id

  def parse_number!
    number = NextCheckNumberAdvance.positive_integer(raw_number.is_a?(String) ? raw_number.strip : raw_number)
    raise Error, "Enter the next check number as a whole number greater than 0, using digits only." unless number
    raise Error, "Next check number cannot exceed #{MAX_CHECK_NUMBER.to_fs(:delimited)}." if number > MAX_CHECK_NUMBER

    number
  end

  def parse_expected!
    return if raw_expected.equal?(UNSET)

    NextCheckNumberAdvance.positive_integer(raw_expected.is_a?(String) ? raw_expected.strip : raw_expected) ||
      raise(Error, "The next check number this change started from isn't a whole number. Reload the page and try again.")
  end

  def validate_floor!(new_number)
    highest = highest_blocked_number
    conflicts = company.check_number_conflicts([ new_number.to_s ])
    return unless (highest && new_number <= highest) || conflicts.any?

    floor = [ highest, new_number ].compact.max
    raise Error, "Next check number must be higher than the highest issued, used, or retired check number (#{floor}). Enter #{floor + 1} or higher."
  end

  def highest_blocked_number
    self.class.highest_blocked_number(company)
  end

  def record_audit!(before, after)
    AuditLog.record!(
      user: actor,
      organization_id: company.organization_id,
      company_id: company.id,
      action: "checks#update_next_check_number",
      record_type: "Company",
      record_id: company.id,
      subject_name: company.name,
      metadata: {
        changed_fields: [ "next_check_number" ],
        before_values: { "next_check_number" => before },
        after_values: { "next_check_number" => after },
        direction: after < before ? "lowered" : "raised"
      },
      ip_address: ip_address,
      user_agent: user_agent,
      request_id: request_id,
      event_category: "activity"
    )
  end
end
