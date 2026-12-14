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

  # A pay_period_not_ready claim keeps its frozen email and each recipient's
  # delivery in recipients_snapshot (PayrollReminderService): subject, html,
  # first_attempt_at, and delivered / pending / unknown recipients. Older
  # types keep the plain list of recipients sent to.
  def delivery
    recipients_snapshot.is_a?(Hash) ? recipients_snapshot : nil
  end

  def delivered_recipients
    delivery ? Array(delivery["delivered"]) : Array(recipients_snapshot)
  end

  def pending_recipients
    delivery ? Array(delivery["pending"]) : []
  end

  # Sends whose answer was lost and could no longer be safely retried.
  def delivery_unknown_recipients
    delivery ? Array(delivery["unknown"]) : []
  end
end
