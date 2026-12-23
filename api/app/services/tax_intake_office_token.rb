# frozen_string_literal: true

require "digest"

# The front-desk tablet code (#1531). A Tax admin creates one in Tax Practice
# settings and pastes it into the intake page's front-desk mode on the office
# tablet. Submissions that carry it count against the organization's
# front-desk limit (300 an hour, Rack::Attack "tax_intake/submissions_office")
# instead of the anonymous per-IP limit (30 an hour). It grants nothing else:
# the submission is staged and reviewed like any other.
#
# It is signed with the application's secret, bound to the organization and
# expires after a year. Nothing is stored, so there is no table to keep in
# sync; changing TAX_INTAKE_OFFICE_TOKEN_GENERATION withdraws every code at
# once, and every tablet falls back to the ordinary limit.
#
# Identity, not IP: on Render the request's address resolves to a Cloudflare
# hop (docs/RAILS_8_1_4_1_UPGRADE_REVIEW.md), so an office IP allowlist could
# never match the office.
class TaxIntakeOfficeToken
  PURPOSE = "tax_intake_office"
  HEADER = "X-Tax-Intake-Office-Token"
  RACK_HEADER = "HTTP_X_TAX_INTAKE_OFFICE_TOKEN"
  GENERATION_ENV = "TAX_INTAKE_OFFICE_TOKEN_GENERATION"
  TTL = 365.days
  MAX_LENGTH = 1_024
  Claims = Data.define(:organization_id)

  # [token, expires_at] for a new tablet code.
  def self.issue(organization_id:, now: Time.current, env: ENV)
    expires_at = now + TTL
    token = verifier.generate({ "o" => Integer(organization_id), "g" => generation(env), "n" => SecureRandom.hex(8) },
      purpose: PURPOSE, expires_at: expires_at)
    [ token, expires_at ]
  end

  # The code's claims, or nil for a missing, tampered, expired, withdrawn or
  # malformed one.
  def self.verify(token, env: ENV)
    value = token.to_s.strip
    return nil if value.empty? || value.length > MAX_LENGTH

    data = verifier.verified(value, purpose: PURPOSE)
    return nil unless data.is_a?(Hash) && data["o"].is_a?(Integer) && data["o"].positive? && data["g"] == generation(env)

    Claims.new(organization_id: data["o"])
  rescue ActiveSupport::MessageVerifier::InvalidSignature, ArgumentError, TypeError
    nil
  end

  # The Rack::Attack bucket for a request's code: one per organization, so
  # creating more codes never adds more allowance. Nil means "no valid code",
  # and any error does too, so the request keeps the ordinary limit.
  def self.throttle_key(request)
    claims = verify(request.get_header(RACK_HEADER))
    "tax-intake-office:#{claims.organization_id}" if claims
  rescue StandardError
    nil
  end

  def self.generation(env)
    env[GENERATION_ENV].to_s.strip.presence || "1"
  end

  def self.verifier
    Rails.application.message_verifier(PURPOSE)
  end
  private_class_method :verifier, :generation
end
