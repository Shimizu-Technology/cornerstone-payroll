# frozen_string_literal: true

module EmployeeLinks
  # Staff replace an active phone-only login whose person has a new number
  # (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §5). The person must be checked in
  # person: a call or text to the old number proves nothing. Only staff who
  # may reset two-step sign-in, after a fresh second factor of their own
  # (Admin::EmployeeAppRolloutsController).
  #
  # 1. Payroll first, in one transaction under the EmployeeLinks lock order
  #    (company, login, link): the link is active, its login signs in by phone
  #    and opens no other employer, and a new invite could be issued. Then
  #    the login closes as phone_login_replaced with its Clerk ID and number
  #    cleared (its sessions are refused at once and the number is free), and
  #    the link is revoked.
  # 2. Clerk, after commit: end the old Clerk user's sessions and delete it.
  #    A failure here is logged and left: no login points at that Clerk user
  #    any more, so it can't open anything, and a later sign-up with the
  #    number removes it (PayrollInvitation#remove_orphan_phone_user).
  # 3. A new printed code, as a normal invite (its own locks, company first).
  #    It can't route back to the old login, which has no Clerk ID.
  class ReplacePhoneLogin
    REASON_MAX = 500
    IN_PERSON = "in_person"
    CHANGED = "This employee's app access changed while it was being replaced. Refresh and try again."
    NOT_PHONE = "Only an active login that signs in with a phone number can be replaced."
    OTHER_ACCESS = "This login also opens the app for another employer. Ask Shimizu to replace it."
    NO_ADDRESS = "The employee app address isn't set up for this company."

    def self.call(...)
      new(...).call
    end

    def initialize(link:, actor:, reason:, identity_check_method:, request: nil, clerk: ClerkInvitationService.new)
      @link = link
      @actor = actor
      @reason = reason.is_a?(String) ? reason.strip : ""
      @identity_check_method = identity_check_method.to_s
      @request = request
      @clerk = clerk
    end

    def call
      EmployeeLinks.require_staff!(@actor, @link.company)
      EmployeeLinks.require_code_issuer!(@actor, @link.company)
      raise Forbidden, "Only organization admins can replace a phone login" unless
        StaffRolePolicy.allowed?(@actor, :reset_two_step_sign_in, company: @link.company)
      raise Error, "Check who they are in person before replacing their phone login" unless @identity_check_method == IN_PERSON
      raise Error, "Give a reason for replacing this phone login" if @reason.empty?
      raise Error, "Keep the reason to #{REASON_MAX} characters or fewer" if @reason.length > REASON_MAX
      raise Error, "The employee app isn't turned on for this company" unless @link.portal_enabled?

      subject = close!
      remove_from_clerk(subject)
      Invite.call(employee: @link.employee.reload, actor: @actor, delivery: "code", request: @request)
    end

    private

    def close!
      ApplicationRecord.transaction do
        EmployeeLinks.lock_company!(@link.company)
        raise Error, CHANGED unless Close.lock_link_and_login!(@link)

        login = @link.user
        raise Error, NOT_PHONE unless @link.active? && login&.phone_sign_in? && login.active? && login.clerk_id.present?
        raise Error, OTHER_ACCESS if other_access?(login)
        # Everything the new invite needs, before anything is closed.
        raise Error, "Only active employees can get a new sign-up code" unless @link.employee.active?
        InviteEligibility.check!(@link.employee)
        raise Error, NO_ADDRESS unless AppUrl.origin_for(@link.company)

        subject = login.clerk_id
        phone_last4 = login.sign_in_phone_e164.last(4)
        # The login closes first, so Close.revoke! records no last-link closure.
        login.update!(active: false, deactivation_reason: "phone_login_replaced", clerk_id: nil, sign_in_phone_e164: nil,
          pending_clerk_user_id: nil, invite_nonce_digest: nil, invite_nonce_expires_at: nil)
        Close.revoke!(@link, reason: "Phone login replaced: #{@reason}", actor: @actor, request: @request)
        audit!(login, subject, phone_last4)
        Current.domain_audit_recorded = true
        subject
      end
    end

    # Another employer's link this login still opens. The link table is
    # tenant-scoped, so other companies' rows are read through the database's
    # own check (it fails closed: an unknown answer counts as other access).
    def other_access?(login)
      eligible = EmployeeAccountLink.login_has_eligible_link?(user_id: login.id, except_link_id: @link.id, now: Time.current)
      return true unless eligible == false

      EmployeeAccountLink.where(user_id: login.id, status: "invited").where.not(id: @link.id).exists?
    end

    def audit!(login, subject, phone_last4)
      AuditLog.record!(
        user: @actor, organization_id: login.organization_id, company_id: @link.company_id,
        action: "authentication#phone_login_replaced", record_type: "users", record_id: login.id,
        subject_name: login.name, event_category: "security",
        metadata: { clerk_id: subject, reason: @reason, identity_check_method: @identity_check_method,
                    employee_account_link_id: @link.id, phone_last4: phone_last4 },
        ip_address: @request&.remote_ip, user_agent: @request&.user_agent, request_id: @request&.request_id
      )
    end

    def remove_from_clerk(subject)
      ended = @clerk.revoke_user_sessions(subject)[:success]
      deleted = @clerk.delete_user(subject, email: nil)[:success]
      return if ended && deleted

      Rails.logger.warn("[EmployeeLinks::ReplacePhoneLogin] Old Clerk user #{subject} wasn't fully removed " \
        "(sessions ended: #{ended.inspect}, deleted: #{deleted.inspect}); no login points at it")
    end
  end
end
