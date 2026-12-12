# frozen_string_literal: true

module EmployeeLinks
  # Staff replace an active phone-only login whose person has a new number
  # (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §5). The person must be checked in
  # person: a call or text to the old number proves nothing.
  #
  # 1. Under the login's lock, then the link's: the link is active and its
  #    login signs in by phone and opens no other employer.
  # 2. Outside any transaction: Clerk ends the login's sessions and deletes
  #    its Clerk user (both safe to repeat).
  # 3. Under the locks again: the link is revoked and the login closed as
  #    phone_login_replaced, its Clerk ID and number cleared, so the number is
  #    free and a new invite never routes back to it (Invite#historical_login
  #    needs a Clerk ID).
  # 4. A new printed code, as a normal invite (its own locks, company first).
  #
  # If step 2 or 3 fails, nothing is closed and staff try again; if step 4
  # fails, staff send a normal printed-code invite.
  class ReplacePhoneLogin
    REASON_MAX = 500
    IN_PERSON = "in_person"
    CHANGED = "This employee's app access changed while it was being replaced. Refresh and try again."
    NOT_PHONE = "Only an active login that signs in with a phone number can be replaced."
    OTHER_ACCESS = "This login also opens the app for another employer. Ask Shimizu to replace it."
    CLERK_FAILED = "Couldn't remove the old phone login from Clerk. Nothing was changed. Try again."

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
      raise Error, "Check who they are in person before replacing their phone login" unless @identity_check_method == IN_PERSON
      raise Error, "Give a reason for replacing this phone login" if @reason.empty?
      raise Error, "Keep the reason to #{REASON_MAX} characters or fewer" if @reason.length > REASON_MAX
      raise Error, "The employee app isn't turned on for this company" unless @link.portal_enabled?

      login_id, subject = check!
      remove_from_clerk!(subject)
      close!(login_id, subject)
      Invite.call(employee: @link.employee, actor: @actor, delivery: "code", request: @request)
    end

    private

    def check!
      ApplicationRecord.transaction do
        raise Error, CHANGED unless Close.lock_link_and_login!(@link)

        login = @link.user
        raise Error, NOT_PHONE unless @link.active? && login&.phone_sign_in? && login.active? && login.clerk_id.present?
        raise Error, OTHER_ACCESS if other_access?(login)

        EmployeeLinks.audit!(@link, "phone_login_replace_started", user: @actor, request: @request,
          metadata: { reason: @reason, identity_check_method: @identity_check_method, login_id: login.id,
                      phone_last4: login.sign_in_phone_e164.last(4) })
        [ login.id, login.clerk_id ]
      end
    end

    def other_access?(login)
      EmployeeAccountLink.where(user_id: login.id).where.not(id: @link.id)
        .where("status IN ('invited', 'active') OR (status = 'former' AND former_access_until > ?)", Time.current).exists?
    end

    def remove_from_clerk!(subject)
      raise Error, CLERK_FAILED unless @clerk.revoke_user_sessions(subject)[:success]
      raise Error, CLERK_FAILED unless @clerk.delete_user(subject, email: nil)[:success]
    end

    def close!(login_id, subject)
      ApplicationRecord.transaction do
        raise Error, CHANGED unless Close.lock_link_and_login!(@link) && @link.user_id == login_id

        login = @link.user
        raise Error, CHANGED unless @link.active? && login.clerk_id == subject && login.phone_sign_in?

        Close.revoke!(@link, reason: "Phone login replaced: #{@reason}", actor: @actor, request: @request)
        login.reload.update!(active: false, deactivation_reason: "phone_login_replaced", clerk_id: nil,
          sign_in_phone_e164: nil, pending_clerk_user_id: nil, invite_nonce_digest: nil, invite_nonce_expires_at: nil)
        AuditLog.record!(
          user: @actor, organization_id: login.organization_id, company_id: @link.company_id,
          action: "authentication#phone_login_replaced", record_type: "users", record_id: login.id,
          subject_name: login.name, event_category: "security",
          metadata: { clerk_id: subject, reason: @reason, identity_check_method: @identity_check_method,
                      employee_account_link_id: @link.id },
          ip_address: @request&.remote_ip, user_agent: @request&.user_agent, request_id: @request&.request_id
        )
        Current.domain_audit_recorded = true
      end
    end
  end
end
