# frozen_string_literal: true

module EmployeeLinks
  # Issues an employee app invite. It never creates a login: the
  # portal_employee user is created at sign-up (Activate), or an existing
  # login confirmed as the same person claims the link (Claim).
  #
  # delivery: "email" sends a link with a random token to the employee's own
  # email (M4-3 invite guard); "code" returns a one-time 10-character sign-up
  # code to print, for Cornerstone staff only. Only digests are stored, and
  # the plaintext is returned once.
  class Invite
    Result = Data.define(:link, :token, :code, :path, :email_status)

    # An invite that would reach a login other than the one this person used
    # before. Its audit is written after the invite's transaction rolls back.
    class EarlierLoginRefused < Error
      def initialize(message, audit:)
        super(message)
        @audit = audit
      end

      # Each caller records it again once its own transaction rolled back;
      # it's written once more only when the earlier row didn't survive.
      def record_audit!
        return if @log && AuditLog.exists?(@log.id)

        @log = AuditLog.record!(**@audit)
      rescue StandardError => error
        Rails.logger.warn("[EmployeeLinks::Invite] Couldn't audit a refused invite: #{error.class}")
        AuditLogFailure.report(error, doing: "Writing an activity log entry", action: @audit[:action])
      end
    end

    DIFFERENT_LOGIN = "This employee already had an employee app login, and this email can't be used for their invite. " \
      "Their invite can only go to their earlier login. Ask Cornerstone to confirm the change."
    DIFFERENT_LOGIN_STAFF = "This employee already had an employee app login, and this email belongs to a different login. " \
      "Confirm this is the same person to use it, or invite them to their earlier login."
    DIFFERENT_LOGIN_OWN = "This employee already had an employee app login, and this email is your own login. " \
      "Another Cornerstone staff member has to confirm the change."
    EARLIER_LOGIN_CLOSED = "This employee's earlier employee app login was deactivated by an admin. " \
      "Reactivate it under Users first, then invite."
    EARLIER_LOGIN_CLOSED_CLIENT = "This employee's earlier employee app login was deactivated. Ask Cornerstone to invite them."
    PHONE_LOGIN_REPLACED_CLIENT = "This employee's phone login was replaced by Cornerstone. Ask Cornerstone to invite them."
    PHONE_LOGIN_REPLACED = "phone_login_replaced"
    EMAIL_CANT_FINISH = "This employee already has an employee app login with a different email, " \
      "so an emailed invite to this address can't be finished."
    EMAIL_CANT_FINISH_STAFF = "#{EMAIL_CANT_FINISH} Print a sign-up code for them instead, " \
      "or change the email on file to the one their login uses."
    EMAIL_CANT_FINISH_CLIENT = "#{EMAIL_CANT_FINISH} Ask Cornerstone to print a sign-up code for them."

    def self.call(...)
      new(...).call
    end

    # explain_demo_refusal: a single emailed invite on a demo refuses an
    # address that isn't on that demo's list with a message saying how to add
    # it (DemoAccess). It never approves one: the address comes from the
    # employee record, and a demo emails no one found only there.
    # form_request: an OnboardingForms::W4Request when the invite also asks
    # for a W-4 (onboarding spec v6 §2.3). It changes the email's wording and
    # opens the W-4 after sign-up; it never changes who the invite can reach.
    # on_issued: called with the saved link inside the issuing transaction,
    # before any email, so a caller can record the link (and its
    # invite_generation) in the same commit. Raising from it rolls the invite
    # back.
    def initialize(employee:, actor:, delivery:, confirm_same_person_email: false, request: nil, explain_demo_refusal: false,
      form_request: nil, on_issued: nil)
      @form_request = form_request
      @on_issued = on_issued
      @employee = employee
      @actor = actor
      @delivery = delivery.to_s
      @confirm_same_person_email = ActiveModel::Type::Boolean.new.cast(confirm_same_person_email) == true
      @request = request
      @explain_demo_refusal = explain_demo_refusal == true
    end

    def call
      raise Error, "Choose email or a printed sign-up code" unless %w[email code].include?(@delivery)

      company = @employee.company
      EmployeeLinks.require_invitation_management!(@actor, company)
      EmployeeLinks.require_code_issuer!(@actor, company) if @delivery == "code"
      EmployeeAppSwitch::Enforcement.warm_attestation!(company)
      AppUrl.require_live_address!(company)

      result = ApplicationRecord.transaction do
        EmployeeLinks.lock_for_issuance!(company)
        @employee.lock!
        raise Error, "Only active employees can be invited" unless @employee.active?

        open_link = @employee.employee_account_links.where(status: %w[invited active]).order(:id).lock.first
        raise Error, "This employee already has employee app access" if open_link&.active?
        raise Error, "This employee already has an invite. Resend it instead." if open_link

        InviteEligibility.check!(@employee)

        link = @employee.employee_account_links.new(company: company, invited_by: @actor, status: "invited")
        raise Error, "The employee app isn't turned on for this company" unless link.portal_enabled?

        claim_user = route_login
        explain_demo_refusal!(company)
        credentials = Credentials.issue(link, delivery: @delivery, email: @employee.email, issued_by_staff: EmployeeLinks.staff_management_allowed?(@actor, company))
        link.claim_user = claim_user
        link.save!
        @on_issued&.call(link)

        path = EmployeeLinks.invite_path(claim_user)
        EmployeeLinks.audit!(link, "invited", user: @actor, request: @request,
          metadata: { delivery: @delivery, path: path, expires_at: link.invite_expires_at.iso8601 }
            .merge(@form_request ? { form_request: @form_request.audit_value } : {}))
        Result.new(link: link, token: credentials.token, code: credentials.code, path: path, email_status: nil)
      end

      return result unless @delivery == "email"

      result.with(email_status: InviteEmail.deliver(link: result.link, token: result.token, path: result.path,
        **(@form_request ? { form_request: @form_request } : {})))
    rescue Error => error
      error.record_audit! if error.is_a?(EarlierLoginRefused)
      record_refusal(error)
      raise
    end

    # The login this invite must go to, if any.
    #
    # A person who already had a login linked to this employee record (or a
    # record it replaced), in any role, keeps it: ending their access and
    # changing the email on file doesn't open a new one. Those earlier
    # logins are looked up first, and win over the M4-3 email guard:
    # - a code resend keeps the login it was already routed to (`current`)
    #   when that is an earlier login or one staff confirmed;
    # - an email that belongs to an earlier login goes to it;
    # - an email that belongs to a different login goes there only when
    #   Cornerstone staff confirm it as this person (never their own);
    #   otherwise the invite is refused;
    # - any other email, or a printed code, goes to the most recent usable
    #   earlier login, so the person signs in with it and no second
    #   identity is made.
    # With no earlier login, a login the M4-3 guard confirmed as this
    # person, or else a new sign-up.
    def route_login(current: nil)
      earlier = earlier_logins
      return (check_email! if @delivery == "email") || current if earlier.empty?

      if current && usable_login?(current)
        return audit_route!(current, "invite_kept_earlier_login", earlier) if earlier.include?(current)
        return audit_route!(current, "invite_routed_to_staff_confirmed_login", earlier) if staff_confirmed_route?(current)
      end

      if @delivery == "email"
        owner = email_owner
        if owner && earlier.include?(owner)
          route_to_earlier_address!(owner, earlier)
          return audit_route!(owner, "invite_kept_earlier_login", earlier)
        elsif owner
          route_to_different_login!(owner, earlier)
          return audit_route!(owner, "invite_routed_to_staff_confirmed_login", earlier)
        else
          check_email!
        end
      end

      # As before, an earlier employee-only login an admin deactivated is
      # reactivated under Users first, even when another earlier login is
      # still on.
      refuse_closed!(earlier) if employee_only_logins_closed?(earlier)

      login = earlier.find { |candidate| usable_login?(candidate) }
      if login
        # An emailed invite reaches this point only when no usable earlier
        # login has the email on file (one that does was routed above), or
        # the login signs in by phone. Either way that login couldn't
        # finish it: a claim needs the email on file
        # (EmployeeLinks.claim_email_refusal), and a phone login a
        # staff-printed code. So it is refused before anything is sent; a
        # staff-printed code finishes with any login.
        refuse!(staff_actor? ? EMAIL_CANT_FINISH_STAFF : EMAIL_CANT_FINISH_CLIENT, "email_cant_finish", earlier, nil) if @delivery == "email"
        return audit_route!(login, "invite_kept_earlier_login", earlier)
      end

      # No earlier login can be used: each is a client or staff login an
      # admin deactivated (it carries other access, so it isn't brought
      # back), or a phone login Cornerstone replaced. Only staff start a new
      # sign-up from here.
      if staff_actor?
        audit_route!(nil, "invite_new_sign_up_by_staff", earlier)
        return
      end

      refuse_closed!(earlier)
    end

    private

    def explain_demo_refusal!(company)
      return unless @explain_demo_refusal && @delivery == "email" && company.demo? && @employee.email.present?

      raise Error, DemoAccess::NOT_APPROVED_SENTENCE unless DemoOutbound.listed?(company, @employee.email)
    end

    REFUSAL_REASONS = {
      DemoAccess::NOT_APPROVED_SENTENCE => "demo_approval_required",
      Company::DEMO_RECIPIENT_REFUSED_MESSAGE => "demo_recipient_refused"
    }.freeze

    # A local production copy's mail decision log (inert elsewhere): an emailed
    # invite refused to the caller is a refusal, not a suppression or a skip.
    def record_refusal(error)
      return unless LocalDeployment::MailEvents.enabled? && @delivery == "email"

      LocalDeployment::MailEvents.record("refused", recipient: @employee.email, reason: REFUSAL_REASONS.fetch(error.message, "invite_refused"),
        channel: InviteEmail::CHANNEL, company_id: @employee.company_id)
    rescue StandardError
      nil # The log is evidence only; the caller still gets the original refusal.
    end

    # Every login, in any role (employee-only, client, supervisor or staff),
    # that had a link to this employee record or a record it replaced: one
    # the link was activated for, or an accepted one bound to it, and a
    # phone login Cornerstone replaced (it keeps no Clerk account, but the
    # person still had a login). The most recently linked first.
    def earlier_logins
      links = EmployeeAccountLink.where(company_id: @employee.company_id, employee_id: record_chain_ids,
        status: %w[active former revoked]).where.not(user_id: nil)
      used = links.where.not(activated_at: nil).select(:user_id)
      logins = User.where(id: used).or(User.where(id: links.select(:user_id), invitation_status: "accepted"))
        .where.not(clerk_id: nil)
        .or(User.where(id: used, clerk_id: nil, deactivation_reason: PHONE_LOGIN_REPLACED))
        .index_by(&:id)
      links.order(id: :desc).pluck(:user_id).uniq.filter_map { |id| logins[id] }
    end

    def replaced_phone_login?(login)
      login.clerk_id.nil? && login.deactivation_reason == PHONE_LOGIN_REPLACED
    end

    # The login that uses the email on file, if any: one with a Clerk
    # account, or an unaccepted staff or client login (pending_ id). A
    # different one is never reached without staff confirmation.
    def email_owner
      email = EmployeeLinks.normalized_email(@employee.email)
      return unless email

      User.where(EmployeeContactValidator.normalized_email_node(User.arel_table[:email]).eq(email))
        .where.not(clerk_id: nil).order(:id).first
    end

    # A different login than the earlier ones: only Cornerstone staff, for a
    # login that isn't their own, after confirming it as the same person.
    # The M4-3 guard runs first, as it always did, so whatever it refused
    # before is refused with the same message (now audited). What it would
    # let through is refused too, except a login Cornerstone staff
    # confirmed as this person, and never the actor's own.
    def route_to_different_login!(owner, earlier)
      matched = guarded_check_email!(owner, earlier, "different_login")
      if owner.id == @actor.id
        refuse!(staff_actor? ? DIFFERENT_LOGIN_OWN : DIFFERENT_LOGIN, "different_login", earlier, owner)
      end
      return if staff_actor? && matched&.id == owner.id && @staff_confirmed_login

      refuse!(staff_actor? ? DIFFERENT_LOGIN_STAFF : DIFFERENT_LOGIN, "different_login", earlier, owner)
    end

    # An earlier login's own address: the M4-3 guard runs as it always did
    # (a client manager can't re-invite to a turned-off login of someone
    # else's; staff confirm it), and only that same login can be reached.
    def route_to_earlier_address!(owner, earlier)
      matched = guarded_check_email!(owner, earlier, "earlier_login_address")
      return if matched&.id == owner.id

      refuse_closed!(earlier) unless usable_login?(owner)
      refuse!(staff_actor? ? DIFFERENT_LOGIN_STAFF : DIFFERENT_LOGIN, "earlier_login_address", earlier, owner)
    end

    # The M4-3 guard with its own message; a refusal is audited.
    def guarded_check_email!(owner, earlier, reason)
      check_email!
    rescue EarlierLoginRefused
      raise
    rescue Error => error
      refuse!(error.message, reason, earlier, owner)
    end

    # A code resend's login that staff routed the invite to after confirming
    # it as this person.
    def staff_confirmed_route?(login)
      AuditLog.where(action: "employee_links#invite_routed_to_staff_confirmed_login", record_type: "employees",
        record_id: @employee.id).where("metadata ->> 'routed_login_id' = ?", login.id.to_s).exists?
    end

    # Every earlier employee-only login is unusable: the case that was
    # always refused, with its message.
    def employee_only_logins_closed?(earlier)
      employee_only = earlier.select { |login| login.portal_employee? && !replaced_phone_login?(login) }
      employee_only.any? && employee_only.none? { |login| usable_login?(login) }
    end

    # The earlier rule's message wherever it applied; a client manager sees
    # another only for the cases that were never refused before.
    def refuse_closed!(earlier)
      message = if staff_actor? || employee_only_logins_closed?(earlier)
        EARLIER_LOGIN_CLOSED
      elsif earlier.any? { |login| replaced_phone_login?(login) }
        PHONE_LOGIN_REPLACED_CLIENT
      else
        EARLIER_LOGIN_CLOSED_CLIENT
      end
      refuse!(message, "earlier_login_deactivated", earlier, nil)
    end

    # Closed with its last link, an employee-only login reactivates; one
    # still active claims. One an admin deactivated can't be reached by an
    # invite.
    def usable_login?(login)
      Reactivate.eligible_login?(login, @employee) || login.payroll_access_allowed?
    end

    def record_chain_ids
      @record_chain_ids ||= EmployeeLinks.record_chain_ids(@employee)
    end

    def staff_actor?
      EmployeeLinks.staff_management_allowed?(@actor, @employee.company)
    end

    def audit_route!(login, action, earlier)
      AuditLog.record!(**routing_audit(action, earlier, login))
      login
    end

    def refuse!(message, reason, earlier, matched)
      audit = routing_audit("invite_refused_earlier_login", earlier, nil, reason: reason, matched_login_id: own_org_id(matched))
      raise EarlierLoginRefused.new(message, audit: audit)
    end

    # Audits name only logins in the company's own organization; another
    # organization's login is never identified here.
    def own_org_id(login)
      login.id if login && login.organization_id == @employee.company.organization_id
    end

    def routing_audit(action, earlier, login, **extra)
      company = @employee.company
      {
        user: (@actor if @actor.is_a?(User)), organization_id: company.organization_id, company_id: company.id,
        action: "employee_links##{action}", record_type: "employees", record_id: @employee.id,
        subject_name: @employee.display_name, event_category: "security",
        metadata: { delivery: @delivery, earlier_login_ids: earlier.filter_map { |earlier_login| own_org_id(earlier_login) },
                    routed_login_id: own_org_id(login), **extra }.compact,
        ip_address: @request&.remote_ip || Current.ip_address, user_agent: @request&.user_agent || Current.user_agent,
        request_id: @request&.request_id || Current.request_id
      }
    end

    # Runs the M4-3 invite guard and routes an address that belongs to a login
    # already confirmed as this person to the claim path.
    def check_email!
      validation = EmployeeContactValidator.validate_for_invite(
        @employee, company: @employee.company, allow_same_person_login: @confirm_same_person_email, actor: @actor
      )
      unless validation.valid?
        messages = validation.errors.flat_map do |field, errors|
          errors.map { |message| message.match?(/\A[[:lower:]]/) ? "#{field.to_s.humanize} #{message}" : message }
        end
        raise Error, messages.uniq.join("; ")
      end
      raise Error, "The employee app address isn't set up for this company" unless AppUrl.origin_for(@employee.company)

      EmployeeContactValidator.record_same_person_confirmation_audit!(
        employee: @employee, result: validation, actor: @actor, company: @employee.company,
        ip_address: @request&.remote_ip, user_agent: @request&.user_agent, request_id: @request&.request_id
      )
      login = validation.matched_login_user
      return unless login&.clerk_id.present?

      @staff_confirmed_login = validation.confirmation_basis == "staff_confirmed" && staff_actor?
      return login if login.payroll_access_allowed?

      # A rehired employee-only person whose login closed with their last link.
      login if Reactivate.eligible_login?(login, @employee)
    end
  end
end
