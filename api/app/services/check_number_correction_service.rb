# frozen_string_literal: true

class CheckNumberCorrectionService
  class Error < StandardError; end
  # Saving would move the client's next check number forward unconfirmed,
  # or was confirmed against a next check number that has since changed.
  NextCheckNumberAdvanceConfirmationRequired = NextCheckNumberAdvance::ConfirmationRequired
  NextCheckNumberChanged = NextCheckNumberAdvance::Changed

  attr_reader :payroll_item, :new_check_number, :actor, :ip_address, :reason

  def initialize(payroll_item:, new_check_number:, actor:, ip_address: nil, reason: nil,
                 confirm_next_check_number_advance: nil, expected_next_check_number: nil, confirmed_next_check_number: nil)
    @payroll_item = payroll_item
    @new_check_number = normalize_check_number(new_check_number)
    @actor = actor
    @ip_address = ip_address
    @reason = reason.to_s.strip.presence
    @advance_confirmation = {
      confirm_next_check_number_advance: confirm_next_check_number_advance,
      expected_next_check_number: expected_next_check_number,
      confirmed_next_check_number: confirmed_next_check_number
    }
  end

  def call
    validate_state!

    old_check_number = payroll_item.check_number.to_s
    unchanged = old_check_number == new_check_number
    # Nothing to write; but a confirmation that came with it is checked under the lock first.
    return payroll_item if unchanged && !NextCheckNumberAdvance.confirmation_submitted?(**@advance_confirmation)

    ApplicationRecord.transaction do
      CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ pay_period.id ])
      company.reload
      payroll_item.lock!
      # The number this correction was asked from must still be the check's
      # number now that it is locked; a reissue or another correction in
      # between would make the audit trail name the wrong number.
      unless payroll_item.check_number.to_s == old_check_number
        raise Error, "This check's number changed to ##{payroll_item.check_number} since it was opened. Refresh and try again."
      end

      advance = NextCheckNumberAdvance.new(company: company, numbers: [ new_check_number ], **@advance_confirmation)
      # The check already has this number. A confirmation sent anyway must
      # still be current, or the person decided against numbers that are gone.
      next advance.verify_current! if unchanged

      validate_state!
      Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.refuse_renumbering!(payroll_item, error_class: Error)
      validate_uniqueness!
      # Only once the number is valid: moving the next check number forward
      # needs this exact change confirmed, or nothing is written.
      advance.confirm!

      payroll_item.update!(check_number: new_check_number)
      advance.apply!(actor: actor, pay_period_id: pay_period.id, reason: reason, ip_address: ip_address)

      payroll_item.check_events.create!(
        user: actor,
        event_type: "renumbered",
        check_number: new_check_number,
        reason: audit_reason(old_check_number),
        ip_address: ip_address
      )

      sync_transmittal!(old_check_number)
      sync_signoff_sheet!(old_check_number)
      record_audit!(old_check_number)
    end

    payroll_item.reload
  rescue ActiveRecord::RecordNotUnique
    raise Error, "Check number #{new_check_number} is already in use for this company"
  end

  private

  def validate_state!
    raise Error, "Check number is required" if new_check_number.blank?
    raise Error, "Check number must be numeric" unless new_check_number.match?(/\A\d+\z/)
    raise Error, "Check number must be greater than 0" if new_check_number.to_i < 1
    raise Error, "Check number cannot exceed 9,999,999" if new_check_number.to_i > 9_999_999
    raise Error, "Check number corrections are only available for committed pay periods" unless pay_period.committed?
    raise Error, "Cannot change the number on a voided check" if payroll_item.voided?
    raise Error, "This payroll check is linked to a duplicate software record and cannot be renumbered" if payroll_item.duplicate_check_linked?
    if %w[issued cleared replacement_required].include?(CheckReconciliationStatus.for(payroll_item))
      raise Error, "Check numbers cannot be changed after a check is issued or enters reconciliation"
    end
    raise Error, "No check number assigned to this payroll item" if payroll_item.check_number.blank?
  end

  # By number identity (CheckNumberIdentity): a padded copy of a used or
  # retired number is the same number.
  def validate_uniqueness!
    case company.check_number_conflicts([ new_check_number ], excluding_payroll_item_ids: [ payroll_item.id ])[new_check_number]
    when :retired then raise Error, Company.retired_check_number_message(new_check_number)
    when :payroll then raise Error, "Check number #{new_check_number} is already used by another payroll check"
    when :standalone then raise Error, "Check number #{new_check_number} is already used by a non-employee check"
    end
  end

  def sync_transmittal!(old_check_number)
    transmittal = pay_period.transmittal
    return unless transmittal

    payroll_numbers = synced_payroll_check_numbers(transmittal, old_check_number)
    numbers = sorted_check_numbers(payroll_numbers + non_employee_check_numbers.map(&:to_s))
    transmittal.update!(
      check_number_first: numbers.first,
      check_number_last: numbers.last,
      payroll_check_numbers: payroll_numbers,
      non_employee_check_numbers: synced_non_employee_check_numbers(transmittal)
    )
  end

  def sync_signoff_sheet!(old_check_number)
    sheet = pay_period.check_signoff_sheet
    return unless sheet

    name = "#{payroll_item.employee.last_name}, #{payroll_item.employee.first_name}"
    updated = false
    entries = Array(sheet.entries).map do |entry|
      normalized = entry.stringify_keys
      if normalized["name"].to_s == name && normalized["check_number"].to_s == old_check_number
        updated = true
        normalized.merge("check_number" => new_check_number)
      else
        normalized
      end
    end

    sheet.update!(entries: entries) if updated
  end

  def synced_payroll_check_numbers(transmittal, old_check_number)
    if transmittal.payroll_check_numbers.nil?
      return sorted_check_numbers(payroll_check_numbers.map(&:to_s))
    end

    Array(transmittal.payroll_check_numbers).map do |number|
      number.to_s == old_check_number.to_s ? new_check_number : number
    end
  end

  def sorted_check_numbers(numbers)
    numbers.sort_by { |number| [ number.match?(/\A\d+\z/) ? 0 : 1, number.to_i, number ] }
  end

  def payroll_check_numbers
    pay_period.payroll_items
      .not_voided
      .where.not(check_number: nil)
      .pluck(:check_number)
  end

  def non_employee_check_numbers
    pay_period.non_employee_checks
      .active.without_catch_ups
      .where.not(check_number: nil)
      .pluck(:check_number)
  end

  def synced_non_employee_check_numbers(transmittal)
    numbers = (transmittal.non_employee_check_numbers || {}).stringify_keys
    pay_period.non_employee_checks.active.includes(:current_catch_up).find_each do |check|
      if check.check_number.present? && !check.caught_up?
        numbers[check.id.to_s] = check.check_number
      else
        numbers.delete(check.id.to_s)
      end
    end
    numbers
  end

  def audit_reason(old_check_number)
    base = "Check number changed from #{old_check_number} to #{new_check_number}"
    reason.present? ? "#{base}: #{reason}" : base
  end

  def record_audit!(old_check_number)
    AuditLog.record!(
      user: actor,
      organization_id: company.organization_id,
      company_id: company.id,
      action: "checks#check_number_updated",
      record_type: "checks",
      record_id: payroll_item.id,
      subject_name: payroll_item.employee&.full_name,
      metadata: {
        pay_period_id: payroll_item.pay_period_id,
        changed_fields: [ "check_number" ],
        before_values: { "check_number" => old_check_number },
        after_values: { "check_number" => new_check_number },
        reason: reason
      }.compact,
      ip_address: ip_address,
      event_category: "activity"
    )
  end

  def normalize_check_number(value)
    value.to_s.strip.presence
  end

  def pay_period
    payroll_item.pay_period
  end

  def company
    pay_period.company
  end
end
