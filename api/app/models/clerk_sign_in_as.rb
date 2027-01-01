# frozen_string_literal: true

# Attribution from a verified Clerk actor claim. The effective user still owns
# authorization and the action itself.
class ClerkSignInAs < Data.define(:claims, :staff_id, :staff_name, :staff_organization_id)
  METADATA_KEY = "clerk_sign_in_as"
  DASHBOARD_ISSUER = "https://dashboard.clerk.com"
  MAX_CLAIM_LENGTH = 255
  PERSON_ACTOR_TYPES = %w[staff_user client_user employee].freeze

  def self.from_verified_token(token)
    return unless token&.key?("act")

    claim = token["act"]
    claim = {} unless claim.is_a?(Hash)
    claims = claim.slice("iss", "sub", "sid").merge("token_sid" => token["sid"])
      .select { |_, value| value.is_a?(String) && value.present? && !value.include?("\0") }
      .transform_values { |value| value.first(MAX_CLAIM_LENGTH) }
    clerk_id = claim["sub"]
    if claim["iss"] != DASHBOARD_ISSUER && claims.key?("sub") && claims["sub"] == clerk_id && !clerk_id.start_with?("pending_")
      staff = User.find_by(clerk_id: clerk_id)
    end
    staff = nil unless staff&.staff_member?

    new(claims: claims, staff_id: staff&.id, staff_name: staff&.name, staff_organization_id: staff&.organization_id)
  end

  # Whether that firm's activity can name the real person. Clerk's own
  # dashboard sign-in, and someone from another firm, can't be named there.
  def names_person_for?(organization_id)
    !!(staff_id && organization_id && staff_organization_id == organization_id)
  end

  def audit_attributes(organization_id:, metadata:)
    snapshot = claims.merge("organization_id" => organization_id)
    if names_person_for?(organization_id)
      snapshot["name"] = staff_name
      real_user_id = staff_id
    end
    # Preserve a legacy non-object payload while adding the attribution key.
    event_metadata = metadata.is_a?(Hash) ? metadata : { "event_metadata" => metadata }.compact
    { real_user_id: real_user_id, metadata: event_metadata.merge(METADATA_KEY => snapshot) }
  end
end
