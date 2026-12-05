# frozen_string_literal: true

module AgencyNotices
  class EligibleAssigneesQuery
    def self.call(company:, actor:, organization_id: actor&.organization_id)
      fetch(company: company, actor: actor, organization_id: organization_id).last
    end

    def self.fetch(company:, actor:, organization_id: actor&.organization_id)
      company_id = company.is_a?(Company) ? company.id : company
      return [ false, [] ] if company_id.blank? || actor&.id.blank? || organization_id.blank?

      QueueQuery.with_consistent_read_snapshot do
        authorized_companies = QueueQuery.accessible_companies_relation(
          actor,
          organization_id: organization_id
        ).where(id: company_id)
        authorized_company = authorized_companies.first

        if authorized_company
          candidates = User.active
            .where(
              organization_id: authorized_companies.select(:organization_id),
              role: PortalNotifications::Recipients::STAFF_ROLES
            )
            .order(:name, :id)
            .to_a

          eligible = candidates.select do |candidate|
            CompanyStaffAccess.active_staff_for_company?(
              user_id: candidate.id,
              company: authorized_company,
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

          [ true, eligible ]
        else
          [ false, [] ]
        end
      end
    end
  end
end
