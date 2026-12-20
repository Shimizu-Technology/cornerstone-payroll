# frozen_string_literal: true

module Timekeeping
  # Who may lock a company's time, unlock it, change time inside a lock, and
  # move or reset one pay period's cutoff (W-D). The one answer for
  # PeriodLocks, CutoffControl and ShiftReview:
  #
  # - Firm staff: super admins and organization admins always. Any other staff
  #   member (an admin, manager or accountant) only with an active grant for
  #   this company.
  # - Client portal: an assigned client manager only with an active grant.
  # - Time supervisors, viewers, View As sessions: never.
  #
  # A grant never allows changing the cutoff mode, the schedule rule or other
  # grants; those need can_administer?.
  #
  # Every check reads the grant and the person's company access fresh, so a
  # revoked or expired grant, a deactivated login or a removed assignment stops
  # working on the next use. Writers call it again with the actor and company
  # they locked: revoking a grant takes the Company row FOR NO KEY UPDATE, which
  # waits for any write already holding it.
  module LockAuthority
    CAPABILITY = :manage_time_tracking_lock
    ALWAYS_ALLOWED_ROLES = StaffRolePolicy::CAPABILITY_ROLES.fetch(CAPABILITY)

    # Why the person is allowed, kept in the audit log of what they did.
    Basis = Data.define(:source, :grant_id) do
      def metadata
        { "source" => source, "grant_id" => grant_id }.compact
      end
    end

    module_function

    def allowed?(user:, company:, audience: :staff, lock: nil)
      basis(user: user, company: company, audience: audience, lock: lock).present?
    end

    # lock: takes that row lock on the grant, for a caller writing in the same
    # transaction.
    def basis(user:, company:, audience: :staff, lock: nil)
      return if Current.view_as_grant.present?
      return unless user.is_a?(User) && company.is_a?(Company)

      ActiveRecord::Base.uncached do
        case audience
        when :staff
          next unless staff_for_company?(user, company)
          next Basis.new(source: "role", grant_id: nil) if StaffRolePolicy.allowed?(user, CAPABILITY)
        when :client
          next unless ClientAccess.available?(user, company, write: true)
        else
          next
        end

        grant = active_grant(user, company, kind: audience.to_s, lock: lock)
        grant && Basis.new(source: "grant", grant_id: grant.id)
      end
    end

    # The cutoff mode, the schedule rule and grants themselves: organization
    # and platform admins of the firm only.
    def can_administer?(user:, company:)
      return false if Current.view_as_grant.present?
      return false unless user.is_a?(User) && company.is_a?(Company)

      staff_for_company?(user, company) && StaffRolePolicy.allowed?(user, CAPABILITY)
    end

    # The side ("staff" or "client") on which this login could use a grant for
    # the company right now, or nil. Doesn't need the phone clock on, so grants
    # can be set up before a company starts clocking.
    def grantee_kind(user, company)
      return unless user.is_a?(User) && company.is_a?(Company)
      return if ALWAYS_ALLOWED_ROLES.include?(user.role)
      return "staff" if staff_for_company?(user, company)

      "client" if ClientAccess.manager?(user, company)
    end

    def staff_for_company?(user, company)
      return false if user.practice_company_id?
      return false unless user.active? && user.staff_member? && user.payroll_access_allowed?(deactivate_closed_practice: false)
      return false unless company.organization&.active?
      return false unless company.active? && company.operating? && !company.practice_copy?
      return false unless user.super_admin? || user.organization_id == company.organization_id
      return user.can_access_company?(company.id) if user.organization_admin?

      user.company_assignments.active_access.exists?(company_id: company.id)
    end

    def active_grant(user, company, kind:, lock: nil)
      scope = TimekeepingLockGrant.active.where(company_id: company.id, user_id: user.id, grantee_kind: kind)
      scope = scope.lock(lock) if lock
      scope.first
    end
  end
end
