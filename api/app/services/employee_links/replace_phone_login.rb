# frozen_string_literal: true

module EmployeeLinks
  # Staff replace an active phone-only login whose person has a new number
  # (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §5). The person must be checked in
  # person: a call or text to the old number proves nothing. Only staff who
  # may reset two-step sign-in, after a fresh second factor of their own
  # (Admin::EmployeeAppRolloutsController).
  #
  # 1. Payroll, in one transaction under the EmployeeLinks lock order
  #    (company, employee, login, link): the link is active, and its login
  #    signs in by phone and opens nothing at another employer. The login
  #    closes as phone_login_replaced with its Clerk ID and number cleared
  #    (its sessions are refused at once and the number is free), the link
  #    is revoked, and the new printed code is issued (Invite, which takes the
  #    same locks and makes no Clerk call for a code). If anything refuses,
  #    including the invite, nothing changes. The new code can't route back to
  #    the old login, which has no Clerk ID.
  # 2. Clerk, after commit: end the old Clerk user's sessions and delete it.
  #    A failure here is logged and left: no login points at that Clerk user
  #    any more, so it can't open anything, and a later sign-up with the
  #    number removes it (PayrollInvitation#remove_orphan_phone_user).
  class ReplacePhoneLogin
    REASON_MAX = 500
    IN_PERSON = "in_person"
    CHANGED = "This employee's app access changed while it was being replaced. Refresh and try again."
    NOT_PHONE = "Only an active login that signs in with a phone number can be replaced."
    OTHER_ACCESS = "This login also opens the app for another employer. Ask Shimizu to replace it."
    NO_ADDRESS = "The employee app address isn't set up for this company."
    OTHER_LOGIN = "This employee also has another employee app login, so a new phone sign-up can't be started for them. " \
      "Invite them to that login instead."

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

      # As Invite does, outside the transaction: the address must be live.
      EmployeeAppSwitch::Enforcement.warm_attestation!(@link.company)
      raise Error, NO_ADDRESS unless AppUrl.require_live_address!(@link.company)

      subject, result = replace!
      remove_from_clerk(subject)
      result
    rescue Invite::EarlierLoginRefused => error
      # Written again now that this transaction rolled back.
      error.record_audit!
      raise
    end

    private

    def replace!
      ApplicationRecord.transaction do
        EmployeeLinks.lock_for_issuance!(@link.company)
        @link.employee.lock!
        raise Error, CHANGED unless Close.lock_link_and_login!(@link)

        login = @link.user
        raise Error, NOT_PHONE unless @link.active? && login&.phone_sign_in? && login.active? && login.clerk_id.present?
        raise Error, OTHER_ACCESS if other_access?(login)

        subject = login.clerk_id
        phone_last4 = login.sign_in_phone_e164.last(4)
        # The login closes first, so Close.revoke! records no last-link closure.
        login.update!(active: false, deactivation_reason: "phone_login_replaced", clerk_id: nil, sign_in_phone_e164: nil,
          pending_clerk_user_id: nil, invite_nonce_digest: nil, invite_nonce_expires_at: nil)
        Close.revoke!(@link, reason: "Phone login replaced: #{@reason}", actor: @actor, request: @request)
        audit!(login, subject, phone_last4)
        result = Invite.call(employee: @link.employee, actor: @actor, delivery: "code", request: @request)
        # The new code must start a phone sign-up. One routed to another
        # earlier login would only sign in with it, so the person couldn't
        # enroll the new number: refused, and the whole transaction rolls
        # back (nothing is retired, and Clerk is never called).
        raise Error, OTHER_LOGIN if result.link.claim_user_id
        Current.domain_audit_recorded = true
        [ subject, result ]
      end
    end

    # Any other employee record this login is linked to, at any company and
    # in any state but revoked (an open invite, an active or former link), or
    # an invite here routed to it. The link table is tenant-scoped, so other
    # companies' rows are read through the database's own check, which fails
    # closed (:unknown counts as other access). An invite elsewhere that was
    # only routed to this login (claim_user_id) can't be seen from here; once
    # the login is replaced nobody can sign in to finish it, and that
    # employer revokes and re-invites, which starts a fresh sign-up.
    def other_access?(login)
      decision = EmployeeAccountLink.contact_email_link_decision(user_id: login.id, company_id: @link.company_id,
        allowed_employee_ids: [ @link.employee_id, @link.employee.previous_employee_id ].compact)
      return true unless %i[allowed none].include?(decision)

      eligible = EmployeeAccountLink.login_has_eligible_link?(user_id: login.id, except_link_id: @link.id, now: Time.current)
      return true unless eligible == false

      EmployeeAccountLink.where(claim_user_id: login.id, status: "invited").where.not(id: @link.id).exists?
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
