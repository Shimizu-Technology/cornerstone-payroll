# frozen_string_literal: true

module AgencyNotices
  class EligibleAssigneesQuery
    def self.call(company:)
      return [] unless company&.active? && company.organization&.active? && !company.practice_copy? && !company.legacy_demo?

      User.uncached do
        candidates = User.active
          .where(organization_id: company.organization_id, role: PortalNotifications::Recipients::STAFF_ROLES)
          .order(:name, :id)
          .to_a

        candidates.select do |candidate|
          CompanyStaffAccess.active_staff_for_company?(
            user_id: candidate.id,
            company: company,
            capability: :payroll_operations
          )
        end.map do |staff|
          {
            id: staff.id,
            name: staff.name,
            email: staff.email,
            role: staff.role
          }
        end
      end
    end
  end
end
