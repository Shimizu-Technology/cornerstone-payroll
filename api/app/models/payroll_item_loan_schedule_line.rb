# frozen_string_literal: true

# Calculation output for one paycheck and one scheduled loan
# (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.2, §5): which payday this is for
# the loan, what was due, carried and taken. Rebuilt on every calculation and
# frozen once the run is approved, like payroll_item_deductions. Stubs read
# the frozen line, so a posted stub never changes later.
class PayrollItemLoanScheduleLine < ApplicationRecord
  include CompanyFromParent

  SLOT_STATUSES = %w[scheduled not_scheduled collect_only needs_review blocked].freeze
  BLOCKED_REASONS = %w[already_recorded later_month_recorded missed_month duplicate_period].freeze
  SLOT_BASES = %w[schedule staff_decision run_override].freeze
  AMOUNTS = %i[scheduled_amount missed_amount carried_in target taken].freeze

  belongs_to :payroll_item
  inherit_company_from :payroll_item
  belongs_to :pay_period
  belongs_to :employee_loan
  belongs_to :company_pay_schedule, optional: true
  # The slot decision; missed-month decisions are referenced from `missed`.
  belongs_to :decision, class_name: "PayPeriodLoanScheduleDecision", optional: true
  belongs_to :switch_activation, class_name: "CompanyModuleSwitch"

  validates :slot_status, inclusion: { in: SLOT_STATUSES }
  validates :blocked_reason, inclusion: { in: BLOCKED_REASONS }, if: -> { slot_status == "blocked" }
  validates :blocked_reason, absence: true, unless: -> { slot_status == "blocked" }
  validates :slot_basis, inclusion: { in: SLOT_BASES }
  validates :slot_month, presence: true
  validates(*AMOUNTS, presence: true, numericality: { greater_than_or_equal_to: 0 })
  validates :requested, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :slot_month_starts_month
  validate :taken_within_target
  validate :json_arrays

  private

  def slot_month_starts_month
    errors.add(:slot_month, "must be the first day of a month") if slot_month && slot_month.day != 1
  end

  def taken_within_target
    return if taken.nil? || target.nil?

    errors.add(:taken, "can't be more than the target") if taken > target
  end

  def json_arrays
    %i[month_paydays missed carried_from].each do |attribute|
      errors.add(attribute, "must be a list") unless public_send(attribute).is_a?(Array)
    end
  end
end
