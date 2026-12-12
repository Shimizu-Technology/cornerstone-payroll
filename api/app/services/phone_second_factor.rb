# frozen_string_literal: true

# The second step for a phone sign-in login (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
#
# Its first factor is a text code to its sign-in phone, so a second text code
# to that same phone proves nothing more. Its second factor must be an
# authenticator app, or text codes to a different phone. Clerk sends second-
# step text codes only to phones reserved for two-step sign-in, so the rule
# reads the Clerk account: an authenticator or another reserved phone, and
# the sign-in phone itself never reserved.
#
# The session token can't say which second factor a Clerk account has, so
# this asks Clerk's Backend API; a pass is remembered per session for
# CACHE_TTL. A refusal or a Clerk failure is never cached, and a Clerk failure
# refuses (fails closed), for phone logins only; every other login is judged
# by MfaPolicy alone.
module PhoneSecondFactor
  CACHE_TTL = 5.minutes

  module_function

  def verified?(user, payload, clerk: ClerkInvitationService.new, cache: Rails.cache)
    return false unless user.respond_to?(:phone_sign_in?) && user.phone_sign_in? && payload.is_a?(Hash)

    # The session's own Clerk user: the bound one, or the one being bound
    # at sign-up (PayrollInvitation checks it is the one made for this login).
    subject = payload["sub"]
    return false unless subject.is_a?(String) && ClerkInvitationService::SUBJECT_PATTERN.match?(subject)
    return false if user.clerk_id.present? && user.clerk_id != subject

    sid = payload["sid"]
    key = [ "phone_second_factor", user.id, subject, Digest::SHA256.hexdigest(sid) ].join(":") if sid.is_a?(String) && sid.present?
    cached = read(cache, key)
    return cached unless cached.nil?

    known = Current.clerk_user_snapshots&.key?(subject)
    clerk_user = known ? snapshot(subject) : clerk.fetch_user(subject)
    # Remembered even when Clerk couldn't answer, so one request asks once.
    remember(clerk_user, subject: subject) unless known
    return false unless clerk_user.is_a?(Hash)

    # Only a pass is remembered, so setting up an authenticator counts at once.
    result = acceptable?(user, ClerkInvitationService.phone_summary(clerk_user))
    write(cache, key, true) if result
    result
  end

  # A Clerk user read earlier in this request (this request only).
  # subject: the id asked for, when Clerk had no answer (stored as nil).
  def remember(clerk_user, subject: nil)
    id = clerk_user.is_a?(Hash) ? clerk_user["id"] : subject
    return unless id.is_a?(String)

    Current.clerk_user_snapshots = (Current.clerk_user_snapshots || {}).merge(id => (clerk_user if clerk_user.is_a?(Hash)))
  end

  def snapshot(subject)
    Current.clerk_user_snapshots&.dig(subject)
  end

  def acceptable?(user, summary)
    return false unless summary.is_a?(Hash)

    reserved = Array(summary[:second_factor_phones])
    return false if reserved.include?(user.sign_in_phone_e164)

    summary[:totp_enabled] == true || (reserved - [ user.sign_in_phone_e164 ]).any?
  end

  def read(cache, key)
    return if key.nil? || cache.nil?

    true if cache.read(key) == true
  rescue StandardError
    nil
  end

  def write(cache, key, value)
    cache.write(key, value, expires_in: CACHE_TTL) if key && cache
  rescue StandardError
    nil
  end
end
