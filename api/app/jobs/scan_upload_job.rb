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

    recorded = ClientDocumentScanner.scan!(upload)
    handle_timecard_scan_result(upload) if recorded && upload.is_a?(Timecard)
  rescue StandardError
    if upload.is_a?(Timecard) && upload.reload.upload_scan_status == "error" && upload.pending?
      mark_timecard_ocr_blocked(upload, timecard_blocked_message(upload))
    end
    raise
  end

  private

  def handle_timecard_scan_result(timecard)
    return unless timecard.pending?

    timecard.ensure_upload_usable!(:intake)
    OcrProcessJob.perform_later(timecard.id)
  rescue ClientDocumentScanner::Blocked => e
    mark_timecard_ocr_blocked(timecard, e.message)
  end

  def timecard_blocked_message(timecard)
    timecard.ensure_upload_usable!(:intake)
    nil
  rescue ClientDocumentScanner::Blocked => e
    e.message
  end

  def mark_timecard_ocr_blocked(timecard, message)
    return if message.blank?

    Timecard.where(id: timecard.id, ocr_status: Timecard.ocr_statuses[:pending]).update_all(
      ocr_status: Timecard.ocr_statuses[:failed],
      raw_ocr_response: { "error" => message }
    )
  end
end
