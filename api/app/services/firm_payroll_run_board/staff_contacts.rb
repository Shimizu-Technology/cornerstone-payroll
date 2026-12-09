# frozen_string_literal: true

module FirmPayrollRunBoard
  # Each company's assigned staff contact for pre-commit runs: the active
  # Account lead, else the backup, else nobody. A listed user only counts while
  # they are an active staff user in the company's organization with payroll
  # operations access and current access to that company (CompanyStaffAccess
  # rules, evaluated for every board company in a fixed number of queries).
  class StaffContacts
    ROLE_ORDER = %w[lead backup].freeze

    def initialize(companies)
      @companies = companies.index_by(&:id)
    end

    # { company_id => { user_id:, name:, team_role: } }
    def by_company
      return {} if @companies.empty?

      rows = PortalNotificationRecipient.where(company_id: @companies.keys, team_role: ROLE_ORDER)
        .includes(user: :organization).to_a
      users = rows.filter_map(&:user).uniq(&:id)
      return {} if users.empty?

      assignments = CompanyAssignment.joins(:company).where(user_id: users.map(&:id))
        .pluck(:user_id, :company_id, :expires_at, Arel.sql(Company::OPERATING_SQL))
        .group_by(&:first)
      now = Time.current

      rows.group_by(&:company_id).each_with_object({}) do |(company_id, company_rows), result|
        company = @companies.fetch(company_id)
        chosen = ROLE_ORDER.lazy.filter_map do |role|
          row = company_rows.find { |candidate| candidate.team_role == role }
          row if row&.user && eligible?(row.user, company, assignments.fetch(row.user_id, []), now)
        end.first
        next unless chosen

        result[company_id] = { user_id: chosen.user_id, name: chosen.user.name, team_role: chosen.team_role }
      end
    end

    private

    def eligible?(user, company, assignments, now)
      return false unless user.active? && PortalNotifications::Recipients::STAFF_ROLES.include?(user.role)
      return false unless user.organization_id == company.organization_id
      return false unless user.payroll_access_allowed?(deactivate_closed_practice: false)
      return false unless StaffRolePolicy.allowed?(user, :payroll_operations, company: company)
      return true if user.organization_admin?

      active = assignments.select { |(_, _, expires_at, _)| expires_at.nil? || expires_at > now }
      governed = user.explicit_company_assignments? || assignments.any? { |(_, _, _, operating)| operating }
      if governed || active.any?
        active.any? { |(_, assigned_company_id, _, _)| assigned_company_id == company.id }
      else
        user.company_id == company.id
      end
    end
  end
end
