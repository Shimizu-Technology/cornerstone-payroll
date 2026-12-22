# frozen_string_literal: true

# What an emailed, login-free form link has in common, whatever form it asks
# for (EmployeeW9Invite, EmployeeW4Invite): a token, link session, code and
# verified session kept only as SHA-256 digests, the code's lifetime and
# tries, delivery results, and the access log.
#
# The including class defines:
#   LINK_RULES: a module with OTP_MAX_ATTEMPTS, SESSION_LIFETIME
#   ACCESS_EVENT_TYPES
#   self.otp_key_purpose: the key derivation label for the code HMAC
#   self.otp_key_credential: the credentials key that overrides it
#   #unavailable_error: what a closed link raises
module EmailedFormLink
  extend ActiveSupport::Concern

  STATUSES = %w[pending completed revoked expired].freeze
  DELIVERY_STATUSES = %w[unknown sent captured skipped failed delivered delayed bounced complained].freeze
  PROVIDER_DELIVERY_STATUSES = %w[delivered delayed bounced complained failed].freeze
  FINAL_DELIVERY_STATUSES = %w[bounced complained].freeze
  SOFT_BOUNCES = %w[transient soft].freeze
  DIGEST = /\A[0-9a-f]{64}\z/

  included do
    scope :recent_first, -> { order(created_at: :desc, id: :desc) }
    scope :active_pending, -> { where(status: "pending").where("expires_at > ?", Time.current) }

    # A final bounce or complaint (not a soft bounce): that address gets no more mail.
    # A link table without bounce types treats every bounce as final.
    scope :blocking_delivery, lambda {
      relation = where(delivery_status: FINAL_DELIVERY_STATUSES)
      next relation unless column_names.include?("bounce_type")

      relation.where("delivery_status <> 'bounced' OR bounce_type IS NULL OR LOWER(BTRIM(bounce_type)) NOT IN (?)", SOFT_BOUNCES)
    }
  end

  class_methods do
    def blocking_delivery_for(company_id:, employee_id:, email:)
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
    def blocked_addresses_by_employee(company_id:, employee_ids:)
      where(company_id: company_id, employee_id: employee_ids).blocking_delivery
        .pluck(:employee_id, Arel.sql("LOWER(BTRIM(recipient_email))"))
        .each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) { |(id, email), by| by[id] << email }
    end

    def digest_token(raw_token)
      return nil if raw_token.blank?

      Digest::SHA256.hexdigest(raw_token.to_s)
    end

    def digest_otp(code, token_digest:)
      return nil if code.blank? || token_digest.blank?

      OpenSSL::HMAC.hexdigest("SHA256", otp_hmac_key, "#{token_digest}:#{code.to_s.strip}")
    end

    def otp_hmac_key
      Rails.application.credentials[otp_key_credential].presence ||
        ActiveSupport::KeyGenerator.new(Rails.application.secret_key_base).generate_key(otp_key_purpose, 32)
    end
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

    !SOFT_BOUNCES.include?(try(:bounce_type).to_s.strip.downcase)
  end

  def otp_locked_out?
    otp_attempts >= self.class::LINK_RULES::OTP_MAX_ATTEMPTS
  end

  def otp_expired?(at: Time.current)
    otp_expires_at.nil? || otp_expires_at <= at
  end

  # The digest is this link's emailed token's, compared in constant time.
  def token_digest?(digest)
    same_digest?(digest, token_digest)
  end

  # The digest names this link's verified session, current or lapsed.
  def session_digest?(digest)
    same_digest?(digest, otp_session_digest)
  end

  def usable_session_digest?(digest, at: Time.current)
    session_digest?(digest) && otp_verified_at.present? && otp_verified_at > at - self.class::LINK_RULES::SESSION_LIFETIME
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
    raise ArgumentError, "Unknown access event: #{event}" unless self.class::ACCESS_EVENT_TYPES.include?(event.to_s)

    entry = {
      "event" => event.to_s,
      "at" => at.utc.iso8601,
      "ip" => ip_address.to_s.presence,
      "user_agent" => user_agent.to_s.truncate(250).presence,
      "step" => step.to_s.presence
    }.compact
    with_lock do
      raise unavailable_error unless usable?

      update!(access_events: Array(access_events) + [ entry ])
    end
  end

  private

  def same_digest?(given, stored)
    given.present? && stored.present? && ActiveSupport::SecurityUtils.secure_compare(given, stored)
  end
end
