# frozen_string_literal: true

# Signs a request in with a practice pass (PracticeSession). Only
# ApplicationController and the employee portal's base controller include this.
# Everything else that verifies a token reads a pass as an invalid one and
# answers 401, so keep it out of those.
#
# The pass is checked before any other sign-in step. Any failure is a 401 and
# there is no other identity to fall back to: the request carries nothing of
# the super admin's.
module PracticePassSignIn
  extend ActiveSupport::Concern

  # What a client login uses outside api/v1/client.
  CLIENT_ACTIONS = {
    "api/v1/auth" => %w[me],
    "api/v1/companies" => %w[index],
    "api/v1/release_notes" => %w[index unread_count screenshot mark_read],
    "api/v1/notification_settings" => %w[show update]
  }.freeze
  # A change to someone's sign-in, or, for the in-person W-4, one that ends a
  # real Clerk session.
  REFUSED_ACTIONS = {
    "api/v1/employee_portal/account" => %w[claim],
    "api/v1/employee_portal/profile" => %w[start_email confirm_email update_phone],
    "api/v1/client/employee_w4_assisted_sessions" => %w[create]
  }.freeze
  ASSISTED_W4_MESSAGE = "In-person W-4 signing hands the device over by signing you out, so it can't run while you're practicing."

  included do
    prepend_before_action :sign_in_practice_pass
    rescue_from PracticeSession::SignInChangeRefused, with: :refuse_practice_sign_in_change
  end

  private

  def sign_in_practice_pass
    token = request.headers["Authorization"].to_s[/\ABearer (\S+)\z/, 1]
    return unless PracticeSession.pass?(token)
    return practice_pass_refused unless practice_pass_enforceable?

    admission = PracticeSession.admit(token, origin: request.headers["Origin"])
    return practice_pass_refused unless admission && practice_surface?(admission.session) && practice_company_named?(admission.session)

    @practice_admission = admission
    Current.practice_session = admission.session
    refuse_practice_sign_in_change if REFUSED_ACTIONS.fetch(controller_path, []).include?(action_name)
  end

  # With sign-in switched off (development only) the app picks a user itself.
  def practice_pass_enforceable?
    !(respond_to?(:auth_disabled?, true) && auth_disabled?)
  end

  # The claims the sign-in filters go on to check like any others.
  def practice_pass_claims
    @practice_admission&.claims
  end

  def practice_surface?(session)
    return %w[show destroy].include?(action_name) if controller_path == "api/v1/practice_sessions"
    return controller_path.start_with?("api/v1/employee_portal/") && controller_path != "api/v1/employee_portal/reactivations" if session.employee_app?

    controller_path.start_with?("api/v1/client/") || CLIENT_ACTIONS.fetch(controller_path, []).include?(action_name)
  end

  # admit has just proved the person reaches this company and no other, so a
  # request naming another is never theirs. From here the request is held to
  # the session's company by Current.pinned_company_id.
  def practice_company_named?(session)
    [ nil, session.company_id.to_s ].include?(request.headers["X-Company-Id"]) &&
      [ nil, session.company.organization_id.to_s ].include?(request.headers["X-Organization-Id"])
  end

  def practice_pass_refused
    render json: { error: PracticeSession::ENDED_MESSAGE, code: "practice_session_ended" }, status: :unauthorized
  end

  def refuse_practice_sign_in_change(_error = nil)
    message = controller_path.end_with?("employee_w4_assisted_sessions") ? ASSISTED_W4_MESSAGE : PracticeSession::SIGN_IN_MESSAGE
    render json: { error: message, code: "practice_sign_in_change" }, status: :forbidden
  end
end
