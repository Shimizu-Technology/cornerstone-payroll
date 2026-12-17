# frozen_string_literal: true

module EmployeeLinks
  # The first step of a phone login's sign-in (POST /api/v1/employee/phone_sign_in;
  # docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §3): a phone number and a password in,
  # a short-lived single-use Clerk ticket out. Clerk then asks for the text
  # code, so the ticket alone opens nothing.
  #
  # It exists because Clerk must not accept the phone itself as a sign-in
  # identifier (ClerkPhoneSignInGuard). Every other reason to refuse gives one
  # answer, :failed, after the same work: a number with no usable login has a
  # password checked against a Clerk user that doesn't exist, and the
  # controller holds every refusal to the same fixed steps of time.
  #
  # Outcomes: :ticket, :failed, :limited, :phone_sign_in_off (the site's own
  # company, already public in its branding), :unavailable.
  class PhoneSignIn
    Result = Data.define(:outcome, :ticket, :retry_after) do
      def initialize(outcome:, ticket: nil, retry_after: nil) = super
    end
    # Longer than any password Clerk takes.
    MAX_PASSWORD = 256
    # Shaped like a Clerk user ID; no such user exists.
    NO_SUCH_USER = "user_000000000000000000000000000"

    def self.call(...)
      new(...).call
    end

    # site_company: the company whose subdomain the request came from, if any.
    def initialize(phone:, password:, site_company: nil, clerk: ClerkInvitationService.new, cache: Rails.cache)
      @phone = User.normalize_sign_in_phone(phone)
      @password = password.is_a?(String) ? password : nil
      @site_company = site_company
      @clerk = clerk
      @cache = cache
    end

    def call
      return Result.new(outcome: :phone_sign_in_off) if @site_company && !EmployeeLinks.phone_sign_in_allowed?(@site_company)
      return Result.new(outcome: :failed) if @phone.blank? || @password.blank? || @password.length > MAX_PASSWORD
      # Staging Clerk calls go only to named testers, who are email addresses.
      return Result.new(outcome: :unavailable) if StagingOutboundPolicy.staging? || !ClerkPhoneSignInGuard.safe?

      attempts = PhoneSignInAttempts.new(@phone, cache: @cache)
      case attempts.take
      when :unavailable then return Result.new(outcome: :unavailable)
      when :limited then return Result.new(outcome: :limited, retry_after: attempts.retry_after)
      end

      user = login
      subject = user && (user.clerk_id.presence || user.pending_clerk_user_id.presence)
      checked = @clerk.verify_password(subject || NO_SUCH_USER, @password)
      return Result.new(outcome: :unavailable) if checked.nil?
      return Result.new(outcome: :failed) unless subject && checked == :verified

      start(user, subject, attempts)
    end

    private

    # An employee app login that signs in with this phone and may do so now.
    def login
      user = User.find_by(sign_in_phone_e164: @phone)
      user if user&.portal_employee? && user.active? && user.phone_sign_in? && EmployeeLinks.phone_sign_in_allowed?(user.company)
    end

    # The password is right. The ticket is given only for an account that
    # Clerk will ask for the text code, and that isn't locked or banned there
    # (a ticket would work on a locked one).
    def start(user, subject, attempts)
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

      attempts.clear
      Result.new(outcome: :ticket, ticket: ticket)
    end
  end
end
