# frozen_string_literal: true

require "rails_helper"

# p3.04 (#985): a portal e-signed §7216 consent covers a cross-module read only
# when its signer held a portal link to that client, at signing, whose acting
# authority allowed a consent of that scope.
RSpec.describe TaxReturnInformationGuard, "portal e-signed consents" do
  include TaxConsentSpecHelpers

  let(:organization) { create(:organization) }
  let(:individual) { staff_scope { TaxClient.create!(organization: organization, first_name: "Joint", last_name: "Filer", filing_status: "married_filing_jointly") } }
  let(:business) { staff_scope { TaxClient.create!(organization: organization, client_type: "business", business_name: "Sample Reef LLC") } }

  def staff_scope(&)
    TenantScope.with_tax_staff(organization.id, &)
  end

  def signer!(client, basis, accepted_at: 2.days.ago, revoked_at: nil, relationship: nil)
    user = create(:user, organization: organization, company: nil, role: :tax_client)
    relationship ||= basis == "self" ? "self" : "authorized_representative"
    consent = (staff_offline_disclosure!(client) if basis == "sec_7216_disclosure_consent")
    staff_scope do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, user: user, relationship: relationship,
        authorization_basis: (basis unless basis == "self"), tax_return_consent: consent, status: "active", accepted_at: accepted_at)
    end.tap do |link|
      if revoked_at
        TenantScope.as_tax_system(reason: "Revoke spec link", actor: "spec") do
          link.update!(status: "revoked", revoked_at: revoked_at)
        end
      end
    end
    user
  end

  def staff_offline_disclosure!(client)
    tax_return = staff_scope { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2024) }
    clean_tax_document!(tax_return).then do |document|
      tax_consent!(client, document, purpose: "portal_third_party_access", recipient_name: "Helper", granted_at: 3.days.ago)
    end
  end

  def esigned!(client, user, purpose: "advisory_cross_service", tax_year: 2026, granted_at: 1.hour.ago)
    TenantScope.as_tax_system(reason: "Record a spec e-signed consent", actor: "spec") do
      TaxReturnConsent.create!(organization: organization, tax_client: client, consent_kind: TaxReturnConsent.kind_for(purpose),
        purpose_key: purpose, tax_year: tax_year, disclosure_version: "2026.1", disclosure_text_sha256: Digest::SHA256.hexdigest("Signed text"),
        rendered_disclosure_text: "Signed text",
        signature_method: "portal_esign", signer_name: "Signer Sample", signer_user_id: user.id, signer_ip_hash: "f" * 64,
        signer_user_agent: "spec", granted_at: granted_at, copy_delivered_at: granted_at, copy_delivery_channel: "portal")
    end
  end

  def covered?(client, purpose: "advisory_cross_service", tax_year: 2026)
    staff_scope do
      described_class.permitted?(organization: organization, tax_client: client, purpose: purpose, target: "firm_ops", tax_year: tax_year)
    end
  end

  it "accepts the taxpayer's self link and refuses view-only and representative bases" do
    esigned!(individual, signer!(individual, "form_8821"))
    esigned!(individual, signer!(individual, "form_2848_poa"))
    esigned!(individual, signer!(individual, "sec_7216_disclosure_consent", relationship: "parent"))
    expect(covered?(individual)).to be(false)

    esigned!(individual, signer!(individual, "self"))
    expect(covered?(individual)).to be(true)
  end

  it "accepts a joint return spouse only for a joint year of a married_filing_jointly client" do
    spouse = signer!(individual, "joint_return_spouse", relationship: "spouse")
    esigned!(individual, spouse, purpose: "payroll_entity_link", tax_year: nil)
    expect(covered?(individual, purpose: "payroll_entity_link", tax_year: nil)).to be(false)

    esigned!(individual, spouse)
    expect(covered?(individual)).to be(true)

    staff_scope { individual.update!(filing_status: "married_filing_separately") }
    expect(covered?(individual)).to be(false)
  end

  it "accepts an entity officer only for a business client" do
    esigned!(individual, signer!(individual, "entity_officer", relationship: "business_owner"))
    expect(covered?(individual)).to be(false)

    esigned!(business, signer!(business, "entity_officer", relationship: "business_owner"), purpose: "payroll_entity_link", tax_year: nil)
    expect(covered?(business, purpose: "payroll_entity_link", tax_year: nil)).to be(true)
  end

  it "refuses a signer whose link was accepted after, or revoked before, the signature" do
    esigned!(individual, signer!(individual, "self", accepted_at: 10.minutes.ago))
    esigned!(individual, signer!(individual, "self", accepted_at: 3.days.ago, revoked_at: 2.hours.ago))
    expect(covered?(individual)).to be(false)

    esigned!(individual, signer!(individual, "self", accepted_at: 3.days.ago, revoked_at: 10.minutes.ago))
    expect(covered?(individual)).to be(true)
  end
end
