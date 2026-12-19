# frozen_string_literal: true

# One email ledger row per event and recipient. Provider acceptance is recorded
# as "sent"; it is not proof the person read the email or the portal item.
class PortalNotificationDelivery < ApplicationRecord
  CHANNELS = %w[email receipt_email].freeze
  EMAIL_CHANNELS = CHANNELS
  STATUSES = %w[pending sent failed skipped].freeze
  DELIVERY_MODES = %w[immediate digest].freeze
  RECIPIENT_SOURCES = %w[explicit_list fallback_staff].freeze
  SKIP_REASONS = %w[no_recipients actor_only preference_off coalesced already_read recipient_removed access_revoked resource_unavailable
    email_delivery_disabled email_not_configured staging_contained recipient_not_allowed destination_changed
    foreign_account_suppressed module_switched_off local_captured].freeze

  belongs_to :portal_notification_event
  belongs_to :user, optional: true
  belongs_to :company

  serialize :attempted_payload, coder: JSON
  encrypts :attempted_payload

  validates :channel, inclusion: { in: CHANNELS }
  validates :status, inclusion: { in: STATUSES }
  validates :delivery_mode, inclusion: { in: DELIVERY_MODES }
  validates :skip_reason, inclusion: { in: SKIP_REASONS }, allow_nil: true
  validates :recipient_source, inclusion: { in: RECIPIENT_SOURCES }, allow_nil: true

  scope :pending, -> { where(status: "pending") }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  def event
    portal_notification_event
  end

  def address
    user ? user.email : recipient_email
  end
end
