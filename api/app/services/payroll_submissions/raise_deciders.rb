# frozen_string_literal: true

module PayrollSubmissions
  # The people at the firm who can approve or decline this client's raises, so
  # someone who can't knows who to ask. Names only, and only ever sent to the
  # firm's own staff.
  class RaiseDeciders
    SHOWN = 3

    # { names: up to three, more: whether others can too }
    def self.for(company)
      found = []
      candidates(company).each do |id|
        user = CompanyStaffAccess.active_staff_user(user_id: id, company: company, capability: :manage_client_configuration)
        name = user&.name.to_s.squish
        # Some accounts carry an email address where the name goes.
        next if name.blank? || name.include?("@")

        found << name
        break if found.size > SHOWN
      end
      { names: found.first(SHOWN), more: found.size > SHOWN }
    end

    # People assigned to this client come first: they know its payroll.
    def self.candidates(company)
      assigned = CompanyAssignment.active_access.where(company_id: company.id).pluck(:user_id).to_set
      User.where(organization_id: company.organization_id, active: true, role: PortalNotifications::Recipients::STAFF_ROLES)
        .order(:name, :id).pluck(:id).partition { |id| assigned.include?(id) }.flatten
    end
    private_class_method :candidates
  end
end
