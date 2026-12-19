# frozen_string_literal: true

# Shared, unmemoized staff-access verifier. Always re-reads User, Company, and
# CompanyAssignment inside User.uncached so deactivated, cross-org, non-staff,
# or revoked/expired users cannot slip through via memoized attributes or
# User#accessible_company_ids, and never falls back to user.company_id when
# explicit CompanyAssignment rows exist and have expired.
class CompanyStaffAccess
  class << self
    def active_staff_for_company?(user_id:, company:, capability: :payroll_operations)
      active_staff_user(user_id: user_id, company: company, capability: capability).present?
    end

    def active_staff_user(user_id:, company:, capability: :payroll_operations)
      return nil if user_id.blank? || company.nil?

      User.uncached do
        fresh_company = Company.includes(:organization).find_by(id: company.id)
        return nil unless fresh_company

        user = User.includes(:organization).find_by(id: user_id)
        return nil unless eligible_staff_user?(user, fresh_company, capability)
        return nil unless company_accessible_to_staff?(user, fresh_company)

        user
      end
    end

    private

    def eligible_staff_user?(user, company, capability)
      return false unless user.present? && company.present?
      return false unless company.active? && company.organization&.active?
      return false unless PortalNotifications::Recipients::STAFF_ROLES.include?(user.role)
      return false unless user.active?
      return false unless user.payroll_access_allowed?
      return false unless user.organization_id == company.organization_id

      StaffRolePolicy.allowed?(user, capability, company: company)
    end

    def company_accessible_to_staff?(user, company)
      return true if user.organization_admin?

      assignments = CompanyAssignment.where(user_id: user.id)
      if user.governed_by_explicit_assignments?
        assignments.active_access.where(company_id: company.id).exists?
      else
        active_assignments = assignments.active_access
        if active_assignments.exists?
          active_assignments.where(company_id: company.id).exists?
        else
          user.company_id == company.id
        end
      end
    end
  end
end
