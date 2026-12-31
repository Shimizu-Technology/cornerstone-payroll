# frozen_string_literal: true

# Staff API payload for an IRS §7216 consent (#974). The signer's IP hash
# and user agent stay on the server; the response says only whether portal
# e-sign metadata is present.
module TaxReturnConsentPayload
  module_function

  def summary(consent, at: Time.current)
    {
      id: consent.id, tax_client_id: consent.tax_client_id, tax_return_id: consent.tax_return_id, tax_year: consent.tax_year,
      consent_kind: consent.consent_kind, purpose_key: consent.purpose_key, recipient_name: consent.recipient_name,
      disclosure_version: consent.disclosure_version, disclosure_text_sha256: consent.disclosure_text_sha256,
      signature_method: consent.signature_method, signer_name: consent.signer_name,
      signature_evidence_document_id: consent.signature_evidence_document_id, paper_on_file: consent.paper_on_file,
      esign_metadata_recorded: consent.signer_ip_hash.present? && consent.signer_user_agent.present?,
      granted_at: consent.granted_at.iso8601, expires_at: consent.expires_at.iso8601,
      copy_delivered_at: consent.copy_delivered_at.iso8601, copy_delivery_channel: consent.copy_delivery_channel,
      status: consent.status(at), active: consent.active?(at),
      revoked_at: consent.revoked_at&.iso8601, revoked_by_id: consent.revoked_by_id, revocation_reason: consent.revocation_reason,
      created_by_id: consent.created_by_id, created_at: consent.created_at.iso8601
    }
  end
end
