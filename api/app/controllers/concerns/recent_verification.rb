# frozen_string_literal: true

# Step-up before a sensitive change. MfaPolicy decides what counts: a fresh
# second factor with REQUIRE_MFA on, a fresh first factor (password or email
# code, through Clerk reverification) while it's off. The 403 tells Clerk
# which level to prompt for.
module RecentVerification
  extend ActiveSupport::Concern

  private

  def impersonated_session?
    Current.view_as_grant.present? || @clerk_token_payload&.key?("act") == true
  end

  def require_direct_recent_verification!(impersonation_error: "Exit Sign in as before changing client approval.")
    if impersonated_session?
      return render json: { error: impersonation_error }, status: :forbidden
    end

    require_recent_verification!
  end

  # Always requires the caller's own fresh second factor (even when REQUIRE_MFA=false)
  # and rejects both View-As and Clerk `act` impersonation.
  def require_direct_second_factor_verification!(
    impersonation_error: "Exit Sign in as before changing platform entitlements.",
    enrollment_message: "Set up two-step sign-in on your own account before changing platform entitlements."
  )
    return head :unauthorized unless current_user
    if impersonated_session?
      return render json: { error: impersonation_error, code: "impersonated" }, status: :forbidden
    end
    return if MfaPolicy.recently_verified_second_factor?(@clerk_token_payload)

    if !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
      render_enrollment_required(message: enrollment_message)
    else
      render_reverification_required(level: "second_factor")
    end
  end

  def require_recent_verification!
    return head :unauthorized unless @current_user
    # A support session calling an action it may not use is refused when the
    # action starts (SupportSessionRefusal), so it isn't asked to verify first.
    return if respond_to?(:support_session_refusal_pending?, true) && support_session_refusal_pending?
    return if MfaPolicy.recently_step_up_verified?(@clerk_token_payload, user: @current_user)

    # With MFA on, Clerk would accept a fresh password for an unenrolled user
    # and retry, and this check would refuse it again. Send them to
    # enrollment instead. With MFA off nobody needs to enroll, except a phone
    # sign-in login, which always needs a second factor.
    second_factor = MfaPolicy.enabled? || MfaPolicy.phone_login?(@current_user)
    if second_factor && !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
      return render_enrollment_required
    end

    render_reverification_required(level: MfaPolicy.step_up_level(user: @current_user))
  end

  # Clerk's reverification 403, which its client turns into a prompt for the
  # given level and a retry.
  def render_reverification_required(level:)
    render json: {
      clerk_error: {
        type: "forbidden",
        reason: "reverification-error",
        metadata: { reverification: { level: level, afterMinutes: MfaPolicy::STEP_UP_MAX_AGE_MINUTES } }
      }
    }, status: :forbidden
  end

  def render_enrollment_required(message: "Set up two-step sign-in to make this change.")
    render json: { error: message, code: MfaPolicy::ENROLLMENT_REQUIRED_CODE }, status: :forbidden
  end
end
