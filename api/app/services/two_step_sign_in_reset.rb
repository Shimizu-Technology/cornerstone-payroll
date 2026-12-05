# frozen_string_literal: true

# Removes a person's two-step sign-in in Clerk after they lose their phone or
# backup codes (Users > Reset two-step sign-in): every second factor (text
# codes, authenticator app, backup codes), every passkey, and, when asked,
# every active session. They set two-step sign-in up again at their next
# sign-in. Authorization, the identity check and the actor's step-up belong to
# the caller (Admin::UsersController#reset_two_step).
#
# Each step reports what happened, and the factors are read back afterwards,
# so a step Clerk didn't finish is never reported as done.
class TwoStepSignInReset
  IDENTITY_CHECK_METHODS = {
    "phone_call_on_file" => "Phone call to a number already on file",
    "in_person" => "In person"
  }.freeze

  Result = Struct.new(:outcome, :steps, :passkeys_removed, :sessions_revoked, keyword_init: true) do
    def completed? = outcome == :completed
    def changed_anything? = %i[completed incomplete].include?(outcome)
  end

  def initialize(user:, sign_out:, clerk: ClerkInvitationService.new)
    @user = user
    @sign_out = sign_out
    @clerk = clerk
  end

  def call
    subject = @user.clerk_id.to_s
    return result(:no_clerk_account) if @user.awaiting_clerk_binding? || !ClerkInvitationService::SUBJECT_PATTERN.match?(subject)
    return result(:clerk_unavailable) unless @clerk.configured?

    lookup = @clerk.lookup_user(subject)
    return result(:clerk_unavailable) if lookup.nil?
    return result(:clerk_account_not_found) if lookup[:missing]

    account = lookup.fetch(:user)
    passkey_ids = passkey_ids(account)
    second_factor = second_factor?(account)
    return result(:nothing_enrolled) if !second_factor && passkey_ids.empty?

    steps = {}
    steps[:second_factors] = if second_factor
      @clerk.disable_mfa(subject) ? "removed" : "failed"
    else
      "not_set_up"
    end

    removed = passkey_ids.count { |id| @clerk.delete_passkey(subject, id) }
    steps[:passkeys] = if passkey_ids.empty?
      "not_set_up"
    else
      removed == passkey_ids.size ? "removed" : "failed"
    end

    confirm_removed!(subject, steps)
    sessions_revoked = sign_out!(subject, steps)

    outcome = steps.values.include?("failed") ? :incomplete : :completed
    result(outcome, steps: steps, passkeys_removed: removed, sessions_revoked: sessions_revoked)
  end

  private

  def result(outcome, steps: {}, passkeys_removed: 0, sessions_revoked: 0)
    Result.new(outcome: outcome, steps: steps, passkeys_removed: passkeys_removed, sessions_revoked: sessions_revoked)
  end

  # Clerk's MFA reset is expected to take the backup codes with it; any left
  # are removed on their own. A step is only "removed" if the read-back agrees.
  def confirm_removed!(subject, steps)
    account = @clerk.lookup_user(subject)&.dig(:user)
    if account&.dig("backup_code_enabled") == true && steps[:second_factors] == "removed"
      @clerk.delete_backup_codes(subject)
      account = @clerk.lookup_user(subject)&.dig(:user)
    end

    steps[:second_factors] = "failed" if steps[:second_factors] == "removed" && (account.nil? || second_factor?(account))
    steps[:passkeys] = "failed" if steps[:passkeys] == "removed" && (account.nil? || passkey_ids(account).any?)
  end

  def sign_out!(subject, steps)
    unless @sign_out
      steps[:sessions] = "kept"
      return 0
    end

    outcome = @clerk.revoke_user_sessions(subject)
    steps[:sessions] = outcome[:success] ? "signed_out" : "failed"
    outcome[:revoked].to_i
  end

  def second_factor?(account)
    account["two_factor_enabled"] == true || account["totp_enabled"] == true || account["backup_code_enabled"] == true ||
      Array(account["phone_numbers"]).any? { |phone| phone.is_a?(Hash) && phone["reserved_for_second_factor"] == true }
  end

  def passkey_ids(account)
    Array(account["passkeys"]).filter_map { |passkey| passkey["id"] if passkey.is_a?(Hash) && passkey["id"].is_a?(String) }
  end
end
