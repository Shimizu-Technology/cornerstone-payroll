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
  # Each reversal names the entry it reverses, in full.
  REVERSES = { "payment_reversal" => "payment", "waiver_reversal" => "waiver" }.freeze

  belongs_to :employee_loan
  inherit_company_from :employee_loan
  belongs_to :pay_period, optional: true
  belongs_to :payroll_item, optional: true
  belongs_to :loan_transaction, optional: true
  belongs_to :reverses_entry, class_name: "EmployeeLoanScheduleEntry", optional: true
  belongs_to :recorded_by, class_name: "User", optional: true

  # The database checks the trimmed reason, so the model does too.
  normalizes :reason, with: ->(reason) { reason.strip }

  validates :entry_type, inclusion: { in: ENTRY_TYPES }
  validates :amount, numericality: { greater_than: 0 }
  validates :due_month, :slot_pay_date, :pay_period_id, presence: true, if: :due?
  validates :due_month, :slot_pay_date, absence: true, unless: :due?
  validates :loan_transaction_id, presence: true, if: -> { PAYMENT_TYPES.include?(entry_type) }
  validates :loan_transaction_id, absence: true, unless: -> { PAYMENT_TYPES.include?(entry_type) }
  validates :recorded_by_id, presence: true, if: -> { WAIVER_TYPES.include?(entry_type) }
  validates :reason, length: { in: 5..500 }, if: -> { WAIVER_TYPES.include?(entry_type) }
  validates :reverses_entry_id, presence: true, if: :reversal?
  validates :reverses_entry_id, absence: true, unless: :reversal?
  validate :due_month_shape, if: :due?
  validate :reverses_matching_entry, if: -> { reversal? && reverses_entry }
  validate :loan_transaction_on_same_loan, if: :loan_transaction
  validate :payment_transaction_is_payment, if: -> { entry_type == "payment" && loan_transaction }
  validate :payroll_item_on_same_employee_and_run, if: :payroll_item
  validate :reversal_transaction_matches, if: -> { entry_type == "payment_reversal" && reverses_entry && loan_transaction }

  def due?
    entry_type == "due"
  end

  def reversal?
    REVERSES.key?(entry_type)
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

  # The database keeps a reversal on its own loan and company and allows one
  # per entry; this also checks the type and the full amount.
  def reverses_matching_entry
    target = reverses_entry
    unless target.entry_type == REVERSES.fetch(entry_type) && same_loan?(target)
      errors.add(:reverses_entry, "must be a #{REVERSES.fetch(entry_type)} on the same loan")
      return
    end
    errors.add(:amount, "must be the full #{target.entry_type} amount") unless amount.present? && amount == target.amount
  end

  def loan_transaction_on_same_loan
    errors.add(:loan_transaction, "must be on the same loan") unless same_loan?(loan_transaction)
  end

  # A payment entry lowers the carried amount, so it must name money the
  # employee actually repaid: never an advance, an adjustment or a reversal.
  def payment_transaction_is_payment
    unless loan_transaction.transaction_type == "payment" && loan_transaction.reverses_transaction_id.nil?
      errors.add(:loan_transaction, "must be a loan payment")
    end
    # A smaller amount is allowed: a manual payment can be larger than the
    # part of it applied to the schedule, never smaller.
    return if amount.blank? || loan_transaction.amount.blank? || amount <= loan_transaction.amount

    errors.add(:amount, "can't exceed the loan payment's amount")
  end

  def payroll_item_on_same_employee_and_run
    errors.add(:payroll_item, "must be the loan employee's paycheck") unless payroll_item.employee_id == employee_loan&.employee_id
    errors.add(:payroll_item, "must be on the entry's run") unless payroll_item.pay_period_id == pay_period_id
  end

  # A payment reversal's loan transaction reverses the payment's transaction.
  def reversal_transaction_matches
    paid = reverses_entry.loan_transaction_id
    return if paid.present? && loan_transaction.reverses_transaction_id == paid

    errors.add(:loan_transaction, "must reverse the payment's loan transaction")
  end

  def same_loan?(record)
    record.employee_loan_id == employee_loan_id && record.company_id == (company_id || employee_loan&.company_id)
  end
end
