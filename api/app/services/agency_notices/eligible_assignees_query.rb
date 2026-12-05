# frozen_string_literal: true

module AgencyNotices
  class EligibleAssigneesQuery
    def self.call(company:, actor:, organization_id: actor&.organization_id)
      fetch(company: company, actor: actor, organization_id: organization_id).last
    end

    def self.fetch(company:, actor:, organization_id: actor&.organization_id)
      company_id = company.is_a?(Company) ? company.id : company
      return [ false, [] ] if company_id.blank? || actor&.id.blank? || organization_id.blank?

      authorized, eligible = QueueQuery.with_consistent_read_snapshot do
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

          eligible_candidates = candidates.select do |candidate|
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

          [ true, eligible_candidates ]
        else
          [ false, [] ]
        end
      end

      return [ false, [] ] unless authorized

      # Confirm requester access on a fresh live read outside the REPEATABLE READ
      # snapshot so revocations, role downgrades, or deactivations committed after
      # the snapshot opened never leak staff names or emails.
      still_authorized = ApplicationRecord.uncached do
        QueueQuery.accessible_companies_relation(
          actor,
          organization_id: organization_id
        ).where(id: company_id).exists?
      end
      return [ false, [] ] unless still_authorized

      [ true, eligible ]
    end
  end
end
