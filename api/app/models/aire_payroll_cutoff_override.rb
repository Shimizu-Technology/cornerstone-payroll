# frozen_string_literal: true

# One admin change to an AIRE pay period's lock time. Rows are append-only;
# the newest row for a pay period is its current lock time, and a reset row
# returns it to the policy cutoff.
class AirePayrollCutoffOverride < ApplicationRecord
  ACTIONS = %w[lock_now change reset reopen].freeze
  # Each reopen gives managers more time; after this many, use Pay late hours.
  MAX_REOPENS = 2
  REQUESTED_VIA = %w[cornerstone_payroll aire_services].freeze
  REASON_MAX = 500

  belongs_to :company
  belongs_to :pay_period
  belongs_to :aire_payroll_calendar_period
  belongs_to :set_by, class_name: "User", optional: true
  # A reopen names the finalized event (and AIRE batch) it replaces.
  belongs_to :superseded_aire_payroll_event, class_name: "AirePayrollEvent", optional: true

  validates :override_id, presence: true, uniqueness: true
  validates :action, inclusion: { in: ACTIONS }
  validates :requested_via, inclusion: { in: REQUESTED_VIA }
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validates :cutoff_at, :previous_cutoff_at, :policy_cutoff_at, presence: true
  validates :request_id, uniqueness: true, allow_nil: true
  validate :actor_present
  validate :reopen_shape

  before_validation :assign_override_id, on: :create
  before_destroy { throw(:abort) }

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  # The lock time in effect. A reopen AIRE refused never took effect, so the
  # lock before it still holds.
  def self.current_for(pay_period)
    latest = where(pay_period_id: pay_period.id).newest_first.to_a.find { |row| !(row.reopen? && row.reopen_state == "refused") }
    latest unless latest.nil? || latest.reset?
  end

  def reopen?
    action == "reopen"
  end

  # The publication that carried this change to AIRE.
  def publication
    return @publication if defined?(@publication)

    @publication = aire_payroll_calendar_period.publications
      .find { |candidate| candidate.payload.dig("cutoff_override", "override_id") == override_id }
  end

  # applied: AIRE confirmed it and superseded the batch. refused: AIRE
  # definitely didn't apply it (it answered 409 or 422, or it was never sent and
  # can't be any more), so the batch stands. pending: anything else, including
  # an attempt whose answer was lost: AIRE may have applied it, so the batch
  # stays blocked and delivery keeps retrying (Delivery#retry_allowed?).
  # blocked: it was sent, but these hours were paid here since, so it is never
  # sent again; the batch stays blocked until an operator reconciles with AIRE.
  def reopen_state(_now = Time.current)
    return unless reopen?

    publication_row = publication
    return "pending" unless publication_row
    return "applied" if publication_row.delivered?
    return "refused" if publication_row.rejected?
    return "refused" if publication_row.delivery_attempts.zero? && publication_row.next_delivery_attempt_at.nil?
    # Sent at least once, so AIRE may have applied it, but it must never be
    # sent again (Delivery#claim!). Terminal from the moment the reason holds,
    # without waiting for a scheduled retry to notice it, and fail-closed like
    # pending: the old batch stays blocked until it's reconciled with AIRE.
    return "blocked" if publication_row.delivery_attempts.positive? && publication_row.reopen_redelivery_blocked_reason.present?

    "pending"
  end

  def readonly?
    persisted?
  end

  def reset?
    action == "reset"
  end

  def set_by_name
    set_by&.name.presence || source_actor&.fetch("name", nil)
  end

  def set_by_system
    requested_via
  end

  # The wire shape AIRE stores and shows. Personal contact details stay out.
  def contract_json
    {
      "override_id" => override_id,
      "action" => action,
      "reason" => reason,
      "set_at" => created_at.in_time_zone(AirePayrollCalendar::Contract::TIME_ZONE).iso8601,
      "set_by" => {
        "name" => set_by_name.to_s,
        "system" => requested_via,
        "role" => (set_by&.role || source_actor&.fetch("role", nil)).to_s
      },
      "previous_cutoff_at" => previous_cutoff_at.in_time_zone(AirePayrollCalendar::Contract::TIME_ZONE).iso8601
    }.tap do |json|
      json["supersedes_payroll_batch_id"] = superseded_payroll_batch_id if reopen?
    end
  end

  private

  def assign_override_id
    self.override_id ||= SecureRandom.uuid
  end

  def reopen_shape
    if reopen?
      errors.add(:superseded_aire_payroll_event, "is required for a reopen") if superseded_aire_payroll_event.nil?
      errors.add(:superseded_payroll_batch_id, "is required for a reopen") if superseded_payroll_batch_id.blank?
    elsif superseded_aire_payroll_event_id || superseded_payroll_batch_id
      errors.add(:base, "Only a reopen can name a superseded batch")
    end
  end

  def actor_present
    case requested_via
    when "cornerstone_payroll"
      errors.add(:set_by, "is required") if set_by.nil?
    when "aire_services"
      errors.add(:source_actor, "is required") unless source_actor.is_a?(Hash) && source_actor["name"].present?
    end
  end
end
