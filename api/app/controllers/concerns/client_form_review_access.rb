# frozen_string_literal: true

# Shared gate for the client W-4 and W-9 review screens (onboarding spec v5
# §4, §5). The client namespace already refuses viewer writes and
# unentitled writes; these screens are closed to viewers for reads too.
#
# - The company's release gate (hr.form_requests) or the form's own switch
#   off: 404, the same answer as before these routes existed, so a real
#   client sees no change while the gate is off.
# - Gate on, but ClientManagerPolicy refuses (a viewer, View As, Sign in as,
#   another organization, or the client's setting turned off): 403.
#
# Decisions re-check the policy under their locks (W9ReviewDecision,
# EmployeeChangeRequest#authorized_review_actor!).
module ClientFormReviewAccess
  extend ActiveSupport::Concern

  include RecentVerification

  included do
    before_action :private_response!
    before_action :require_form_review_gate!
    before_action :authorize_form_review!
  end

  private

  def form_review_action
    raise NotImplementedError
  end

  def form_switch_key
    raise NotImplementedError
  end

  def private_response!
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
  end

  def require_form_review_gate!
    return if current_company && ModuleSwitch.on?(current_company, form_switch_key) &&
      ClientManagerPolicy.gate_open?(current_company, form_review_action)

    render json: { error: "Not found", code: "module_switched_off" }, status: :not_found
  end

  def authorize_form_review!
    reason = ClientManagerPolicy.denial_reason(current_user, form_review_action, company: current_company)
    return unless reason

    render json: { error: ClientManagerPolicy.refusal_message(reason), code: "client_manager_#{reason}" }, status: :forbidden
  end

  # A full copy also needs the client's full-copy setting, a reason, and the
  # manager's own fresh second factor, even where two-step sign-in isn't
  # required to log in.
  def require_full_copy_access!
    reason = ClientManagerPolicy.denial_reason(current_user, :full_form_copy, company: current_company)
    if reason
      return render json: { error: ClientManagerPolicy.refusal_message(reason), code: "client_manager_#{reason}" },
        status: :forbidden
    end

    require_direct_second_factor_verification!(
      impersonation_error: "Exit Sign in as before opening a full copy.",
      enrollment_message: "Set up two-step sign-in on your own account before opening a full copy."
    )
  end

  def full_copy_reason
    params[:reason].to_s
  end
end
