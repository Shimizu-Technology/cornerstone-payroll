# frozen_string_literal: true

module Books
  # Firm staff with payroll operations for the client, read fresh from the
  # database. Client logins, employees and other firms get nothing.
  module Access
    module_function

    # [ staff user, company ID ], or nil.
    def find(user:, company_id:)
      actor = User.find_by(id: user&.id, organization_id: user&.organization_id, active: true)
      return unless StaffRolePolicy.allowed?(actor, :payroll_operations) &&
        actor.payroll_access_allowed?(deactivate_closed_practice: false)

      companies = Company.where(organization_id: actor.organization_id, id: actor.accessible_company_ids)
      id = companies.where(id: company_id).pick(:id)
      [ actor, id ] if id
    end
  end
end
