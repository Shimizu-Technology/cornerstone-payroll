# frozen_string_literal: true

# The fragment carries the launch handle. Only the assisted redemption endpoint
# receives its matching browser cookie. The handle can still abort a handoff
# after the cookie is cleared and before the browser has the rotated token.
module AssistedW4Handoff
  COOKIE_OPTIONS = {
    path: "/api/v1/assisted_w4/sessions/redeem",
    secure: true,
    httponly: true,
    same_site: :strict
  }.freeze

  def self.issue_cookie(response, grant)
    digest = EmployeeW4AssistedSession.digest_token(grant)
    response.set_header("Set-Cookie", Rack::Utils.set_cookie_header(
      cookie_name(digest),
      COOKIE_OPTIONS.merge(value: verifier.generate(digest), max_age: EmployeeW4AssistedSession::LAUNCH_GRANT_TTL.to_i)
    ))
  end

  def self.clear_cookie(response, digest)
    response.set_header("Set-Cookie", Rack::Utils.delete_set_cookie_header(cookie_name(digest), COOKIE_OPTIONS))
  end

  def self.cookie_matches?(request, digest)
    verifier.verified(request.cookies[cookie_name(digest)]) == digest
  end

  def self.cookie_name(digest)
    "__Secure-cp-assisted-w4-#{digest}"
  end
  private_class_method :cookie_name

  def self.verifier
    Rails.application.message_verifier("assisted-w4-handoff")
  end
  private_class_method :verifier
end
