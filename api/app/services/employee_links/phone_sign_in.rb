# frozen_string_literal: true

module EmployeeLinks
  # The first step of a phone login's sign-in (POST /api/v1/employee/phone_sign_in;
  # docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §3): a phone number and a password in,
  # a short-lived single-use Clerk ticket out. Clerk then asks for the text
  # code, so the ticket alone opens nothing.
  #
  # It exists because Clerk must not accept the phone itself as a sign-in
  # identifier (ClerkPhoneSignInGuard). Every reason that depends on the number
  # gives one answer, :failed, after the same work: a number with no login that
  # may sign in this way (unknown, closed, a staff, client or email login's, or
  # one whose company has the setting off) has its password checked against a
  # Clerk user that doesn't exist, and the controller holds every refusal to
  # the same fixed steps of time.
  #
  # The password is used for that one call to Clerk. It is never stored, logged
  # or put in a job, an audit row or an error message.
  #
  # Outcomes: :ticket, :failed, :limited, :unavailable, and :invalid for a
  # request without a usable number and password, refused before any work.
  class PhoneSignIn
    Result = Data.define(:outcome, :ticket, :retry_after) do
      def initialize(outcome:, ticket: nil, retry_after: nil) = super

      # Never shows the ticket, whatever prints this.
      def inspect = "#<#{self.class} outcome=#{outcome}>"
      alias_method :to_s, :inspect
    end
    # Longer than any password Clerk takes.
    MAX_PASSWORD = 256
    # Shaped like a Clerk user ID; no such user exists.
    NO_SUCH_USER = "user_000000000000000000000000000"

    def self.call(...)
      new(...).call
    end

    # ip: the caller's address. device_token: what a finished sign-in on this
    # device was given (PhoneSignInDevice). site_company: the company whose
    # subdomain the request came from, if any.
    def initialize(phone:, password:, ip:, device_token: nil, site_company: nil, clerk: ClerkInvitationService.new, cache: Rails.cache)
      @phone = User.normalize_sign_in_phone(phone)
      @password = password.is_a?(String) ? password : nil
      @ip = ip
      @device_token = device_token
      @site_company = site_company
      @clerk = clerk
      @cache = cache
    end

    # Never shows the password, whatever prints this.
    def inspect = "#<#{self.class}>"

    def call
      return Result.new(outcome: :invalid) if @phone.blank? || @password.blank? || @password.length > MAX_PASSWORD
      # Staging Clerk calls go only to named testers, who are email addresses.
      return Result.new(outcome: :unavailable) if StagingOutboundPolicy.staging? || !ClerkPhoneSignInGuard.safe?

      attempts = PhoneSignInAttempts.new(@phone, ip: @ip, device: PhoneSignInDevice.id_for(@phone, @device_token), cache: @cache)
      case attempts.take
      when :unavailable then return Result.new(outcome: :unavailable)
      when :limited then return Result.new(outcome: :limited, retry_after: attempts.retry_after)
      end

      user = login
      subject = user && (user.clerk_id.presence || user.pending_clerk_user_id.presence)
      checked = @clerk.verify_password(subject || NO_SUCH_USER, @password)
      return Result.new(outcome: :unavailable) if checked.nil?
      return Result.new(outcome: :failed) unless subject && checked == :verified

      start(user, subject)
    end

    private

    # An employee app login that signs in with this phone and may do so now.
    def login
      return if @site_company && !EmployeeLinks.phone_sign_in_allowed?(@site_company)

      user = User.find_by(sign_in_phone_e164: @phone)
      user if user&.portal_employee? && user.phone_sign_in? && EmployeeLinks.phone_sign_in_allowed?(user.company) &&
        (user.payroll_access_allowed? || rehired?(user))
    end

    # A login that closed with its last link, whose rehired person now holds
    # an open staff-printed code sent to it (the phone rule). They sign in first, then pass the invite
    # check (Reactivate); until then the session opens nothing.
    def rehired?(user)
      EmployeeAccountLink.where(claim_user_id: user.id, status: "invited").includes(:employee, :company).any? do |link|
        link.invite_open? && EmployeeLinks.staff_printed_code?(link) && link.company.organization_id == user.organization_id && !link.activation_locked? &&
          Reactivate.eligible_login?(user, link.employee) && EmployeeLinks.phone_sign_in_allowed?(link.company)
      end
    end

    # The password is right. The ticket is given only for an account that
    # Clerk will ask for the text code, and that isn't locked or banned there
    # (a ticket would work on a locked one).
    def start(user, subject)
      account = @clerk.lookup_user(subject)
      return Result.new(outcome: :unavailable) if account.nil?

      clerk_user = account[:user]
      unless clerk_user && clerk_user["locked"] != true && clerk_user["banned"] != true &&
          PhoneSecondFactor.acceptable?(user, ClerkInvitationService.phone_summary(clerk_user))
        Rails.logger.warn("[PhoneSignIn] Login #{user.id} has the right password but its Clerk account can't be used")
        return Result.new(outcome: :failed)
      end

      ticket = @clerk.create_sign_in_ticket(subject)
      return Result.new(outcome: :unavailable) unless ticket

      Result.new(outcome: :ticket, ticket: ticket)
    end
  end
end
