# frozen_string_literal: true

# Spec helpers for IRS §7216 consents (#974): a clean signed document in the
# Tax Documents Vault (a staff upload settled the way the scan job settles
# it) and an offline consent backed by it.
module TaxConsentSpecHelpers
  def clean_tax_document!(tax_return, status: "clean")
    organization = tax_return.organization
    key = lambda do |prefix|
      TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: "consent.pdf")
    end
    document = TenantScope.with_tax_staff(organization.id) do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        category: "other", filename: "consent.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64,
        scan_status: "pending", quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    if status == "clean"
      TenantScope.as_tax_system(reason: "Settle a spec consent document", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: "clean", scanned_at: Time.current,
          storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil)
      end
    end
    TenantScope.with_tax_staff(organization.id) { document.reload }
  end

  def tax_consent!(client, evidence, purpose: "payroll_entity_link", granted_at: 1.hour.ago, **attributes)
    TenantScope.with_tax_staff(client.organization_id) do
      TaxReturnConsent.create!(organization_id: client.organization_id, tax_client: client,
        consent_kind: TaxReturnConsent.kind_for(purpose), purpose_key: purpose, disclosure_version: "2026.1",
        disclosure_text_sha256: "d" * 64, signature_method: "staff_offline", signer_name: "Signer Sample",
        signature_evidence_document: evidence, granted_at: granted_at, copy_delivered_at: granted_at, copy_delivery_channel: "email",
        **attributes)
    end
  end
end

RSpec.configure do |config|
  config.include TaxConsentSpecHelpers, type: :request
end
