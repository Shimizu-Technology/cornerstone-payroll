# frozen_string_literal: true

module TaxPortal
  # Account links on a taxpayer profile as the Tax Client Portal shows and
  # revokes them (#985, p3.04). The portal sees masked emails and lifecycle
  # dates, never invite_token_digest; who may revoke what is
  # TaxPortal::ActingLinkAuthority's call.
  module LinkManagementService
    MAX_LINKS = 200

    module_function

    # Every link on the acting link's profile, pinned to its organization and
    # client (the Tax system scope sees every organization).
    def links_for(link)
      TaxClientAccountLink.where(organization_id: link.organization_id, tax_client_id: link.tax_client_id)
    end

    def portal_summary(link, acting_link:, authority:)
      {
        id: link.id, relationship: link.relationship, authorization_basis: link.authorization_basis, status: link.status,
        email: mask_email(link.invited_email), current: link.id == acting_link.id,
        invited_at: link.created_at.iso8601, invite_expires_at: link.invite_expires_at&.iso8601,
        accepted_at: link.accepted_at&.iso8601, revoked_at: link.revoked_at&.iso8601,
        can_revoke: !link.revoked? && authority.link_revocation_decision(link).allowed?
      }
    end

    # The first and last letter of the address's local part, then its domain.
    def mask_email(email)
      local, domain = email.to_s.split("@", 2)
      return nil if local.blank? || domain.blank?

      prefix = local.length <= 2 ? local[0] : "#{local[0]}***#{local[-1]}"
      "#{prefix}@#{domain}"
    end
  end
end
