# frozen_string_literal: true

# A staff answer on one payroll run for scheduled loan deductions
# (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.3, §6). After it's made, only
# the revoke fields can be set, once; the database enforces that, and deletes a
# decision only with its own draft or calculated run that was never approved.
class PayPeriodLoanScheduleDecision < ApplicationRecord
  include CompanyFromParent

  DECISIONS = %w[scheduled_payday not_scheduled_payday take_missed_month collect_carried_on_run].freeze
  # The decision a line's slot rests on; take_missed_month adds to a line instead.
  SLOT_DECISIONS = (DECISIONS - %w[take_missed_month]).freeze
  REASON_LENGTH = 5..500

  belongs_to :pay_period
  inherit_company_from :pay_period
  belongs_to :decided_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true

  scope :active, -> { where(revoked_at: nil) }

  validates :decision, inclusion: { in: DECISIONS }
  validate :reason_length
  validate :covers_shape
  validate :revoke_shape

  def take_missed_month?
    decision == "take_missed_month"
  end

  def active?
    revoked_at.nil?
  end

  private

  def reason_length
    errors.add(:reason, "must be 5 to 500 characters") unless REASON_LENGTH.cover?(reason.to_s.strip.length)
  end

  # R3-S4: a missed-month decision names the (loan, month) pairs it covers; no
  # other decision names any.
  def covers_shape
    if take_missed_month?
      valid = covers.is_a?(Array) && covers.any? && covers.all? do |pair|
        pair.is_a?(Hash) && pair.keys.map(&:to_s).sort == %w[employee_loan_id month] &&
          Integer(pair.with_indifferent_access[:employee_loan_id], exception: false)&.positive? &&
          pair.with_indifferent_access[:month].to_s.match?(/\A\d{4}-\d{2}-01\z/)
      end
      errors.add(:covers, "must list each covered loan and month") unless valid
    elsif covers != []
      errors.add(:covers, "is only for a missed-month decision")
    end
  end

  def revoke_shape
    revoked = [ revoked_at, revoked_by_id, revoke_reason ]
    return if revoked.all?(&:nil?)

    if revoked.any?(&:nil?) || !REASON_LENGTH.cover?(revoke_reason.to_s.strip.length)
      errors.add(:revoke_reason, "must be 5 to 500 characters, with who revoked it and when")
    end
  end
end
