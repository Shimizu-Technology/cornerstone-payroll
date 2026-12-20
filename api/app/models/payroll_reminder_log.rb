# frozen_string_literal: true

class PayrollReminderLog < ApplicationRecord
  # files_due and approval_due replace create_payroll and upcoming while
  # payroll.firm_ops is on: one of each per company pay cycle, whether or not
  # the cycle's pay period existed when it was sent.
  CYCLE_REMINDER_TYPES = %w[files_due approval_due].freeze
  # pay_period_not_ready: once per period, keyed by its cycle dates like the
  # cycle reminders, with scheduled_pay_date the payday when it was sent.
  CYCLE_KEYED_TYPES = (CYCLE_REMINDER_TYPES + %w[pay_period_not_ready]).freeze
  REMINDER_TYPES = (%w[upcoming overdue create_payroll pay_period_not_ready] + CYCLE_REMINDER_TYPES).freeze

  belongs_to :company
  belongs_to :pay_period, optional: true

  validates :reminder_type, inclusion: { in: REMINDER_TYPES }
  validates :sent_at, presence: true
  validates :pay_period_id, uniqueness: { scope: [ :company_id, :reminder_type ] }, if: -> { pay_period_id.present? }
  validates :expected_pay_date, uniqueness: { scope: [ :company_id, :reminder_type ] }, if: -> { pay_period_id.nil? && expected_pay_date.present? }
  validates :cycle_start_date, :cycle_end_date, :scheduled_pay_date, presence: true, if: :cycle_keyed?
  validates :expected_pay_date, absence: true, if: :cycle_keyed?
  validates :cycle_start_date, uniqueness: { scope: [ :company_id, :reminder_type, :cycle_end_date ] }, if: :cycle_keyed?

  def cycle_reminder?
    CYCLE_REMINDER_TYPES.include?(reminder_type)
  end

  def cycle_keyed?
    CYCLE_KEYED_TYPES.include?(reminder_type)
  end

  # A pay_period_not_ready claim records each recipient's single send in
  # recipients_snapshot (PayrollReminderService): attempted, then one outcome
  # per recipient. Older types keep the plain list of recipients sent to.
  OUTCOMES = %w[delivered not_delivered unknown skipped_not_needed skipped_removed].freeze
  # A local production copy's capture (DEPLOYMENT_ENV=local): an outcome,
  # never a delivery. Hosted deployments never record it.
  LOCAL_CAPTURED = "captured"
  # An attempt with no outcome this long after the claim was interrupted
  # between the provider call and the write: it may have been sent.
  OUTCOME_GRACE = 1.hour

  def delivery
    recipients_snapshot.is_a?(Hash) ? recipients_snapshot : nil
  end

  def delivered_recipients
    delivery ? Array(delivery["delivered"]) : Array(recipients_snapshot)
  end

  def not_delivered_recipients
    delivery ? Array(delivery["not_delivered"]) : []
  end

  def delivery_unknown_recipients
    return [] unless delivery

    unrecorded = Array(delivery["attempted"]) - (OUTCOMES + [ LOCAL_CAPTURED ]).flat_map { |outcome| Array(delivery[outcome]) }
    Array(delivery["unknown"]) | (sent_at && sent_at <= OUTCOME_GRACE.ago ? unrecorded : [])
  end

  # Not sent because the period became ready, or the address was removed,
  # before its turn.
  def skipped_recipients
    { "not_needed" => Array(delivery&.dig("skipped_not_needed")), "removed" => Array(delivery&.dig("skipped_removed")) }
  end
end
