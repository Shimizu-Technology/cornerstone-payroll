# frozen_string_literal: true

class PayrollTimeAllocation < ApplicationRecord
  SOURCES = DailyTimeRecord::PAYABLE_SOURCES
  LEDGER_KEYS = DailyTimeRecord::PAYABLE_LEDGER_KEYS
  # Applied Payroll time (p2.11) points at the exact native day revision.
  NATIVE_CLOCK = DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY

  belongs_to :company
  belongs_to :employee
  belongs_to :payroll_item
  belongs_to :daily_time_record

  validates :work_date, presence: true
  validates :source, inclusion: { in: SOURCES + [ NATIVE_CLOCK ] }
  validates :ledger_key, inclusion: { in: LEDGER_KEYS + [ NATIVE_CLOCK ] }
  validates :scheduled_hours, :regular_hours, :overtime_hours, :pto_hours, :holiday_hours,
            numericality: { greater_than_or_equal_to: 0 }
  validate :relations_are_consistent
  validate :native_clock_is_applied_payroll_time

  scope :native_clock, -> { where(ledger_key: NATIVE_CLOCK) }

  private

  def relations_are_consistent
    errors.add(:company, "must match the payroll item") if payroll_item && payroll_item.company_id != company_id
    errors.add(:employee, "must match the payroll item") if payroll_item && payroll_item.employee_id != employee_id
    if daily_time_record && (daily_time_record.employee_id != employee_id || daily_time_record.work_date != work_date)
      errors.add(:daily_time_record, "must match the employee and work date")
    end
  end

  def native_clock_is_applied_payroll_time
    native = [ ledger_key, source ].include?(NATIVE_CLOCK)
    return unless native || daily_time_record&.native_clock?
    return if ledger_key == NATIVE_CLOCK && source == NATIVE_CLOCK && daily_time_record&.native_clock? &&
      payroll_item&.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY

    errors.add(:base, "Native clock time can be paid only through applied Payroll time")
  end
end
