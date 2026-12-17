# frozen_string_literal: true

require "net/http"

# Tries a phone sign-up for real before a company can turn phone sign-in on
# (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4). Reading Clerk's settings isn't
# enough: the Dec 17, 2026 rehearsal passed every setting and still couldn't
# finish a sign-up, because the test account had an email and real ones don't.
#
# So this makes one throwaway Clerk account of exactly the shape an employee
# gets (create_phone_user: a phone, a password, no email), then checks what
# matters on it:
# - its phone can be reserved for the second step;
# - nobody can start a sign-in or a password reset from its phone;
# - a ticket for it stops at the text code, and from there a password reset
#   by text is refused.
# Then it deletes the account. The number is fictional and no text is sent:
# a check that gets as far as Clerk being willing to send one has failed.
#
# Anything unexpected, including an answer it can't read, is a problem.
class PhoneSignInReadiness
  Result = Data.define(:problem) do
    def ready? = problem.nil?
  end

  class Problem < StandardError; end

  # +1 201 555 0100 to 0199: fictional numbers, and Clerk's own test range.
  CANARY_PREFIX = "+12015550"
  CANARY_TRIES = 3
  SETTINGS = "Clerk's sign-in settings aren't set up for phone sign-in (turn-on runbook, step 2)."

  def self.check(...)
    new(...).check
  end

  def initialize(clerk: ClerkInvitationService.new, issuer: ClerkPhoneSignInGuard.default_issuer,
    settings: ClerkPhoneSignInGuard.method(:fetch_user_settings), frontend: nil)
    @clerk = clerk
    @issuer = issuer
    @settings = settings
    @frontend = frontend
  end

  def check
    raise Problem, "Phone sign-in isn't available in staging." if StagingOutboundPolicy.staging?
    raise Problem, "Two-step sign-in isn't required here (REQUIRE_MFA)." unless MfaPolicy.enabled?
    raise Problem, "Clerk isn't configured." if @issuer.blank? || !@clerk.configured?

    restricted = !ClerkPhoneSignInGuard.development_instance?(@issuer)
    raise Problem, SETTINGS unless ClerkPhoneSignInGuard.settings_safe?(@settings.call(@issuer), restricted: restricted)

    try_account
    Result.new(problem: nil)
  rescue Problem => e
    Rails.logger.warn("[PhoneSignInReadiness] #{e.message}")
    Result.new(problem: e.message)
  rescue *ClerkInvitationService::REQUEST_ERRORS, ArgumentError => e
    Rails.logger.warn("[PhoneSignInReadiness] Clerk couldn't be checked: #{e.class}")
    Result.new(problem: "Clerk couldn't be checked. Try again in a minute.")
  end

  private

  def try_account
    account, phone = create_account
    begin
      raise Problem, "Clerk won't make the phone the second step." unless
        @clerk.reserve_phone_for_second_factor(account[:phone_number_id])[:success]

      refused!("a sign-in from the phone number", identifier: phone)
      refused!("a password reset by text", identifier: phone, strategy: "reset_password_phone_code")
      stops_at_text_code!(account)
    ensure
      deleted = @clerk.delete_user(account[:user_id], email: nil)
      Rails.logger.error("[PhoneSignInReadiness] Couldn't delete test account #{account[:user_id]}") unless deleted[:success]
    end
  end

  def create_account
    CANARY_TRIES.times do
      phone = "#{CANARY_PREFIX}#{100 + SecureRandom.random_number(100)}"
      result = @clerk.create_phone_user(phone_number: phone, password: "Check-#{SecureRandom.urlsafe_base64(24)}",
        public_metadata: { payroll_sign_in: "readiness_check" })
      return [ result, phone ] if result[:success]
      next if result[:conflict] == :phone_taken

      raise Problem, "Clerk won't create an account with a phone and no email (#{result[:error_code] || 'no reason given'})."
    end
    raise Problem, "Clerk couldn't be checked: the test numbers are in use. Try again in a minute."
  end

  # Clerk answers form_param_format_invalid for an identifier of a kind it
  # doesn't accept. Anything else, "wrong password" and "too many requests"
  # included, doesn't show that.
  def refused!(what, **params)
    status, body = frontend.post("/v1/client/sign_ins", params)
    return if status == 422 && codes(body).include?("form_param_format_invalid")

    raise Problem, "Clerk allows #{what}, so a text code could replace the password." if status.between?(200, 299)

    raise Problem, "Clerk didn't clearly refuse #{what} (#{codes(body).first || status}). Try again in a minute."
  end

  def stops_at_text_code!(account)
    ticket = @clerk.create_sign_in_ticket(account[:user_id])
    raise Problem, "Clerk wouldn't start a sign-in for a phone account." unless ticket

    status, body = frontend.post("/v1/client/sign_ins", { strategy: "ticket", ticket: ticket })
    sign_in = body["response"] if body.is_a?(Hash)
    unless status.between?(200, 299) && sign_in.is_a?(Hash) && sign_in["status"] == "needs_second_factor" &&
        Array(sign_in["supported_second_factors"]).filter_map { |factor| factor["strategy"] if factor.is_a?(Hash) } == [ "phone_code" ]
      raise Problem, "Clerk didn't ask for the text code after the password (#{codes(body).first || status})."
    end

    status, body = frontend.post("/v1/client/sign_ins/#{sign_in['id']}/prepare_first_factor",
      { strategy: "reset_password_phone_code", phone_number_id: account[:phone_number_id] })
    raise Problem, "Clerk allows a password reset by text, so a text code could replace the password." unless
      status == 400 && codes(body).include?("strategy_for_user_invalid")
  end

  def codes(body)
    Array(body.is_a?(Hash) ? body["errors"] : nil).filter_map do |error|
      error["code"] if error.is_a?(Hash) && error["code"].is_a?(String) && error["code"].match?(/\A[a-z0-9_]{1,64}\z/)
    end
  end

  def frontend
    @frontend ||= Frontend.new(@issuer)
  end

  # One signed-out browser's worth of Clerk's Frontend API: HTTPS only,
  # bounded in time and size, its cookies kept between calls.
  class Frontend
    TIMEOUT = 5

    def initialize(issuer)
      @issuer = issuer
      @cookies = {}
    end

    # [status, parsed body]
    def post(path, params)
      raise ArgumentError, "Unexpected Clerk path" unless path.match?(%r{\A/v1/client/[A-Za-z0-9_/]+\z})

      send_form(path, params, dev_browser_query)
    end

    private

    # A development instance's Frontend API needs a dev browser token.
    def dev_browser_query
      return {} unless ClerkPhoneSignInGuard.development_instance?(@issuer)

      @dev_browser_query ||= begin
        _status, body = send_form("/v1/dev_browser", {}, {})
        { __clerk_db_jwt: (body["token"] || body["id"]).to_s }
      end
    end

    def send_form(path, params, query)
      uri = URI("#{@issuer}#{path}")
      uri.query = URI.encode_www_form(query) if query.any?
      raise ArgumentError, "Clerk's Frontend API must be HTTPS" unless uri.is_a?(URI::HTTPS)

      request = Net::HTTP::Post.new(uri)
      request["User-Agent"] = ClerkPhoneSignInGuard::USER_AGENT
      # Production's Frontend API (clerk.<domain>) answers its own site.
      request["Origin"] = "https://#{uri.host.delete_prefix('clerk.')}" unless ClerkPhoneSignInGuard.development_instance?(@issuer)
      request["Cookie"] = @cookies.map { |name, value| "#{name}=#{value}" }.join("; ") if @cookies.any?
      request.set_form_data(params.transform_keys(&:to_s))
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT
      response, body = Timeout.timeout(TIMEOUT * 2) { read(http, request) }
      keep_cookies(response)
      [ response.code.to_i, parse(body) ]
    end

    def read(http, request)
      body = +""
      response = http.request(request) do |res|
        res.read_body do |chunk|
          body << chunk
          raise ClerkInvitationService::ResponseTooLarge, "Clerk's answer is too large" if body.bytesize > ClerkPhoneSignInGuard::MAX_BYTES
        end
      end
      [ response, body ]
    end

    def parse(body)
      parsed = JSON.parse(body)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end

    def keep_cookies(response)
      Array(response.get_fields("Set-Cookie")).each do |cookie|
        name, value = cookie.split(";", 2).first.to_s.split("=", 2)
        @cookies[name.strip] = value if name.present? && value
      end
    end
  end
end
