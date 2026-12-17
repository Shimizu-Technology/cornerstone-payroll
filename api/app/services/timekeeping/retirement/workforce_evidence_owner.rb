# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Who may search, retrieve and hold retained workforce evidence (p5.01,
    # #897): the records owner is a firm admin with external workforce history
    # access (the same role that verifies and retrieves original snapshot
    # records), an active login with payroll access, assigned to the company.
    # Read fresh every time, so a revoked role or assignment takes effect on
    # the next call, including calls made after a request was authorized.
    module WorkforceEvidenceOwner
      CAPABILITY = :manage_external_workforce_history

      module_function

      def allowed?(user, company)
        return false unless user && company

        User.uncached do
          actor = User.find_by(id: user.id)
          actor.present? && actor.active? && StaffRolePolicy.allowed?(actor, CAPABILITY) &&
            actor.payroll_access_allowed?(deactivate_closed_practice: false) && actor.can_access_company?(company.id)
        end
      end

      def require!(user, company)
        return user if allowed?(user, company)

        raise ExternalWorkforceHistory::Error.new("records_owner_required",
          "Only an authorized records owner for this company can use retained workforce evidence.", status: :forbidden)
      end
    end
  end
end
