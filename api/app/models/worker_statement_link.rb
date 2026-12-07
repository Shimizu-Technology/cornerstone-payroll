# frozen_string_literal: true

require "digest"
require "securerandom"

# One emailed pay stub link (p3.07, #880). The token is shown only in the
# email; this row keeps its SHA-256 digest. A link works only after its email
# is recorded as sent, until it expires, is revoked or is used up, and only
# while the worker is still current.
class WorkerStatementLink < ApplicationRecord
  ORIGINS = %w[self staff supervisor].freeze
  TOKEN_PATTERN = /\A[A-Za-z0-9_-]{43}\z/

  belongs_to :company
  belongs_to :employee
  belongs_to :request, class_name: "WorkerStatementRequest", optional: true
  belongs_to :sent_by_user, class_name: "User"

  validates :origin, inclusion: { in: ORIGINS }

  class << self
    def generate_token
      SecureRandom.urlsafe_base64(32)
    end

    def digest(token)
      Digest::SHA256.hexdigest(token) if token.is_a?(String) && TOKEN_PATTERN.match?(token)
    end
  end

  # "active", "pending", "failed", "revoked", "expired" or "used_up".
  def state(now = Time.current)
    return "revoked" if revoked_at
    return "failed" if email_status.in?(%w[failed suppressed])
    return "pending" unless email_status.in?(%w[sent captured])
    return "expired" if expires_at <= now
    return "used_up" if use_count >= max_uses

    "active"
  end

  def uses_left
    [ max_uses - use_count, 0 ].max
  end
end
