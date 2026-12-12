# frozen_string_literal: true

require "digest"

# The 24-hour upload token a public intake visitor receives with a staged
# submission (#987). It is signed with the application's secret, bound to the
# organization and submission uuid, and carries a random secret whose SHA-256
# digest is the only thing stored (tax_intake_submissions.upload_token_digest).
# The token itself is never persisted or logged.
class TaxIntakeUploadToken
  PURPOSE = "tax_intake_upload"
  HEADER = "X-Tax-Intake-Upload-Token"
  MAX_LENGTH = 1_024
  Claims = Data.define(:organization_id, :submission_id, :digest)

  # [token, digest] for a new submission's upload token.
  def self.issue(organization_id:, submission_id:, expires_at:)
    secret = SecureRandom.urlsafe_base64(32)
    token = verifier.generate({ "o" => Integer(organization_id), "s" => submission_id.to_s.downcase, "k" => secret },
      purpose: PURPOSE, expires_at: expires_at)
    [ token, digest(secret) ]
  end

  # The token's claims, or nil for a missing, tampered, expired or malformed one.
  def self.verify(token)
    value = token.to_s
    return nil if value.empty? || value.length > MAX_LENGTH

    data = verifier.verified(value, purpose: PURPOSE)
    return nil unless data.is_a?(Hash) && data["o"].is_a?(Integer) && data["o"].positive? &&
      data["s"].to_s.match?(TenantScope::UUID) && data["k"].is_a?(String) && data["k"].present?

    Claims.new(organization_id: data["o"], submission_id: data["s"], digest: digest(data["k"]))
  rescue ActiveSupport::MessageVerifier::InvalidSignature, ArgumentError, TypeError
    nil
  end

  def self.digest(secret)
    Digest::SHA256.hexdigest(secret)
  end

  def self.verifier
    Rails.application.message_verifier(PURPOSE)
  end
  private_class_method :verifier
end
