# frozen_string_literal: true

module TaxPortal
  # What the acting Tax Client Portal link may do on its taxpayer profile
  # (#985, p3.04). Every active link may view and download the profile's §7216
  # consents. Signing or revoking a consent and revoking another account link
  # are narrower:
  #
  # - self: signs and revokes every consent and revokes any non-self link.
  # - joint_return_spouse: signs and revokes only a consent for one tax year or
  #   one return of an individual client filing married_filing_jointly. A
  #   whole-client consent always needs the taxpayer. Returns don't record a
  #   filing status yet, so the client's filing status decides.
  # - entity_officer: acts like self, but only on a business client.
  # - form_2848_poa: views and downloads only (refused on signing, revoking and
  #   link management, like any basis not listed above).
  # - form_8821 and sec_7216_disclosure_consent: strictly view and download.
  #
  # A self link, and the acting link itself, are never revoked from the
  # portal: the person would lose their own access with no way back in. A Tax
  # admin revokes them from Staff Portal Access.
  #
  # Consents, the client and its templates are read and written in the portal
  # scope (TenantScope.with_tax_portal) under row level security. The portal
  # scope holds SELECT only on active account links, so a compromised portal
  # request can never activate a pending link; listing every link and
  # revoking one run through .within after the portal scope has closed and
  # this authority has allowed them.
  class ActingLinkAuthority
    Decision = Data.define(:allowed, :code, :reason) do
      def allowed?
        allowed
      end
    end

    VIEW_ONLY_BASES = %w[form_8821 sec_7216_disclosure_consent].freeze
    JOINT_FILING_STATUS = "married_filing_jointly"
    INSUFFICIENT = "portal_authority_insufficient"
    VIEW_ONLY = "portal_view_only_link"
    SELF_LINK_ADMIN_ONLY = "portal_self_link_admin_only"
    OWN_LINK_ADMIN_ONLY = "portal_own_link_admin_only"
    ALLOWED = Decision.new(allowed: true, code: nil, reason: nil)

    # Runs the block as the Tax system, audited as this link acting for its
    # user. Only for link listing and revocation an authority already allowed;
    # the caller pins organization_id and tax_client_id on every query.
    def self.within(link, action:, &)
      TenantScope.as_tax_system(
        reason: "Tax Client Portal acting link",
        actor: "tax_portal_link##{link.id}",
        organization_id: link.organization_id,
        action: action,
        metadata: { tax_client_id: link.tax_client_id, link_id: link.id, user_id: link.user_id },
        &
      )
    end

    attr_reader :link, :tax_client

    # link: the acting TaxClientAccountLink or its PortalLinkSummary.
    def initialize(link:, tax_client:)
      @link = link
      @tax_client = tax_client
    end

    # A self link may leave authorization_basis blank.
    def basis
      @basis ||= link.authorization_basis.presence || ("self" if link.relationship == "self")
    end

    def view_only?
      VIEW_ONLY_BASES.include?(basis)
    end

    # Signing or revoking a consent for one return or one tax year, or (when
    # client_wide) for the whole client.
    def consent_decision(client_wide:)
      case basis
      when "self"
        ALLOWED
      when "entity_officer"
        business? ? ALLOWED : deny("An entity officer acts only for a business client")
      when "joint_return_spouse"
        if tax_client.client_type != "individual" || tax_client.filing_status != JOINT_FILING_STATUS
          deny("A joint return spouse acts only for a client filing married_filing_jointly")
        elsif client_wide
          deny("A whole-client consent needs the taxpayer; a joint return spouse signs only joint-year consents")
        else
          ALLOWED
        end
      else
        deny("This link may view and download consents only", code: view_only? ? VIEW_ONLY : INSUFFICIENT)
      end
    end

    # The bill, and whom the taxpayer asked to share with: only for a link that
    # carries the taxpayer's own authority. Anyone invited to see returns and
    # documents (a §7216 consent, a Form 8821 or a Form 2848) sees neither.
    def taxpayer_decision
      consent_decision(client_wide: false)
    end

    def manage_links_decision
      return deny("This link may view and download only", code: VIEW_ONLY) if view_only?
      return ALLOWED if basis == "self" || (basis == "entity_officer" && business?)

      deny("Only the taxpayer, or an entity officer of a business client, manages account links")
    end

    def link_revocation_decision(target)
      decision = manage_links_decision
      return decision unless decision.allowed?
      return deny("A self link is revoked only by a Tax admin", code: SELF_LINK_ADMIN_ONLY) if target.relationship == "self"
      return deny("The link you're acting through is revoked only by a Tax admin", code: OWN_LINK_ADMIN_ONLY) if target.id == link.id

      ALLOWED
    end

    private

    def business?
      tax_client.client_type == "business"
    end

    def deny(reason, code: INSUFFICIENT)
      Decision.new(allowed: false, code: code, reason: reason)
    end
  end
end
