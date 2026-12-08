# frozen_string_literal: true

# Whether an organization has an active organization admin with two-step
# sign-in set up (#970). Payroll stores no enrollment state: a session token
# carries two_factor_enabled, but readiness is checked on someone else's
# behalf, so this asks Clerk about each bound org_admin login in turn and
# stops at the first one enrolled. Clerk not answering is :unknown, which
# readiness treats as not ready.
module OrganizationAdminMfaEnrollment
  MAX_ADMINS_CHECKED = 10

  module_function

  # :enrolled, :not_enrolled (no bound org_admin has a second factor) or
  # :unknown (Clerk isn't configured or couldn't answer for an admin).
  def status(organization, clerk: ClerkInvitationService.new)
    admins = User.active
      .where(organization_id: organization.id, role: User.roles.fetch("org_admin"))
      .where.not(clerk_id: nil).where.not("clerk_id LIKE 'pending\\_%'")
      .order(:id).limit(MAX_ADMINS_CHECKED).pluck(:clerk_id)
    return :not_enrolled if admins.empty?
    return :unknown unless clerk.configured?

    unknown = false
    admins.each do |subject|
      lookup = clerk.lookup_user(subject)
      if lookup.nil?
        unknown = true
      elsif lookup[:user].is_a?(Hash) && lookup[:user]["two_factor_enabled"] == true
        return :enrolled
      end
    end
    unknown ? :unknown : :not_enrolled
  end
end
