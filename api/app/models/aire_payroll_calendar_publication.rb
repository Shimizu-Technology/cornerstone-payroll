# frozen_string_literal: true

class AirePayrollCalendarPublication < ApplicationRecord
  DELIVERY_STATUSES = %w[pending failed delivered].freeze
  ENQUEUE_RESERVATION = 5.minutes
  # AIRE answered and refused the publication, so it did not apply it.
  REJECTED_RESPONSE_STATUSES = [ 409, 422 ].freeze
  BATCH_SIZE = 100

  belongs_to :aire_payroll_calendar_period, inverse_of: :publications
  belongs_to :created_by, class_name: "User", optional: true
  has_many :payroll_events,
           class_name: "AirePayrollEvent",
           dependent: :restrict_with_error,
           inverse_of: :aire_payroll_calendar_publication

  validates :schedule_version, numericality: { only_integer: true, greater_than: 0 },
                               uniqueness: { scope: :aire_payroll_calendar_period_id }
  validates :publication_id, presence: true, uniqueness: true,
            format: { with: /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i }
  validates :payload_checksum, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :delivery_status, inclusion: { in: DELIVERY_STATUSES }
  validates :delivery_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :immutable_evidence, on: :update
  validate :delivered_record_is_final, on: :update
  before_destroy :prevent_destroy

  scope :due_for_delivery, lambda { |now = Time.current|
    where(delivery_status: %w[pending failed])
      .where.not(next_delivery_attempt_at: nil)
      .where(next_delivery_attempt_at: ..now)
      .where("delivery_enqueued_until IS NULL OR delivery_enqueued_until <= ?", now)
  }

  def self.dispatch_due!(now: Time.current, enqueue: nil)
    return unless ConnectedPayrollMode.enabled?
    due = StagingQuarantine.excluding(due_for_delivery(now))
    Timekeeping::Retirement::LegacyConnectionPolicy.dispatchable(due).order(:created_at, :id).limit(BATCH_SIZE).pluck(:id).filter_map do |id|
      begin
        id if dispatch_one!(id, now: now, enqueue: enqueue)
      rescue StandardError => e
        Rails.logger.error("AIRE calendar publication #{id} could not be queued: #{e.class}: #{e.message}")
        nil
      end
    end
  end

  def self.dispatch_one!(id, now: Time.current, enqueue: nil)
    return unless ConnectedPayrollMode.enabled?
    return false if StagingQuarantine.suppressed?(table_name, id)
    enqueue ||= ->(publication_id) { AirePayrollCalendarDeliveryJob.perform_later(publication_id) }
    reservation = reserve_for_enqueue(id, now)
    return false unless reservation

    begin
      enqueue.call(id)
      true
    rescue StandardError
      where(id: id, delivery_enqueued_until: reservation).update_all(
        delivery_enqueued_until: nil,
        updated_at: Time.current
      )
      raise
    end
  end

  def self.reserve_for_enqueue(id, now)
    transaction do
      publication = lock.find(id)
      return if publication.delivered?
      return if publication.next_delivery_attempt_at.nil?
      return if publication.next_delivery_attempt_at&.>(now)
      return if publication.delivery_enqueued_until&.>(now)

      return if Timekeeping::Retirement::LegacyConnectionPolicy.stop?(publication)

      reservation = now + ENQUEUE_RESERVATION
      publication.update!(delivery_enqueued_until: reservation)
      reservation
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def delivered?
    delivery_status == "delivered"
  end

  def cutoff_at
    Time.iso8601(payload.fetch("cutoff_at"))
  end

  def reopen?
    payload.dig("cutoff_override", "action") == "reopen"
  end

  # Why a lock reopen must never be sent (again), or nil. Once AIRE refused it,
  # the batch it named may have been imported or paid here; sending it later
  # would let AIRE replace hours that are already in a pay run.
  def reopen_redelivery_blocked_reason
    return unless reopen? && !delivered?
    return "Time tracking refused this reopen, so it won't be sent again. Reopen the lock again if it's still allowed." if rejected?

    if delivery_attempts.zero? && next_delivery_attempt_at.nil?
      return "This reopen wasn't sent before its lock time passed, so it won't be sent. Reopen the lock again if it's still allowed."
    end

    calendar_period = aire_payroll_calendar_period
    batch_id = payload.dig("cutoff_override", "supersedes_payroll_batch_id")
    unless calendar_period.pay_period.can_edit?
      return "This pay run is already committed, so this reopen won't be sent."
    end
    if TimeTrackingImport.where(time_tracking_source_id: calendar_period.time_tracking_source_id, external_batch_id: batch_id)
        .where.not(status: "previewed").exists?
      return "These hours were already added to a pay run, so this reopen won't be sent."
    end
    if TimeTrackingCorrectionDisposition.where(time_tracking_source_id: calendar_period.time_tracking_source_id, batch_id: batch_id).exists?
      return "An accounting correction was recorded for these hours, so this reopen won't be sent."
    end
    if TimeTrackingLateHoursRun.where(origin_pay_period_id: calendar_period.pay_period_id).where.not(state: %w[rejected cancelled]).exists?
      return "Late hours from this period are already being paid, so this reopen won't be sent."
    end

    nil
  end

  # Ends a reopen that must never be sent (again) for the given reason: no
  # retry is scheduled, and it reads as failed, so the card shows it stopped
  # instead of "waiting for delivery". AIRE's own refusal text is kept, since
  # the card shows it (rejection_message).
  def stop_redelivery!(reason)
    attributes = { delivery_status: "failed", next_delivery_attempt_at: nil, delivery_enqueued_until: nil }
    attributes[:last_error] = reason unless rejected?
    update!(attributes)
  end

  # A definitive AIRE refusal, as opposed to a lost response or an outage,
  # after which AIRE may still have applied the publication.
  def rejected?
    delivery_status == "failed" && REJECTED_RESPONSE_STATUSES.include?(last_response_status)
  end

  # Its only attempt came after its cutoff and no retry is scheduled (see
  # Delivery#retry_allowed?): AIRE could not have applied it.
  def expired?(now = Time.current)
    delivery_status == "failed" && !rejected? && next_delivery_attempt_at.nil? && cutoff_at <= now
  end

  # AIRE did not apply it, so a newer change may replace it.
  def supersedable?(now = Time.current)
    rejected? || expired?(now)
  end

  # The error AIRE returned, without the client's exception class prefix.
  def rejection_message
    return unless rejected?

    source_name = aire_payroll_calendar_period&.time_tracking_source&.name
    message = last_error.to_s.sub(/\A[\w:]+Error: /, "")
    message = message.delete_prefix("#{source_name}: ") if source_name
    message.presence
  end

  private

  def immutable_evidence
    changed = changes_to_save.keys & %w[
      aire_payroll_calendar_period_id schedule_version publication_id payload payload_checksum created_by_id created_at
    ]
    errors.add(:base, "AIRE calendar publication evidence is immutable") if changed.any?
  end

  def delivered_record_is_final
    return unless delivery_status_in_database == "delivered"
    return unless changes_to_save.except("updated_at").any?

    errors.add(:base, "Delivered AIRE calendar publication evidence is final")
  end

  def prevent_destroy
    errors.add(:base, "AIRE calendar publication evidence is append-only")
    throw(:abort)
  end
end
