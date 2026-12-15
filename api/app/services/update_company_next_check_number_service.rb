# frozen_string_literal: true

# Sets a client's next check number, forward or back down. The one rule: it
# must stay above every check number the client has issued, used or retired,
# compared by number identity (CheckNumberIdentity: "03005" is 3005). Numbers
# a check was only renumbered through are not a floor, so a mistaken
# renumber that was put back never blocks setting the counter back down.
class UpdateCompanyNextCheckNumberService
  class Error < StandardError; end

  MAX_CHECK_NUMBER = 9_999_999

  def initialize(company:, next_check_number:, actor:, ip_address: nil, user_agent: nil, request_id: nil)
    @company = company
    @raw_number = next_check_number
    @actor = actor
    @ip_address = ip_address
    @user_agent = user_agent
    @request_id = request_id
  end

  # Returns { before:, after: }.
  def call
    new_number = parse_number!
    ApplicationRecord.transaction do
      CheckWriteLock.lock!(company_id: company.id)
      company.reload
      before = company.next_check_number.to_i
      validate_floor!(new_number)
      if new_number != before
        company.update!(next_check_number: new_number)
        record_audit!(before, new_number)
      end
      { before: before, after: new_number }
    end
  end

  private

  attr_reader :company, :raw_number, :actor, :ip_address, :user_agent, :request_id

  def parse_number!
    text = raw_number.to_s.strip
    raise Error, "Enter the next check number using whole numbers only." unless text.match?(/\A\d+\z/)

    number = text.to_i
    raise Error, "Next check number must be greater than 0." if number < 1
    raise Error, "Next check number cannot exceed #{MAX_CHECK_NUMBER.to_fs(:delimited)}." if number > MAX_CHECK_NUMBER

    number
  end

  def validate_floor!(new_number)
    highest = highest_blocked_number
    conflicts = company.check_number_conflicts([ new_number.to_s ])
    return unless (highest && new_number <= highest) || conflicts.any?

    floor = [ highest, new_number ].compact.max
    raise Error, "Next check number must be higher than the highest issued, used, or retired check number (#{floor}). Enter #{floor + 1} or higher."
  end

  # The highest numeric identity among the client's issued and in-use check
  # numbers and its retired ones (voided, reprinted or replaced). Renumbered
  # history is left out on purpose.
  def highest_blocked_number
    payroll_items = PayrollItem.where(company_id: company.id)
    [
      highest_numeric(payroll_items, :check_number),
      highest_numeric(NonEmployeeCheck.where(company_id: company.id), :check_number),
      highest_numeric(CheckEvent.where(company_id: company.id, event_type: "voided"), :check_number),
      highest_numeric(payroll_items, :reprint_of_check_number),
      highest_numeric(payroll_items, :replaced_check_number)
    ].compact.max
  end

  def highest_numeric(scope, column)
    identity = CheckNumberIdentity.expression(scope, column)
    all_digits = Arel::Nodes::Regexp.new(identity, Arel::Nodes.build_quoted("^[0-9]+$"))
    scope.where(all_digits).maximum(Arel::Nodes::NamedFunction.new("CAST", [ identity.as("numeric") ]))&.to_i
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
