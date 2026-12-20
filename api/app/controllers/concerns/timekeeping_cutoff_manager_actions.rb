# frozen_string_literal: true

# The active timekeeping cutoff for managers (p3.06, #879), shared by the
# staff, client and company-scoped supervisor controllers. Dark unless
# Timekeeping::Cutoff.enabled? for the company; acknowledging never touches
# clocking.
module TimekeepingCutoffManagerActions
  extend ActiveSupport::Concern

  included do
    include RecentVerification

    prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
    before_action :require_cutoff_enabled!
    before_action :require_cutoff_viewer!

    rescue_from ModuleSwitch::Off, with: :render_cutoff_off
    rescue_from Timekeeping::Cutoff::Error, with: :render_cutoff_error
  end

  def show
    render json: cutoff_payload
  end

  def acknowledge
    return render_cutoff_impersonated if impersonated_session?

    skip_default_audit_log!
    input = request.request_parameters
    notice = Timekeeping::Cutoff.acknowledge!(
      company: current_company, notice_id: input["notice_id"], stage: input["stage"],
      surface: cutoff_surface, user: current_user
    )
    render json: { notice: notice }
  end

  private

  def cutoff_payload
    Timekeeping::CutoffManagerView.payload(company: current_company, viewer: current_user, audience: timekeeping_audience)
  end

  def require_cutoff_enabled!
    render_cutoff_off unless current_company && Timekeeping::Cutoff.enabled?(current_company)
  end

  def require_cutoff_viewer!
    return if Timekeeping::ShiftReview.can_review_company?(
      user: current_user, company: current_company, request_method: request.method, action_name: action_name,
      audience: timekeeping_audience
    ) || Timekeeping::LockAuthority.allowed?(user: current_user, company: current_company, audience: timekeeping_audience)

    render json: { code: "cutoff_forbidden", error: "You can't view this company's timekeeping cutoff." }, status: :forbidden
  end

  def render_cutoff_off
    render json: { code: "module_switched_off", error: "Cutoff notices are switched off for this company." }, status: :not_found
  end

  def render_cutoff_error(error)
    render json: { code: error.code, error: error.message }, status: error.status
  end

  # View as and Clerk "act" (sign in as) sessions are someone else's hands:
  # they can read the cutoff but never change or acknowledge it for the person.
  def render_cutoff_impersonated
    render json: {
      code: "cutoff_forbidden",
      error: "Exit View as or Sign in as before changing or acknowledging the cutoff."
    }, status: :forbidden
  end
end
