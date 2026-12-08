# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Kiosk PIN help (#877) for a company-scoped time supervisor: only
      # workers in their own review groups, never their own PIN. Shows worker
      # numbers and lock times, nothing about pay.
      class KioskPinsController < BaseController
        include KioskPinHelpActions

        private

        def pin_help_scope
          Timekeeping::KioskPinHelp::SUPERVISOR_SCOPE
        end

        # Rereads the login and its company assignment under the locks, as
        # ShiftReview does for a supervisor's review write.
        def pin_help_authorizer
          lambda do |locked_company|
            actor = User.lock("FOR SHARE").find_by(id: current_user.id)
            locked_company.company_assignments.where(user_id: actor&.id).lock("FOR SHARE").load
            allowed = actor&.active? && actor.time_supervisor? && actor.payroll_access_allowed? &&
              Timekeeping::ShiftReview.supervisor_can_review_company?(user: actor, company: locked_company)
            unless allowed
              raise Timekeeping::Kiosk::ForbiddenError.new(
                "company_context_unavailable", "This company is unavailable or your supervisor access has changed."
              )
            end

            actor
          end
        end
      end
    end
  end
end
