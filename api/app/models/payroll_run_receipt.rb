# frozen_string_literal: true

class PayrollRunReceipt < ApplicationRecord
  RUN_KINDS = %w[regular off_cycle corrective_paycheck].freeze
  APPROVAL_METHODS = %w[client_portal email_attestation cornerstone_override not_required].freeze
  RECEIPT_NUMBER_REGEX = /\ARCP-\d{4}-\d{4,}\z/

  belongs_to :company
  belongs_to :pay_period

  validates :receipt_number, presence: true, format: { with: RECEIPT_NUMBER_REGEX }, uniqueness: { scope: :company_id }
  validates :pay_period_id, uniqueness: true
  validates :run_kind, inclusion: { in: RUN_KINDS }
  validates :issued_at, presence: true
  validates :review_revision, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :review_calculation_checksum, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validate :snapshot_is_object
  validate :staff_notification_plan_is_object
  validate :company_matches_pay_period

  before_destroy :prevent_destroy

  def readonly?
    persisted?
  end

  def corrective_paycheck?
    run_kind == "corrective_paycheck"
  end

  def title
    corrective_paycheck? ? "Corrective Paycheck Receipt" : "Commit & Approval Receipt"
  end

  # A receipt keeps its times as text, "… ChST". People read "Guam time"; the
  # saved record stays as it was written.
  def self.guam_time_text(text)
    text&.sub(/ ChST\z/, " Guam time")
  end

  def self.format_chst(time)
    return nil if time.blank?

    parsed = time.is_a?(String) ? Time.iso8601(time) : time
    parsed.in_time_zone(PayrollBusinessClock::TIME_ZONE).strftime("%b %-d, %Y %-I:%M %p ChST")
  rescue ArgumentError
    nil
  end

  private

  def prevent_destroy
    raise ActiveRecord::ReadOnlyRecord, "payroll_run_receipts are append-only"
  end

  def snapshot_is_object
    errors.add(:snapshot, "must be a JSON object") unless snapshot.is_a?(Hash)
  end

  def staff_notification_plan_is_object
    errors.add(:staff_notification_plan, "must be a JSON object") unless staff_notification_plan.is_a?(Hash)
  end

  def company_matches_pay_period
    return if company_id.blank? || pay_period.blank? || company_id == pay_period.company_id

    errors.add(:company, "must match the pay period company")
  end
end
