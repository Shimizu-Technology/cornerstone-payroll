# frozen_string_literal: true

# One row of a scheduled loan's append-only ledger (docs/payroll/
# LOAN_DEDUCTION_SCHEDULES.md §3). What an employee owes on the schedule is
# derived from these rows by LoanSchedules::Ledger; there is no stored running
# balance. The database rejects every update and delete.
class EmployeeLoanScheduleEntry < ApplicationRecord
  include CompanyFromParent

  ENTRY_TYPES = %w[due payment payment_reversal waiver waiver_reversal].freeze
  PAYMENT_TYPES = %w[payment payment_reversal].freeze
  WAIVER_TYPES = %w[waiver waiver_reversal].freeze

  belongs_to :employee_loan
  inherit_company_from :employee_loan
  belongs_to :pay_period, optional: true
  belongs_to :payroll_item, optional: true
  belongs_to :loan_transaction, optional: true
  belongs_to :reverses_entry, class_name: "EmployeeLoanScheduleEntry", optional: true
  belongs_to :recorded_by, class_name: "User", optional: true

  validates :entry_type, inclusion: { in: ENTRY_TYPES }
  validates :amount, numericality: { greater_than: 0 }
  validates :due_month, :slot_pay_date, :pay_period_id, presence: true, if: :due?
  validates :due_month, :slot_pay_date, absence: true, unless: :due?
  validates :loan_transaction_id, presence: true, if: -> { PAYMENT_TYPES.include?(entry_type) }
  validates :recorded_by_id, presence: true, if: -> { WAIVER_TYPES.include?(entry_type) }
  validates :reason, length: { in: 5..500 }, if: -> { WAIVER_TYPES.include?(entry_type) }
  validates :reverses_entry_id, presence: true, if: -> { entry_type == "waiver_reversal" }
  validates :reverses_entry_id, absence: true, unless: -> { entry_type == "waiver_reversal" }
  validate :due_month_shape, if: :due?

  def due?
    entry_type == "due"
  end

  def readonly?
    persisted? || super
  end

  private

  def due_month_shape
    return if due_month.blank? || slot_pay_date.blank?

    errors.add(:due_month, "must be the first day of a month") unless due_month.day == 1
    errors.add(:slot_pay_date, "must be in the due month") unless slot_pay_date.beginning_of_month == due_month
  end
end
