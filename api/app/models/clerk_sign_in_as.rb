# frozen_string_literal: true

# Attribution from a verified Clerk actor claim. The effective user still owns
# authorization and the action itself.
class ClerkSignInAs < Data.define(:clerk_id, :staff_id, :staff_name, :organization_id)
  METADATA_KEY = "clerk_sign_in_as"

  def self.from_claim(claim)
    clerk_id = claim["sub"] if claim.is_a?(Hash)
    clerk_id = nil unless clerk_id.is_a?(String) && clerk_id.present?
    staff = User.find_by(clerk_id: clerk_id) if clerk_id && !clerk_id.start_with?("pending_")
    staff = nil unless staff&.staff_member?

    new(clerk_id: clerk_id, staff_id: staff&.id, staff_name: staff&.name, organization_id: staff&.organization_id)
  end

  def audit_attributes(organization_id:, metadata:)
    if staff_id && self.organization_id && self.organization_id == organization_id
      snapshot = { "name" => staff_name, "organization_id" => organization_id }
      real_user_id = staff_id
    else
      # Keep the verified identifier for investigation without linking another
      # firm's account to this firm's history.
      snapshot = { "clerk_id" => clerk_id }.compact
    end
    { real_user_id: real_user_id, metadata: (metadata || {}).merge(METADATA_KEY => snapshot) }
  end
end
