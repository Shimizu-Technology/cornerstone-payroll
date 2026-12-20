# frozen_string_literal: true

# The second step for a phone sign-in login (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4).
#
# A phone login signs in with its phone number and a password (first factor,
# knowledge), then a text code to that phone (second factor, possession), or
# an authenticator app. That is two factors only while Clerk never takes a
# text code as a first factor for a phone (ClerkPhoneSignInGuard), and only
# for an account that has a password. So the rule reads the Clerk account:
# a password, and a second step (a phone reserved for it, or an
# authenticator app), with the instance guard passing.
#
# The session token can't say which second factor an account has, so this
# asks Clerk's Backend API; a pass is remembered per session for CACHE_TTL. A
# refusal or a Clerk failure is never cached, and a Clerk failure refuses
# (fails closed), for phone logins only; every other login is judged by
# MfaPolicy alone.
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

    # Turning the company's setting off turns its phone logins off at once.
    return false unless EmployeeLinks.phone_sign_in_on_for?(user)

    # Checked before the per-session pass, so a dashboard change that makes a
    # text code a first factor shuts phone logins out within the guard's
    # own short cache.
    return false unless ClerkPhoneSignInGuard.safe?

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

  # Also the shape the account was bound with, on every check: its one
  # verified phone is the login's, and nothing else could sign it in or reset
  # its password (no email, social, web3 or username login). An email added
  # later would bring a password reset by email that skips the phone.
  def acceptable?(user, summary)
    return false unless summary.is_a?(Hash) && summary[:password_enabled] == true
    return false unless summary[:totp_enabled] == true || Array(summary[:second_factor_phones]).any?
    # A phone no longer kept for the second step: Clerk may then let a text
    # replace the password, even with an authenticator app set up.
    return false if Array(summary[:sign_in_phones]).any?
    return false unless user.respond_to?(:sign_in_phone_e164) && summary[:verified_phones] == [ user.sign_in_phone_e164 ]
    return false unless summary[:email_count].to_i.zero? && !summary[:other_logins]

    ClerkPhoneSignInGuard.safe?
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
