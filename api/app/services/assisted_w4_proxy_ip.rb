# frozen_string_literal: true

# Trust the IP signed by the production staff site's edge function on the five
# assisted W-4 handoff rewrites. Callers keep their original IP fallback.
module AssistedW4ProxyIp
  STAFF_SITE_ID = "1b8a6258-1c42-4257-aed5-84616b44b504"
  HEADER = "HTTP_X_ASSISTED_W4_PROXY_ASSERTION"
  PATH = %r{\A/api/v1/(?:(?:admin|client)/employees/[^/]+/w4_assisted_sessions|assisted_w4/sessions/(?:redeem|abort|cancel))/?\z}
  TOKEN = /\A[A-Za-z0-9_-]{1,128}\.[A-Za-z0-9_-]{1,768}\.[A-Za-z0-9_-]{43}\z/
  IP_LITERAL = /\A[0-9a-f:.]{1,45}\z/i

  def self.verified_ip(request)
    return unless request.post? && PATH.match?(request.path)

    request.env.fetch("payroll.assisted_w4_proxy_ip") do
      request.env["payroll.assisted_w4_proxy_ip"] = verify(request.get_header(HEADER))
    end
  end

  def self.verify(token)
    secret = ENV["ASSISTED_W4_PROXY_SIGNING_SECRET"]
    return if secret.blank? || !TOKEN.match?(token)

    claims = JWT.decode(token, secret, true, algorithm: "HS256", verify_expiration: false).first
    return unless claims["iss"] == "netlify" && claims["netlify_id"] == STAFF_SITE_ID && claims["deploy_context"] == "production"
    return unless claims["exp"].is_a?(Integer) && claims["exp"] > Time.current.to_i

    ip = claims["ip"]
    IPAddr.new(ip).native.to_s if ip.is_a?(String) && IP_LITERAL.match?(ip)
  rescue JWT::DecodeError, IPAddr::Error
    nil
  end
  private_class_method :verify
end
