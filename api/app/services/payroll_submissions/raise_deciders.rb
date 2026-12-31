# frozen_string_literal: true

module PayrollSubmissions
  # Who at the firm can approve or decline this client's raises, so someone
  # who can't knows who to ask. Names only, and only ever sent to the firm's
  # own staff.
  class RaiseDeciders
    SHOWN = 3
    CAPABILITY = :manage_client_configuration

    # The rules the approve action itself follows: the role or a Client
    # management grant, then a test workspace's own access levels.
    def self.can_decide?(user, company)
      StaffRolePolicy.allowed?(user, CAPABILITY, company: company) &&
        TestWorkspaceAccessPolicy.allowed?(user: user, company: company, request_method: "POST", capability: CAPABILITY)
    end

    # { names: up to three, more: whether others can too }. People assigned to
    # this client come first: they know its payroll. Stops at the fourth.
    def self.for(company)
      return { names: [], more: false } unless company.active? && company.organization&.active?

      grants = CompanyAssignment.active_access.where(company_id: company.id)
      assigned = grants.pluck(:user_id).to_set
      found = candidates(company, grants).partition { |user| assigned.include?(user.id) }.flatten.lazy.filter_map do |user|
        name = user.name.to_s.squish
        # Some accounts carry an email address where the name goes.
        next if name.blank? || name.include?("@")
        next unless user.payroll_access_allowed? && (user.organization_admin? || assigned.include?(user.id) || user.can_access_company?(company.id))

        name if can_decide?(user, company)
      end.first(SHOWN + 1)
      { names: found.first(SHOWN), more: found.size > SHOWN }
    end

    # One query for everybody worth checking, so people who can't be the
    # answer are never looked up one by one.
    def self.candidates(company, grants)
      grants = grants.where(workspace_access_level: "workspace_admin") if company.practice_copy?
      staff = User.where(organization_id: company.organization_id, active: true)
      managers = staff.where(role: "manager")
      staff.where(role: TestWorkspaceAccessPolicy::ADMIN_ROLES)
        .or(managers.where(company_id: company.id)).or(managers.where(id: grants.select(:user_id)))
        .or(staff.where(role: "accountant", id: grants.where(client_management: true).select(:user_id)))
        .preload(:organization).order(:name, :id).to_a
    end
    private_class_method :candidates
  end
end
