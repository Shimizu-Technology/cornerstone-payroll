# frozen_string_literal: true

require "rails_helper"

# p2.07 (#974): the fail-closed §7216 cross-module gate reads consents live,
# for exactly one purpose and scope, and blocks the next read after a
# revocation or expiry.
RSpec.describe TaxReturnInformationGuard do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:staff) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:client) { staff_scope { TaxClient.create!(organization: organization, client_type: "business", business_name: "Harbor Sample Co") } }
  let(:return_2026) { staff_scope { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let(:return_2025) { staff_scope { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025) } }
  let(:evidence) { clean_document!(return_2026) }

  def staff_scope(&)
    TenantScope.with_tax_staff(organization.id, &)
  end

  def clean_document!(tax_return)
    key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: "c.pdf") }
    document = staff_scope do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        filename: "consent.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, scan_status: "pending",
        quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    TenantScope.as_tax_system(reason: "Settle a spec consent document", actor: "spec") do
      TaxReturnDocument.where(id: document.id).update_all(scan_status: "clean", scanned_at: Time.current,
        storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil)
    end
    document.reload
  end

  def consent!(purpose: "payroll_entity_link", **attributes)
    document = evidence
    client
    staff_scope do
      TaxReturnConsent.create!(organization: organization, tax_client: client, consent_kind: TaxReturnConsent.kind_for(purpose),
        purpose_key: purpose, disclosure_version: "2026.1", disclosure_text_sha256: "d" * 64, signature_method: "staff_offline",
        signer_name: "Signer Sample", signature_evidence_document: document, granted_at: 1.hour.ago, copy_delivered_at: 1.hour.ago,
        copy_delivery_channel: "email", created_by: staff, **attributes)
    end
  end

  def allowed?(purpose: "payroll_entity_link", target: "payroll", **scope)
    staff_scope { described_class.permitted?(organization: organization, tax_client: client, purpose: purpose, target: target, **scope) }
  end

  it "refuses without a consent and allows an active one for exactly that purpose and its default one-year term" do
    expect(allowed?).to be(false)
    staff_scope do
      expect do
        described_class.authorize!(organization: organization, tax_client: client, purpose: "payroll_entity_link", target: "payroll")
      end.to raise_error(described_class::ConsentRequired, /payroll_entity_link/)
    end

    consent = consent!
    expect(consent.expires_at).to be_within(1.second).of(consent.granted_at + 1.year)
    expect(allowed?).to be(true)
    # A consent for another purpose never stands in.
    expect(allowed?(purpose: "advisory_cross_service", target: "ai")).to be(false)
    expect(allowed?(purpose: "third_party_disclosure", target: "external_api")).to be(false)
  end

  it "blocks the very next read after a revocation or expiry, even inside a query cache" do
    consent = consent!
    ActiveRecord::Base.cache do
      expect(allowed?).to be(true)
      staff_scope { consent.revoke!(actor: staff, reason: "Taxpayer request") }
      expect(allowed?).to be(false)
    end

    consent!
    expect(allowed?).to be(true)
    travel 1.year + 1.day do
      expect(allowed?).to be(false)
    end
  end

  it "matches year and return scope: narrower consents never cover broader reads" do
    consent!(purpose: "advisory_cross_service", tax_year: 2026)
    expect(allowed?(purpose: "advisory_cross_service", target: "ai", tax_year: 2026)).to be(true)
    expect(allowed?(purpose: "advisory_cross_service", target: "ai", tax_return: return_2026)).to be(true)
    expect(allowed?(purpose: "advisory_cross_service", target: "ai", tax_year: 2025)).to be(false)
    expect(allowed?(purpose: "advisory_cross_service", target: "ai", tax_return: return_2025)).to be(false)
    expect(allowed?(purpose: "advisory_cross_service", target: "ai")).to be(false)

    consent!(purpose: "advisory_cross_service", tax_return: return_2025)
    expect(allowed?(purpose: "advisory_cross_service", target: "hr", tax_return: return_2025)).to be(true)
    expect(allowed?(purpose: "advisory_cross_service", target: "hr", tax_year: 2025)).to be(false)
  end

  it "fails closed outside the organization's Tax staff scope and for another organization" do
    consent!
    expect(allowed?).to be(true)
    TenantScope.with_company(company.id) do
      expect(described_class.permitted?(organization: organization, tax_client: client.id, purpose: "payroll_entity_link",
        target: "payroll")).to be(false)
    end
    expect(described_class.permitted?(organization: organization, tax_client: client.id, purpose: "payroll_entity_link",
      target: "payroll")).to be(false)
    TenantScope.with_tax_staff(other_org.id) do
      expect(described_class.permitted?(organization: other_org, tax_client: client.id, purpose: "payroll_entity_link",
        target: "payroll")).to be(false)
      expect(described_class.permitted?(organization: organization, tax_client: client, purpose: "payroll_entity_link",
        target: "payroll")).to be(false)
    end
  end

  it "refuses unknown targets and purposes" do
    expect { allowed?(target: "marketing") }.to raise_error(ArgumentError, /target/)
    expect { allowed?(purpose: "everything") }.to raise_error(ArgumentError, /purpose/)
  end
end
