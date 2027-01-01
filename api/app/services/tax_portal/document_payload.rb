# frozen_string_literal: true

module TaxPortal
  # Tax Client Portal payload for a Tax document (#984). Storage keys,
  # checksums, staff names and what staff wrote about the file never leave
  # the server; a file opens only through a short-lived signed link once it
  # scanned clean.
  module DocumentPayload
    module_function

    def summary(document, user:)
      {
        id: document.id, tax_return_id: document.tax_return_id, category: document.category,
        filename: document.filename, content_type: document.content_type, byte_size: document.byte_size,
        scan_status: document.scan_status, downloadable: document.downloadable?,
        upload_source: document.upload_source, uploaded_by_you: document.uploaded_by_id.present? && document.uploaded_by_id == user.id,
        created_at: document.created_at.iso8601
      }
    end
  end
end
