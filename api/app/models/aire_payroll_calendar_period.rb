# frozen_string_literal: true

class AirePayrollCalendarPeriod < ApplicationRecord
  belongs_to :company
  belongs_to :time_tracking_source
  belongs_to :pay_period

  has_many :publications,
           -> { order(schedule_version: :asc) },
           class_name: "AirePayrollCalendarPublication",
           dependent: :restrict_with_error,
           inverse_of: :aire_payroll_calendar_period
  has_many :payroll_events,
           class_name: "AirePayrollEvent",
           dependent: :restrict_with_error,
           inverse_of: :aire_payroll_calendar_period

  validates :external_pay_period_id, presence: true, uniqueness: true,
            format: { with: /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i }
  validates :pay_period_id, uniqueness: { scope: :time_tracking_source_id }
  validate :relationships_share_company
  validate :source_supports_calendar_publication, on: :create
  validate :immutable_identity, on: :update

  before_validation :assign_external_pay_period_id, on: :create

  def latest_publication
    publications.max_by(&:schedule_version)
  end

  def latest_delivered_publication
    publications.where(delivery_status: "delivered").reorder(schedule_version: :desc).first
  end

  # A newer publication AIRE has not confirmed: still being delivered, or
  # refused. Until AIRE confirms it, the delivered publication is in effect.
  def undelivered_publication
    latest = latest_publication
    return if latest.nil? || latest.delivered?

    applied = latest_delivered_publication
    latest if applied.nil? || latest.schedule_version > applied.schedule_version
  end

  def latest_verified_event
    live_payroll_events.verified.order(occurred_at: :desc, id: :desc).first
  end

  # The newest finalized batch a reopen has not replaced.
  def latest_live_event
    live_payroll_events.order(occurred_at: :desc, id: :desc).first
  end

  def live_payroll_events
    payroll_events.where.not(payroll_batch_id: superseded_batch_ids)
  end

  def lock_reopens
    AirePayrollCutoffOverride.where(aire_payroll_calendar_period_id: id, action: "reopen").newest_first
  end

  # Batches a reopen replaced or is replacing. Payroll never imports these:
  # once AIRE confirms the reopen they no longer hold any hours, and while it
  # is on its way they are about to stop holding them.
  def superseded_batch_ids(now = Time.current)
    lock_reopens.to_a.reject { |reopen| reopen.reopen_state(now) == "refused" }.map(&:superseded_payroll_batch_id)
  end

  def self.superseded_batch?(source:, batch_id:, now: Time.current)
    AirePayrollCutoffOverride.joins(:aire_payroll_calendar_period)
      .where(action: "reopen", superseded_payroll_batch_id: batch_id.to_s,
             aire_payroll_calendar_periods: { time_tracking_source_id: source.id })
      .any? { |reopen| reopen.reopen_state(now) != "refused" }
  end

  private

  def assign_external_pay_period_id
    self.external_pay_period_id ||= SecureRandom.uuid
  end

  def relationships_share_company
    return if company.blank?

    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
    if time_tracking_source && time_tracking_source.company_id != company_id
      errors.add(:time_tracking_source, "must belong to the same company")
    end
  end

  def source_supports_calendar_publication
    return unless time_tracking_source
    return if time_tracking_source.supports?(:payroll_calendar_v2)

    errors.add(:time_tracking_source, "must support payroll calendar publication")
  end

  def immutable_identity
    changed = changes_to_save.keys & %w[
      company_id time_tracking_source_id pay_period_id external_pay_period_id
    ]
    errors.add(:base, "AIRE calendar period identity is immutable") if changed.any?
  end
end
