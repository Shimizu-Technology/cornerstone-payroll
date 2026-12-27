# frozen_string_literal: true

# A support session (View As, or Clerk's Sign in as) only looks. The server
# sees the other person's login, so an invite, a new login or a change to
# someone's sign-in or access would look like it came from them. View As is
# already refused as read only (ViewAsEnforcement); this refuses Sign in as
# with the same answer the employee app and forms tracker give (code
# "impersonated").
module SupportSessionRefusal
  extend ActiveSupport::Concern

  ACCESS_MESSAGE = "Exit Sign in as first. Invites and changes to someone's sign-in or access go out under your own sign-in."

  private

  # Usable as a before_action. Returns true when it rendered the refusal.
  def refuse_support_session!(message: ACCESS_MESSAGE)
    return false unless Current.impersonated_session?

    render json: { error: message, code: "impersonated" }, status: :forbidden
    true
  end
end
