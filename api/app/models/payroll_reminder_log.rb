# frozen_string_literal: true

class PayrollReminderLog < ApplicationRecord
  # files_due and approval_due replace create_payroll and upcoming while
  # payroll.firm_ops is on: one of each per company pay cycle, whether or not
  # the cycle's pay period existed when it was sent.
  # approval_due rows are from before each pay run had its own.
  CYCLE_REMINDER_TYPES = %w[files_due approval_due].freeze
  # client_approval_due: once per pay run and Approve by date, while the run
  # waits on the client (PayrollReminderService). pay_period_id stays nil, so
  # a run shared again with a new date can have a second row; the run's id
  # and the date are kept in recipients_snapshot ("pay_period_id", "due_on").
  RUN_APPROVAL_TYPE = "client_approval_due"
  # pay_period_not_ready: once per period, keyed by its cycle dates like the
  # cycle reminders, with scheduled_pay_date the payday when it was sent.
  CYCLE_KEYED_TYPES = (CYCLE_REMINDER_TYPES + [ RUN_APPROVAL_TYPE, "pay_period_not_ready" ]).freeze
  REMINDER_TYPES = (%w[upcoming overdue create_payroll pay_period_not_ready] + CYCLE_REMINDER_TYPES + [ RUN_APPROVAL_TYPE ]).freeze

  belongs_to :company
  belongs_to :pay_period, optional: true

  validates :reminder_type, inclusion: { in: REMINDER_TYPES }
  validates :sent_at, presence: true
  validates :pay_period_id, uniqueness: { scope: [ :company_id, :reminder_type ] }, if: -> { pay_period_id.present? }
  validates :expected_pay_date, uniqueness: { scope: [ :company_id, :reminder_type ] }, if: -> { pay_period_id.nil? && expected_pay_date.present? }
  validates :cycle_start_date, :cycle_end_date, :scheduled_pay_date, presence: true, if: :cycle_keyed?
  validates :expected_pay_date, absence: true, if: :cycle_keyed?
  validates :cycle_start_date, uniqueness: { scope: [ :company_id, :reminder_type, :cycle_end_date ] }, if: :cycle_keyed_once?

  def cycle_reminder?
    CYCLE_REMINDER_TYPES.include?(reminder_type)
  end

  def cycle_keyed?
    CYCLE_KEYED_TYPES.include?(reminder_type)
  end

  # One row per company, type and cycle dates. Two pay runs with the same
  # dates each have their own approval reminder.
  def cycle_keyed_once?
    cycle_keyed? && reminder_type != RUN_APPROVAL_TYPE
  end

  # The pay run an approval reminder was for.
  def reminded_pay_period_id
    pay_period_id || delivery&.dig("pay_period_id")
  end

  # Every reminder records each person's single send in recipients_snapshot
  # (PayrollReminderService#deliver_reminder): the people it is for
  # (recipients), attempted, then one outcome per person. Rows from before
  # keep the plain list of recipients sent to, and count as finished.
  OUTCOMES = %w[delivered not_delivered unknown skipped_not_needed skipped_removed skipped_no_access].freeze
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

  # Not sent because, before its turn, the reminder was no longer needed,
  # the address was removed, or its login could no longer open the company.
  def skipped_recipients
    %w[not_needed removed no_access].index_with { |reason| Array(delivery&.dig("skipped_#{reason}")) }
  end
end
