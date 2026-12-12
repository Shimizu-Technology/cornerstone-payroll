# frozen_string_literal: true

# The fail-closed IRS §7216 gate (#974) for every automated read of tax return
# information across the Tax boundary: into Payroll, HR, Firm Operations, AI
# features or an external API. Each call reads tax_return_consents live (no
# query cache, nothing memoized) for an unrevoked, unexpired consent of the
# purpose's kind, for exactly that purpose, organization and client, and,
# when the read is narrower, that tax year or return. A revocation or expiry
# blocks the very next call.
#
# Scope: a read for one return is covered by a consent for that return, its
# year or the whole client; a read for one year by a consent for that year or
# the whole client; a read with neither only by a whole-client consent.
#
# Call it inside the organization's Tax staff scope (or as_tax_system). In any
# other scope (Payroll, portal, another organization's Tax scope, none) the
# answer is no before any query, and the consent rows are invisible there
# under row level security anyway. With lock: true (inside a transaction) the consent row
# is held FOR SHARE, so a concurrent revoke waits for the read to finish and
# every later read sees it.
#
# A portal e-signed consent counts only when its signer could sign it (#985):
# when it was signed, signer_user_id held a Tax Client Portal link to that
# client (accepted by then and not yet revoked) whose
# TaxPortal::ActingLinkAuthority allowed a consent of that scope. Every
# candidate is checked, so an unauthorized one never hides a valid one.
module TaxReturnInformationGuard
  # Modules that may receive tax return information across the boundary.
  TARGETS = %w[payroll hr firm_ops ai external_api].freeze

  class ConsentRequired < StandardError
    attr_reader :purpose_key, :target

    def initialize(purpose_key:, target:)
      @purpose_key = purpose_key
      @target = target
      super("No active §7216 #{purpose_key} consent covers this #{target} read")
    end
  end

  module_function

  # The covering consent, or ConsentRequired.
  def authorize!(organization:, tax_client:, purpose:, target:, tax_year: nil, tax_return: nil, lock: false)
    consent = active_consent(organization: organization, tax_client: tax_client, purpose: purpose, target: target,
      tax_year: tax_year, tax_return: tax_return, lock: lock)
    consent || raise(ConsentRequired.new(purpose_key: purpose, target: target))
  end

  def permitted?(**)
    active_consent(**).present?
  end

  def active_consent(organization:, tax_client:, purpose:, target:, tax_year: nil, tax_return: nil, lock: false)
    raise ArgumentError, "Unknown cross-module target: #{target}" unless TARGETS.include?(target.to_s)

    kind = TaxReturnConsent.kind_for(purpose)
    raise ArgumentError, "Unknown §7216 purpose: #{purpose}" unless kind

    organization_id = organization.is_a?(Organization) ? organization.id : organization
    client_id = tax_client.is_a?(TaxClient) ? tax_client.id : tax_client
    return nil if organization_id.blank? || client_id.blank? || !tax_scope_for?(organization_id)
    return nil if tax_client.is_a?(TaxClient) && tax_client.organization_id != organization_id
    return nil if tax_return && (tax_return.organization_id != organization_id || tax_return.tax_client_id != client_id)

    scope = covering(TaxReturnConsent.active_at(Time.current)
      .where(organization_id: organization_id, tax_client_id: client_id, purpose_key: purpose.to_s, consent_kind: kind),
      tax_year: tax_return&.tax_year || tax_year, tax_return: tax_return)
    scope = scope.lock("FOR SHARE") if lock
    TaxReturnConsent.uncached { scope.order(:id).to_a }.find { |consent| authorized_signer?(consent) }
  end

  def authorized_signer?(consent)
    return true unless consent.signature_method == "portal_esign"
    return false if consent.signer_user_id.nil?

    tax_client = TaxClient.find_by(id: consent.tax_client_id, organization_id: consent.organization_id)
    return false unless tax_client

    links = TaxClientAccountLink.uncached do
      TaxClientAccountLink.where(organization_id: consent.organization_id, tax_client_id: consent.tax_client_id,
        user_id: consent.signer_user_id).where.not(status: "invited")
        .where(TaxClientAccountLink.arel_table[:accepted_at].lteq(consent.granted_at))
        .where("revoked_at IS NULL OR revoked_at > ?", consent.granted_at).to_a
    end
    client_wide = consent.tax_year.nil? && consent.tax_return_id.nil?
    links.any? do |link|
      TaxPortal::ActingLinkAuthority.new(link: link, tax_client: tax_client).consent_decision(client_wide: client_wide).allowed?
    end
  end
  private_class_method :authorized_signer?

  ORGANIZATION_SETTING = TenantScope::ISOLATED_SETTING_KEYS.keys.index(:organization_id)

  def tax_scope_for?(organization_id)
    context = TenantScope.current
    return false unless context&.isolated?

    context.mode == "tax_system" || (context.mode == "tax_staff" && context.isolated[ORGANIZATION_SETTING] == organization_id.to_s)
  end
  private_class_method :tax_scope_for?

  def covering(scope, tax_year:, tax_return:)
    client_wide = scope.where(tax_return_id: nil, tax_year: nil)
    return client_wide if tax_year.nil?

    year = client_wide.or(scope.where(tax_return_id: nil, tax_year: tax_year))
    tax_return ? year.or(scope.where(tax_return_id: tax_return.id)) : year
  end
  private_class_method :covering
end
