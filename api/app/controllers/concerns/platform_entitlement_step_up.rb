# frozen_string_literal: true

# Shared impersonation refusal, unconditional fresh second-factor step-up,
# update execution, result rendering, and error rescue ladder for Platform
# Admin entitlement mutations. Unlike RecentVerification's default step-up
# (which relaxes to first_factor when REQUIRE_MFA=false), entitlement writes
# always require a fresh second factor.
module PlatformEntitlementStepUp
  extend ActiveSupport::Concern
  include RecentVerification

  private

  def forbid_entitlement_impersonation!
    return unless impersonated_session?

    render_entitlement_impersonation_forbidden
  end

  def render_entitlement_impersonation_forbidden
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
      render_entitlement_impersonation_forbidden
    elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
      render_enrollment_required(
        message: "Set up two-step sign-in on your own account before changing platform entitlements."
      )
    else
      render_reverification_required(level: "second_factor")
    end
  end

  def perform_entitlement_update(present_view:, present_applied:)
    skip_default_audit_log!
    dry_run = ActiveModel::Type::Boolean.new.cast(params[:dry_run]) == true
    return unless dry_run || require_unconditional_second_factor!

    updater = PlatformEntitlements::Updater.new(
      actor: current_user,
      session_claims: @clerk_token_payload,
      impersonated: impersonated_session?
    )
    result = yield(updater, dry_run)

    if result.dry_run
      render json: {
        dry_run: true,
        can_apply: result.can_apply,
        requires_confirmation: result.requires_confirmation,
        confirmation_flags_required: result.confirmation_flags_required,
        confirmation_payload: result.conflicts[:confirmation_payload],
        current: present_view.call(result.current_view),
        proposed: present_view.call(result.proposed_view),
        conflicts: result.conflicts
      }
    else
      payload = present_applied.call(result).merge(conflicts: result.conflicts)
      payload[:cascade] = result.cascade.except(:invalidate_subdomains) if result.cascade.present?
      render json: payload
    end
  rescue PlatformEntitlements::Updater::StepUpRequired
    render_entitlement_second_factor_required
  rescue PlatformEntitlements::Updater::Forbidden => error
    render json: { error: error.message, code: "forbidden" }, status: :forbidden
  rescue PlatformEntitlements::Updater::Conflict => error
    render_entitlement_conflict(error)
  rescue PlatformEntitlements::InitialAssigner::PracticeCopyRefused => error
    render json: { error: error.message, code: "practice_copy_refused" }, status: :unprocessable_entity
  rescue PlatformEntitlements::Updater::Invalid => error
    render json: { error: error.message, code: error.code }, status: :unprocessable_entity
  rescue PlatformEntitlements::Updater::Error => error
    render json: { error: error.message, code: "entitlement_update_conflict" }, status: :conflict
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
    render json: {
      error: "Concurrent tenant update in progress; retry the entitlement change.",
      code: "entitlement_lock_conflict"
    }, status: :conflict
  rescue ActiveRecord::RecordInvalid => error
    render json: { error: error.record.errors.full_messages.join(", "), code: "invalid_entitlement" },
      status: :unprocessable_entity
  end

  def render_entitlement_conflict(error)
    render json: {
      error: error.message,
      code: error.code,
      requires_confirmation: error.requires_confirmation,
      confirmation_flags_required: error.confirmation_flags_required,
      confirmation_payload: error.conflicts[:confirmation_payload],
      conflicts: error.conflicts
    }, status: :conflict
  end
end
