# frozen_string_literal: true

module FulfillmentSteps
  # Fresh, unmemoized check that an actor may act on one company's
  # fulfillment steps. Re-reads the user, company and assignments, so a
  # deactivation or revoked assignment takes effect inside the lock even if
  # the request authorized the user earlier. A platform super admin from
  # another organization keeps access, as everywhere else in the admin API.
  module ActorAccess
    module_function

    def allowed?(actor, company, capability)
      return false if actor.nil? || company.nil?

      fresh = User.uncached { User.find_by(id: actor.id) }
      return false unless fresh&.active? && fresh.payroll_access_allowed?
      return StaffRolePolicy.allowed?(fresh, capability, company: company) if fresh.super_admin?

      CompanyStaffAccess.active_staff_for_company?(user_id: fresh.id, company: company, capability: capability)
    end
  end
end
