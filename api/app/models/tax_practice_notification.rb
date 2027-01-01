# frozen_string_literal: true

# A Tax Practice notification record (#978), managed by Tax admins: an
# in-app note, a manual follow-up, or an email the firm sent or means to send,
# optionally about a tax client, one of the client's returns or transmittals.
#
# Staff-recorded notifications deliver no email. A client status email
# (kind return_update with a dedupe_key, TaxReturns::StageNotice, or kind
# document_request with one, TaxReturns::DocumentRequestNotice) is sent by
# TaxStageNoticeDeliveryJob once deliver_after passes, or skipped with a
# skip_reason. Recording an email notification as sent for a demo
# organization passes DemoOutbound first, so a demo never claims to have
# reached an address outside its allow-list.
class TaxPracticeNotification < ApplicationRecord
  include TaxPracticeRecord

  KINDS = %w[general transmittal_sent transmittal_acknowledged return_update document_request bill_delivery reminder].freeze
  CHANNELS = %w[email in_app manual].freeze
  STATUSES = %w[pending sent failed read dismissed skipped].freeze
  TRANSITIONS = {
    "pending" => %w[sent failed read dismissed skipped], "sent" => %w[read dismissed], "failed" => %w[pending dismissed skipped],
    "read" => %w[dismissed], "dismissed" => [], "skipped" => []
  }.freeze
  REASON_FORMAT = /\A[a-z][a-z0-9_]{0,59}\z/
  EMAIL_FORMAT = TaxPracticeSetting::EMAIL_FORMAT
  METADATA_KEY = /\A[a-z][a-z0-9_]{0,39}\z/
  MAX_METADATA_KEYS = 20
  # The tax_practice_notifications_metadata_check limit on octet_length(metadata::text).
  MAX_METADATA_BYTES = 8_000
  # Once a notification reaches one of these, its recipient is fixed.
  RECIPIENT_LOCKED_STATUSES = %w[sent read dismissed].freeze
  DEMO_CHANNEL = "tax_practice_notification"
  DEMO_REFUSED = :demo_recipient_refused

  belongs_to :tax_client, optional: true
  belongs_to :tax_return, optional: true
  belongs_to :tax_transmittal, optional: true
  belongs_to :created_by, class_name: "User", optional: true

  attr_readonly :legacy_source_id

  before_validation :normalize_fields
  before_validation :apply_status_timestamps

  validates :kind, inclusion: { in: KINDS }
  validates :channel, inclusion: { in: CHANNELS }
  validates :status, inclusion: { in: STATUSES }
  validates :subject, presence: true, length: { maximum: 200 }
  validates :body_preview, length: { maximum: 2_000 }
  validates :failure_reason, length: { maximum: 200 }
  validates :recipient_email, length: { maximum: 320 }, format: { with: EMAIL_FORMAT }, allow_nil: true
  validates :recipient_email, presence: { message: "is required for an email notification" },
    if: -> { channel == "email" && status != "skipped" }
  validates :skip_reason, presence: true, format: { with: REASON_FORMAT }, if: -> { status == "skipped" }
  validates :skip_reason, absence: true, unless: -> { status == "skipped" }
  validates :attempts, numericality: { only_integer: true, in: 0..100 }
  validates :dedupe_key, length: { in: 1..120 }, allow_nil: true
  validate { parent_in_same_organization(:tax_client) }
  validate :references_match_client
  validate :metadata_valid
  validate :status_transition_allowed, if: -> { persisted? && will_save_change_to_status? }
  validate :recipient_locked_once_delivered, on: :update

  scope :ordered, -> { order(created_at: :desc, id: :desc) }

  # True unless this save would record a delivery (an email or manual
  # notification that is, or has been, sent) to an address outside a demo
  # organization's allow-list. It is asked whenever such a notification's
  # status, recipient or channel changes, so a demo can't record a send to an
  # allow-listed address and then swap the address. DemoOutbound logs the
  # refusal to tax_audit_logs only.
  def demo_delivery_permitted?(organization)
    return true unless demo_delivery_check_needed?

    DemoOutbound.organization_permit?(organization: organization, email: recipient_email, channel: DEMO_CHANNEL)
  end

  def refuse_demo_delivery!
    errors.add(:recipient_email, DEMO_REFUSED, message: "is not on this demo organization's allow-list")
  end

  private

  def demo_delivery_check_needed?
    return false unless %w[email manual].include?(channel) && recipient_email.present?
    return false unless status == "sent" || sent_at.present?

    new_record? || will_save_change_to_status? || will_save_change_to_recipient_email? || will_save_change_to_channel?
  end

  def recipient_locked_once_delivered
    return unless will_save_change_to_recipient_email? && RECIPIENT_LOCKED_STATUSES.include?(status_in_database)

    errors.add(:recipient_email, "can't change once the notification is #{status_in_database}")
  end

  def normalize_fields
    self.subject = subject.to_s.squish.presence
    self.body_preview = body_preview.to_s.strip.presence
    self.failure_reason = failure_reason.to_s.squish.presence
    self.recipient_email = recipient_email.to_s.strip.downcase.presence
    self.metadata = {} if metadata.nil?
    # A return or transmittal names its client.
    self.tax_client_id ||= tax_return&.tax_client_id || tax_transmittal&.tax_client_id
  end

  def apply_status_timestamps
    now = Time.current
    self.sent_at ||= now if status == "sent"
    self.read_at ||= now if status == "read"
    self.dismissed_at ||= now if status == "dismissed"
    self.skipped_at ||= now if status == "skipped"
  end

  # The composite foreign keys refuse a mismatch in SQL; records outside the
  # organization are invisible here and read as missing.
  def references_match_client
    { tax_client_id: tax_client, tax_return_id: tax_return, tax_transmittal_id: tax_transmittal }.each do |column, record|
      errors.add(column, "must be in this organization") if self[column].present? && record.nil?
    end
    [ tax_return, tax_transmittal ].compact.each do |record|
      next if record.tax_client_id == tax_client_id && record.organization_id == organization_id

      errors.add(record.is_a?(TaxReturn) ? :tax_return_id : :tax_transmittal_id, "must belong to the notification's client")
    end
    return unless tax_return && tax_transmittal&.tax_return_id && tax_transmittal.tax_return_id != tax_return.id

    errors.add(:tax_return_id, "must be the transmittal's return")
  end

  def metadata_valid
    return errors.add(:metadata, "must be an object") unless metadata.is_a?(Hash)

    errors.add(:metadata, "can have at most #{MAX_METADATA_KEYS} keys") if metadata.size > MAX_METADATA_KEYS
    if TaxPracticeRecord.jsonb_text_bytesize(metadata) > MAX_METADATA_BYTES
      errors.add(:metadata, "is too large (at most #{MAX_METADATA_BYTES / 1_000} KB)")
    end
    metadata.each do |key, value|
      errors.add(:metadata, "keys must be lowercase words") unless key.to_s.match?(METADATA_KEY)
      next if value.nil? || value == true || value == false || value.is_a?(Integer)
      next if value.is_a?(String) && value.length <= 200

      errors.add(:metadata, "values must be text of at most 200 characters, whole numbers or true/false")
    end
  end

  def status_transition_allowed
    previous = status_in_database
    return if !STATUSES.include?(status) || TRANSITIONS.fetch(previous, []).include?(status)

    errors.add(:status, "can't move from #{previous} to #{status}")
  end
end
