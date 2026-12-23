# frozen_string_literal: true

module EmployeeLinks
  # Phone sign-up for a person with no email (POST /api/v1/employee/activation
  # with a phone; docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
  #
  # After the shared check it creates, reuses or keeps the link's pending
  # portal_employee login with this phone and no email, then has Clerk make a
  # user whose only identifier is that phone
  # (PayrollInvitation#start_phone_sign_up). The person then signs in with a
  # text code, and /auth/me binds the link as for an email sign-up.
  #
  # Outcomes: :phone_unsupported (before any check: the number isn't from a
  # turned-on region, PhoneSignInRegions), :sign_in_phone (sign in with a text code to finish), :sign_in
  # (one answer for every reason a new account can't start with that phone),
  # :failed, :unavailable, and, only for someone who already passed the check,
  # :phone_sign_in_off and :phone_code_only (EmployeeLinks.sign_up_phone_refusal),
  # and :password_rejected (Clerk's reason in Result#message).
  class ActivateByPhone
    REFUSALS = %i[phone_sign_in_off phone_code_only].freeze
    Result = Data.define(:outcome, :message) do
      def initialize(outcome:, message: nil) = super
    end
    # attach: the link gets this login (an earlier closed phone sign-up of the
    # same person) only together with its new Clerk user (still_open?).
    Prepared = Data.define(:link, :user, :generation, :attach)

    def self.call(...)
      new(...).call
    end

    def initialize(token:, code:, date_of_birth:, ssn_last4:, ein: nil, phone:, password:, request: nil, terms_version: nil,
      invitations: PayrollInvitation.new)
      @password = password.is_a?(String) ? password : nil
      @check = { token: token, code: code, date_of_birth: date_of_birth, ssn_last4: ssn_last4, ein: ein }
      @phone = User.normalize_sign_in_phone(phone)
      @request = request
      @terms_version = terms_version
      @invitations = invitations
    end

    # Never shows the password, whatever prints this.
    def inspect = "#<#{self.class}>"

    def call
      # About the number and password alone, before the invite check, so they reveal nothing.
      return Result.new(outcome: :phone_unsupported) unless @phone && PhoneSignInRegions.allowed?(@phone)
      return Result.new(outcome: :password_required) if @password.blank?
      # Staging Clerk changes go only to named testers, who are email addresses.
      return Result.new(outcome: :unavailable) if StagingOutboundPolicy.staging?

      # Asked once here, before any lock; the phone rule under the locks
      # reads the same answer (EmployeeLinks.phone_sign_up_ready?).
      ClerkPhoneSignInGuard.safe?
      origin = @request&.headers&.[]("Origin")
      admit = lambda do |link|
        EmployeeAppSwitch::Enforcement.demo_sign_up_admitted?(link.company) &&
          EmployeeLinks.activation_origin_allowed?(link.company, origin)
      end
      prepared = Verify.call(**@check, request: @request, admit: admit) { |link| prepare(link) }
      return Result.new(outcome: :failed) unless prepared
      return Result.new(outcome: prepared) if prepared == :sign_in || REFUSALS.include?(prepared)

      start_clerk_sign_up(prepared)
    end

    private

    def prepare(link)
      return :sign_in if link.claim_user_id.present?

      refusal = EmployeeLinks.sign_up_phone_refusal(link)
      if refusal
        EmployeeLinks.audit!(link, "sign_up_phone_refused", actor: AuditActor.employee(link.employee), request: @request,
          metadata: { reason: refusal.to_s, via: link.invite_delivery })
        return refusal
      end

      pending = link.user
      attach = false
      if pending
        # A pending login an admin deactivated never restarts a sign-up. One
        # started by email moves to the phone only once Clerk confirms its
        # invitation closed (PayrollInvitation#start_phone_sign_up).
        return :sign_in unless pending.portal_employee? && pending.awaiting_clerk_binding? && pending.active?

        EmployeeLinks.release_closed_phone_sign_ups!(@phone, keep_user_id: pending.id)
        return :sign_in if EmployeeLinks.login_phone_taken?(@phone, except_user_id: pending.id)
      else
        pending, attach = reusable_or_new_login(link)
        return :sign_in unless pending
      end

      EmployeeLinks.audit!(link, "sign_up_started", actor: AuditActor.employee(link.employee), request: @request,
        metadata: { sign_in: "phone", phone_last4: @phone[-4..], via: link.invite_delivery, reused_login: (true if attach),
                    terms_version: @terms_version }.compact)
      Prepared.new(link: link, user: pending, generation: link.invite_generation, attach: attach)
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      :sign_in
    end

    # [login, attach]: a new pending login with this phone, or this same
    # person's earlier phone sign-up that closed unfinished
    # (EmployeeLinks.closed_pending_sign_up_for?), left as it is here: it is
    # re-checked and reattached under its own lock, before the link's
    # (still_open?), as the EmployeeLinks lock order requires. A phone held by
    # any other login can't start one. A savepoint keeps the check's
    # transaction usable if another sign-up takes the phone at the same moment.
    def reusable_or_new_login(link)
      existing = User.find_by(sign_in_phone_e164: @phone)
      if existing && EmployeeLinks.closed_pending_sign_up_for?(existing, link.employee) && existing.email.blank?
        return [ existing, true ]
      end
      # Someone else's sign-up that closed unfinished doesn't keep the number.
      return if existing && !EmployeeLinks.release_closed_phone_sign_ups!(@phone)

      User.transaction(requires_new: true) do
        user = User.create!(role: :portal_employee, company: link.company, organization: link.company.organization,
          invitation_status: "pending", active: true, name: link.employee.display_name, email: nil,
          sign_in_phone_e164: @phone)
        link.update!(user: user)
        [ user, false ]
      end
    end

    def start_clerk_sign_up(prepared)
      link = prepared.link
      result = @invitations.start_phone_sign_up(prepared.user, phone: @phone, password: @password, attach: prepared.attach,
        name: link.employee.display_name,
        metadata: { payroll_employee_link_id: link.id, payroll_invite_generation: prepared.generation }) do |user|
        still_open?(link.id, user, prepared)
      end
      return Result.new(outcome: :sign_in_phone) if result[:success]
      return Result.new(outcome: :password_rejected, message: result[:error]) if result[:password_rejected]

      status = result[:status_code].to_i
      sign_in = result[:conflict] == :phone_taken || status.between?(400, 499) ||
        result[:error] == PayrollInvitation::ACCEPTED_MESSAGE
      Result.new(outcome: sign_in ? :sign_in : :unavailable)
    end

    # Under the login's lock, then the link's (EmployeeLinks lock order): the
    # link must still be the same open invite on this login and generation,
    # its phone rule must still pass, and the phone must still be free.
    def still_open?(link_id, user, prepared)
      link = EmployeeAccountLink.lock.find_by(id: link_id)
      return false unless link&.invite_open? && link.invite_generation == prepared.generation
      return false unless EmployeeLinks.sign_up_phone_refusal(link).nil?
      return false if EmployeeLinks.login_phone_taken?(@phone, except_user_id: user.id)

      if prepared.attach
        # Still the same closed sign-up for this person, re-read under its lock.
        return false unless link.user_id.nil? && EmployeeLinks.closed_pending_sign_up_for?(user, link.employee)

        link.update!(user: user)
        return true
      end
      link.user_id == user.id && user.active?
    end
  end
end
