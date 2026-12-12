# frozen_string_literal: true

# Staff API payload for a Tax Documents Vault file (#973). Storage and
# quarantine keys never leave the server; a file is opened only through a
# short-lived signed link from download_url, and only once it's clean.
module TaxReturnDocumentPayload
  module_function

  def summary(document)
    {
      id: document.id, tax_return_id: document.tax_return_id, tax_client_id: document.tax_client_id,
      tax_intake_submission_id: document.tax_intake_submission_id,
      category: document.category, filename: document.filename, content_type: document.content_type,
      byte_size: document.byte_size, checksum_sha256: document.checksum_sha256, description: document.description,
      client_visible: document.client_visible, scan_status: document.scan_status,
      scanned_at: document.scanned_at&.iso8601, downloadable: document.downloadable?,
      upload_source: document.upload_source, uploaded_by: user_reference(document.uploaded_by, document.legacy_uploaded_by_name),
      created_at: document.created_at.iso8601, updated_at: document.updated_at.iso8601
    }
  end

  def user_reference(user, legacy_name)
    return { id: user.id, name: user.name } if user

    { id: nil, name: legacy_name } if legacy_name
  end
end
