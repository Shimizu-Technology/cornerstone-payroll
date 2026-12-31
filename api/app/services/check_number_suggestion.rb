# frozen_string_literal: true

# The check number a new paper payment is offered before it is saved: the
# first free number at or after the client's next check number, skipping
# numbers any check uses or that belong to voided and replaced checks. Saving
# never assigns a number the person didn't see; the form shows this one, and
# saving it moves the counter one past it, the same as automatic numbering.
class CheckNumberSuggestion
  # The suggestion the person saw is no longer the next free number (someone
  # used it, or the counter moved). Nothing was saved; the 409 body carries
  # the new suggestion so the form can ask again.
  class Changed < StandardError
    CODE = "check_number_suggestion_changed"

    attr_reader :seen, :suggested

    def initialize(seen:, suggested:)
      @seen = seen
      @suggested = suggested
      super("Check number #{seen} was just used or is no longer next. The next check number is now #{suggested}. " \
            "Nothing was saved. Review it and save again.")
    end

    def payload
      { code: CODE, error: message, seen_check_number: seen, suggested_check_number: suggested }
    end
  end

  WINDOW = 100

  def self.peek(company)
    peek_many(company, 1).first
  end

  # Suggestions are read-only. The number worksheet validates them again on save.
  def self.peek_many(company, count)
    number = company.next_check_number.to_i
    free = []
    while number <= NextCheckNumberAdvance::MAX_CHECK_NUMBER
      window_end = [ number + WINDOW - 1, NextCheckNumberAdvance::MAX_CHECK_NUMBER ].min
      taken = company.issued_check_numbers_in_range(number, window_end)
      (number..window_end).each do |candidate|
        candidate = candidate.to_s
        free << candidate unless taken.include?(candidate)
        return free if free.size == count
      end

      number = window_end + 1
    end
    []
  end

  # Where the client's next check number came from, for Check printing
  # setup: the highest number in use (and what uses it) and the last
  # recorded change to the counter. Who made that change and why come from
  # the audit log, so they are included only for staff who may read audit
  # history (`view_audit_history`); everyone else sees when and what changed.
  def self.source(company, include_audit_detail: false)
    highest = highest_used(company)
    conflict = highest && CheckNumberConflict.find(company:, number: highest.to_s)
    change = AuditLog.where(company_id: company.id, record_type: "Company", record_id: company.id,
      action: %w[checks#update_next_check_number checks#next_check_number_advanced])
      .order(created_at: :desc).first
    {
      highest_used_check_number: highest&.to_s,
      highest_used_description: conflict&.description,
      highest_used_link: conflict&.link_path && { path: conflict.link_path, label: conflict.link_label },
      # The number the next check number must stay above (issued, used or
      # retired), as UpdateCompanyNextCheckNumberService enforces it.
      highest_blocked_check_number: UpdateCompanyNextCheckNumberService.highest_blocked_number(company)&.to_s,
      last_change: change && {
        at: change.created_at,
        before: change.metadata&.dig("before_values", "next_check_number"),
        after: change.metadata&.dig("after_values", "next_check_number"),
        how: change.action == "checks#update_next_check_number" ? "set_in_check_printing_setup" : "confirmed_while_saving_a_check"
      }.merge(include_audit_detail ? { by: change.user&.name, reason: change.metadata&.dig("reason") } : {})
    }
  end

  def self.highest_used(company)
    [
      CheckNumberIdentity.maximum_numeric(PayrollItem.where(company_id: company.id), :check_number),
      CheckNumberIdentity.maximum_numeric(NonEmployeeCheck.where(company_id: company.id), :check_number)
    ].compact.max
  end
  private_class_method :highest_used

  # Moves the counter one past an accepted suggestion, under the caller's
  # check write lock, and audits the move.
  def self.accept!(company:, number:, actor:, request: nil, non_employee_check_id: nil)
    target = [ number.to_i + 1, NextCheckNumberAdvance::MAX_CHECK_NUMBER ].min
    before = company.next_check_number.to_i
    return if target <= before

    company.update!(next_check_number: target)
    AuditLog.record!(
      user: actor, organization_id: company.organization_id, company_id: company.id,
      action: "checks#next_check_number_advanced", record_type: "Company", record_id: company.id,
      subject_name: company.name,
      metadata: {
        changed_fields: [ "next_check_number" ],
        before_values: { "next_check_number" => before }, after_values: { "next_check_number" => target },
        next_check_number_before: before, next_check_number_after: target, direction: "raised", confirmed: true,
        reason: "Used the suggested check number #{number} on a payment",
        non_employee_check_id: non_employee_check_id
      }.compact,
      ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id,
      event_category: "activity"
    )
  end
end
