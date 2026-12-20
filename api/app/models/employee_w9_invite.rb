# frozen_string_literal: true

class EmployeeW9Invite < ApplicationRecord
  self.filter_attributes += [ :token_digest, :otp_digest, :otp_session_digest, :exchange_session_digest ]

  STATUSES = %w[pending completed revoked expired].freeze
  DELIVERY_STATUSES = %w[unknown sent captured skipped failed delivered delayed bounced complained].freeze
  PROVIDER_DELIVERY_STATUSES = %w[delivered delayed bounced complained failed].freeze
  FINAL_DELIVERY_STATUSES = %w[bounced complained].freeze
  SOFT_BOUNCES = %w[transient soft].freeze
  ACCESS_EVENT_TYPES = %w[invite_sent link_opened otp_sent otp_verified step_viewed signed recipient_reported].freeze
  REVOKE_REASONS = %w[
    reissued cancelled email_changed signed_elsewhere paper_received
    deactivated terminated reclassified recipient_reported
  ].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :invited_by, class_name: "User"
  belongs_to :email_binding_confirmed_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true
  has_one :submission, class_name: "EmployeeW9Submission", foreign_key: :invite_id, inverse_of: :invite, dependent: :restrict_with_error

  validates :recipient_email, :email_binding_confirmed_at, :token_digest, :expires_at, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :delivery_status, inclusion: { in: DELIVERY_STATUSES }
  validates :token_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :otp_digest, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :otp_session_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :exchange_session_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :revoke_reason, inclusion: { in: REVOKE_REASONS }, allow_nil: true
  validates :revoke_reason, presence: true, if: -> { status == "revoked" }
  validates :otp_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: W9Digital::OTP_MAX_ATTEMPTS }
  validate :company_matches_employee
  validate :employee_must_be_contractor

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  scope :active_pending, -> { where(status: "pending").where("expires_at > ?", Time.current) }

  # A final bounce or complaint (not a soft bounce): that address gets no more mail.
  scope :blocking_delivery, lambda {
    where(delivery_status: FINAL_DELIVERY_STATUSES)
      .where("delivery_status <> 'bounced' OR bounce_type IS NULL OR LOWER(BTRIM(bounce_type)) NOT IN (?)", SOFT_BOUNCES)
  }

  def self.blocking_delivery_for(company_id:, employee_id:, email:)
    normalized = EmployeeLinks.normalized_email(email)
    return nil if normalized.blank?

    where(company_id: company_id, employee_id: employee_id)
      .where("LOWER(BTRIM(recipient_email)) = ?", normalized)
      .blocking_delivery
      .recent_first
      .first
  end

  # The addresses blocking_delivery_for would refuse, for many employees in
  # one query: { employee_id => Set of normalized addresses }.
  def self.blocked_addresses_by_employee(company_id:, employee_ids:)
    where(company_id: company_id, employee_id: employee_ids).blocking_delivery
      .pluck(:employee_id, Arel.sql("LOWER(BTRIM(recipient_email))"))
      .each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) { |(id, email), by| by[id] << email }
  end

  def self.digest_token(raw_token)
    return nil if raw_token.blank?

    Digest::SHA256.hexdigest(raw_token.to_s)
  end

  def self.digest_otp(code, token_digest:)
    return nil if code.blank? || token_digest.blank?

    OpenSSL::HMAC.hexdigest("SHA256", otp_hmac_key, "#{token_digest}:#{code.to_s.strip}")
  end

  def self.otp_hmac_key
    Rails.application.credentials[:W9_OTP_HMAC_KEY].presence ||
      ActiveSupport::KeyGenerator.new(Rails.application.secret_key_base).generate_key("w9-invite-otp-v1", 32)
  end

  def pending?
    status == "pending"
  end

  def expired?(at: Time.current)
    status == "expired" || (pending? && expires_at <= at)
  end

  def usable?(at: Time.current)
    pending? && expires_at > at
  end

  def delivery_blocked?
    return true if delivery_status == "complained"
    return false unless delivery_status == "bounced"

    !SOFT_BOUNCES.include?(bounce_type.to_s.strip.downcase)
  end

  def otp_locked_out?
    otp_attempts >= W9Digital::OTP_MAX_ATTEMPTS
  end

  def otp_expired?(at: Time.current)
    otp_expires_at.nil? || otp_expires_at <= at
  end

  # The digest names this invite's verified session, current or lapsed.
  def session_digest?(digest)
    same_digest?(digest, otp_session_digest)
  end

  def usable_session_digest?(digest, at: Time.current)
    session_digest?(digest) && otp_verified_at.present? && otp_verified_at > at - W9Digital::SESSION_LIFETIME
  end

  def usable_exchange_digest?(digest, at: Time.current)
    same_digest?(digest, exchange_session_digest) && exchange_session_expires_at > at
  end

  def otp_sends_since(time)
    Array(access_events).count { |event| event["event"] == "otp_sent" && Time.iso8601(event["at"]) > time }
  end

  def masked_email
    local, domain = recipient_email.to_s.split("@", 2)
    return "" if domain.blank?

    prefix = local.length <= 2 ? local[0].to_s : "#{local[0]}***#{local[-1]}"
    "#{prefix}@#{domain}"
  end

  def append_access_event!(event:, ip_address: nil, user_agent: nil, step: nil, at: Time.current)
    raise ArgumentError, "Unknown W-9 access event: #{event}" unless ACCESS_EVENT_TYPES.include?(event.to_s)

    entry = {
      "event" => event.to_s,
      "at" => at.utc.iso8601,
      "ip" => ip_address.to_s.presence,
      "user_agent" => user_agent.to_s.truncate(250).presence,
      "step" => step.to_s.presence
    }.compact
    with_lock do
      raise W9InviteService.unavailable unless usable?

      update!(access_events: Array(access_events) + [ entry ])
    end
  end

  private

  def same_digest?(given, stored)
    given.present? && stored.present? && ActiveSupport::SecurityUtils.secure_compare(given, stored)
  end

  def company_matches_employee
    return if company_id.blank? || employee.blank? || company_id == employee.company_id

    errors.add(:company, "must match the contractor company")
  end

  def employee_must_be_contractor
    return if employee.blank? || employee.contractor?

    errors.add(:employee, "must be a 1099 contractor")
  end
end
