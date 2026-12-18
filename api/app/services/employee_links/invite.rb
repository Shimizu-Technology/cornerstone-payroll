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

      def record_audit!
        AuditLog.record!(**@audit)
      rescue StandardError => error
        Rails.logger.warn("[EmployeeLinks::Invite] Couldn't audit a refused invite: #{error.class}")
      end
    end

    DIFFERENT_LOGIN = "This employee already had an employee app login, and this email belongs to a different login. " \
      "Their invite can only go to their earlier login. Ask Cornerstone to confirm the change."
    DIFFERENT_LOGIN_STAFF = "This employee already had an employee app login, and this email belongs to a different login. " \
      "Confirm this is the same person to use it, or invite them to their earlier login."
    EARLIER_LOGIN_CLOSED = "This employee's earlier employee app login was deactivated by an admin. " \
      "Reactivate it under Users first, then invite."
    EARLIER_LOGIN_CLOSED_CLIENT = "This employee's earlier employee app login was deactivated. Ask Cornerstone to invite them."

    def self.call(...)
      new(...).call
    end

    # explain_demo_refusal: a single emailed invite on a demo refuses an
    # address that isn't on that demo's list with a message saying how to add
    # it (DemoAccess). It never approves one: the address comes from the
    # employee record, and a demo emails no one found only there.
    def initialize(employee:, actor:, delivery:, confirm_same_person_email: false, request: nil, explain_demo_refusal: false)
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

        path = EmployeeLinks.invite_path(claim_user)
        EmployeeLinks.audit!(link, "invited", user: @actor, request: @request,
          metadata: { delivery: @delivery, path: path, expires_at: link.invite_expires_at.iso8601 })
        Result.new(link: link, token: credentials.token, code: credentials.code, path: path, email_status: nil)
      end

      return result unless @delivery == "email"

      result.with(email_status: InviteEmail.deliver(link: result.link, token: result.token, path: result.path))
    rescue Error => error
      error.record_audit! if error.is_a?(EarlierLoginRefused)
      record_refusal(error)
      raise
    end

    # The login this invite must go to, if any.
    #
    # A person who already had a login linked to this employee record (or
    # the record it replaced), in any role, keeps it: ending their access and
    # changing the email on file doesn't open a new one. That earlier login
    # comes first, ahead of the M4-3 email guard:
    # - an email that belongs to one of those earlier logins goes to it;
    # - an email that belongs to a different login goes there only when
    #   Cornerstone staff confirmed it as this person; otherwise the invite
    #   is refused;
    # - any other email or a printed code goes to the earlier login (a code
    #   resend keeps the one it was already routed to, `current`), so the
    #   person signs in with it and no second identity is made.
    # With no earlier login, a login the M4-3 guard confirmed as this
    # person, or else a new sign-up.
    def route_login(current: nil)
      earlier = earlier_logins
      matched = (check_email! if @delivery == "email")
      return matched || current if earlier.empty?

      if matched
        return audit_route!(matched, "invite_kept_earlier_login", earlier) if earlier.include?(matched)
        return audit_route!(matched, "invite_routed_to_staff_confirmed_login", earlier) if @staff_confirmed_login

        refuse!(staff_actor? ? DIFFERENT_LOGIN_STAFF : DIFFERENT_LOGIN, "different_login", earlier, matched)
      end

      usable = earlier.select { |login| usable_login?(login) }
      login = (current if current && usable.include?(current)) ||
        usable.find { |candidate| Reactivate.eligible_login?(candidate, @employee) } || usable.first
      return audit_route!(login, "invite_kept_earlier_login", earlier) if login

      # Every earlier login was deactivated by an admin. An employee-only one
      # is reactivated under Users first; a client or staff login carries
      # other access, so staff may start a new sign-up instead.
      if staff_actor? && earlier.none?(&:portal_employee?)
        audit_route!(nil, "invite_new_sign_up_by_staff", earlier)
        return
      end

      refuse!(staff_actor? ? EARLIER_LOGIN_CLOSED : EARLIER_LOGIN_CLOSED_CLIENT, "earlier_login_deactivated", earlier, nil)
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
    # that had a link to this employee record or the record it replaced:
    # one the link was activated for, or an accepted one bound to it.
    def earlier_logins
      employee_ids = [ @employee.id, @employee.previous_employee_id ].compact
      earlier = EmployeeAccountLink.where(employee_id: employee_ids, status: %w[former revoked]).where.not(user_id: nil)
      User.where(id: earlier.where.not(activated_at: nil).select(:user_id))
        .or(User.where(id: earlier.select(:user_id), invitation_status: "accepted"))
        .where.not(clerk_id: nil).order(:id).to_a
    end

    # Closed with its last link, an employee-only login reactivates; one
    # still active claims. One an admin deactivated can't be reached by an
    # invite.
    def usable_login?(login)
      Reactivate.eligible_login?(login, @employee) || login.payroll_access_allowed?
    end

    def staff_actor?
      EmployeeLinks.staff_management_allowed?(@actor, @employee.company)
    end

    def audit_route!(login, action, earlier)
      AuditLog.record!(**routing_audit(action, earlier, login))
      login
    end

    def refuse!(message, reason, earlier, matched)
      audit = routing_audit("invite_refused_earlier_login", earlier, nil, reason: reason, matched_login_id: matched&.id)
      raise EarlierLoginRefused.new(message, audit: audit)
    end

    def routing_audit(action, earlier, login, **extra)
      company = @employee.company
      {
        user: (@actor if @actor.is_a?(User)), organization_id: company.organization_id, company_id: company.id,
        action: "employee_links##{action}", record_type: "employees", record_id: @employee.id,
        subject_name: @employee.display_name, event_category: "security",
        metadata: { delivery: @delivery, earlier_login_ids: earlier.map(&:id), routed_login_id: login&.id, **extra }.compact,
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
