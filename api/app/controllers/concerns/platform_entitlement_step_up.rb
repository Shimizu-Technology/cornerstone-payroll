# frozen_string_literal: true

# Shared impersonation refusal and unconditional fresh second-factor step-up
# for Platform Admin entitlement mutations. Unlike RecentVerification's default
# step-up (which relaxes to first_factor when REQUIRE_MFA=false), entitlement
# writes always require a fresh second factor.
module PlatformEntitlementStepUp
  extend ActiveSupport::Concern
  include RecentVerification

  private

  def forbid_entitlement_impersonation!
    return unless impersonated_session?

    render json: {
      error: "Exit Sign in as before changing platform entitlements.",
      code: Current.view_as_grant.present? ? "view_as_forbidden" : "impersonation_forbidden"
    }, status: :forbidden
  end

  def require_unconditional_second_factor!
    return true if @clerk_token_payload.is_a?(Hash) &&
      !@clerk_token_payload.key?("act") &&
      MfaPolicy.recently_verified_second_factor?(@clerk_token_payload)

    render_entitlement_second_factor_required
    false
  end

  def render_entitlement_second_factor_required
    if impersonated_session?
      render json: {
        error: "Exit Sign in as before changing platform entitlements.",
        code: Current.view_as_grant.present? ? "view_as_forbidden" : "impersonation_forbidden"
      }, status: :forbidden
    elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
      render_enrollment_required(
        message: "Set up two-step sign-in on your own account before changing platform entitlements."
      )
    else
      render_reverification_required(level: "second_factor")
    end
  end

  def render_entitlement_conflict(error)
    render json: {
      error: error.message,
      code: error.code,
      requires_confirmation: error.requires_confirmation,
      confirmation_flags_required: error.confirmation_flags_required,
      conflicts: error.conflicts
    }, status: :conflict
  end
end
