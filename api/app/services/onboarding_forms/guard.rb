# frozen_string_literal: true

module OnboardingForms
  # Every tracker write refuses a session that isn't the person themselves:
  # a view-only support session (view_as) or Clerk "Sign in as" (an `act`
  # claim). The controller refuses first; the services check again so a new
  # caller can't skip it.
  module Guard
    IMPERSONATION_MESSAGE = "Exit Sign in as first. Requests to employees go out under your own sign-in."

    module_function

    def prevent_impersonated_writes!
      Current.prevent_view_as_side_effects!
      raise EmployeeLinks::Forbidden, IMPERSONATION_MESSAGE if Current.clerk_impersonated == true
    end
  end
end
