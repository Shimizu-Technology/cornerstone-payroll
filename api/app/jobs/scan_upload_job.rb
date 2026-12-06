# frozen_string_literal: true

# Scans an upload other than a client document (signed form scans and the
# staff upload paths listed in ClientDocumentScanner::SCANNED_UPLOAD_TYPES).
class ScanUploadJob < ApplicationJob
  self.rls_mode = :record

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  def perform(record_type, record_id)
    upload = ClientDocumentScanner.scanned_upload_model(record_type).find(record_id)
    return unless upload.upload_scan_status == "pending"

    ClientDocumentScanner.scan!(upload)
  end
end
