# frozen_string_literal: true

module TaxPortal
  # The published Tax returns the acting link may see: the one rule for the
  # return list, a return, its documents and its downloads (p2.57).
  #
  # Every link sees its own client's published returns only. A link that rests
  # on a §7216 Disclosure consent (sec_7216_disclosure_consent) also sees no
  # more than that consent covers: its one return, its one tax year, or every
  # return when it names neither. When the consent can't be read, or is no
  # longer active, the answer is no returns at all.
  #
  # Call it inside the portal scope, with the link the request acts through.
  module VisibleReturns
    CONSENT_BASIS = "sec_7216_disclosure_consent"
    PURPOSE = "portal_third_party_access"

    module_function

    def for(link)
      returns = TaxReturn.for_organization(link.organization_id).where(tax_client_id: link.tax_client_id, portal_visible: true)
      return returns unless consent_limited?(link)

      consent = consent_for(link)
      return returns.none unless consent
      return returns.where(id: consent.tax_return_id) if consent.tax_return_id
      return returns.where(tax_year: consent.tax_year) if consent.tax_year

      returns
    end

    def consent_limited?(link)
      link.authorization_basis == CONSENT_BASIS
    end

    # The active consent behind the link, read again on every request, or nil.
    def consent_for(link)
      client = { organization_id: link.organization_id, tax_client_id: link.tax_client_id }
      TaxReturnConsent.uncached do
        id = TaxClientAccountLink.where(client).find_by(id: link.id)&.tax_return_consent_id
        id && TaxReturnConsent.where(client).where(consent_kind: "disclosure", purpose_key: PURPOSE)
          .active_at(Time.current).find_by(id: id)
      end
    end
  end
end
