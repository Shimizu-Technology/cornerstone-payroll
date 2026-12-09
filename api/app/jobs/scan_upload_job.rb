# frozen_string_literal: true

# Scans an upload other than a client document (signed form scans and the
# staff upload paths listed in ClientDocumentScanner::SCANNED_UPLOAD_TYPES).
class ScanUploadJob < ApplicationJob
  self.rls_mode = :record

  OCR_ENQUEUE_ERROR_MESSAGE = "Background job queue unavailable. Please contact support or retry later."
  SETTLED_TIMECARD_SCAN_STATUSES = %w[clean infected error].freeze

  queue_as :default
  discard_on ActiveRecord::RecordNotFound

  def perform(record_type, record_id)
    upload = ClientDocumentScanner.scanned_upload_model(record_type).find(record_id)
    if upload.upload_scan_status != "pending"
      if upload.is_a?(Timecard) && upload.pending? && SETTLED_TIMECARD_SCAN_STATUSES.include?(upload.upload_scan_status)
        handle_timecard_scan_result(upload)
      end
      return
    end

    recorded = ClientDocumentScanner.scan!(upload)
    if recorded && upload.is_a?(Timecard) && SETTLED_TIMECARD_SCAN_STATUSES.include?(upload.upload_scan_status)
      handle_timecard_scan_result(upload)
    end
  rescue StandardError
    if upload.is_a?(Timecard) && upload.reload.upload_scan_status == "error" && upload.pending?
      mark_timecard_ocr_failed(upload, ClientDocumentScanner.terminal_block_message(upload.upload_scan_status))
    end
    raise
  end

  private

  def handle_timecard_scan_result(timecard)
    return unless timecard.pending? && SETTLED_TIMECARD_SCAN_STATUSES.include?(timecard.upload_scan_status)

    timecard.ensure_upload_usable!(:intake)
    enqueue_timecard_ocr(timecard)
  rescue ClientDocumentScanner::Blocked
    mark_timecard_ocr_failed(timecard, ClientDocumentScanner.terminal_block_message(timecard.upload_scan_status))
  end

  def enqueue_timecard_ocr(timecard)
    OcrProcessJob.perform_later(timecard.id)
  rescue StandardError => e
    Rails.logger.error("Failed to enqueue OCR job for timecard #{timecard.id}: #{e.class}: #{e.message}")
    mark_timecard_ocr_failed(timecard, OCR_ENQUEUE_ERROR_MESSAGE)
  end

  def mark_timecard_ocr_failed(timecard, message)
    return if message.blank?

    Timecard.where(id: timecard.id, ocr_status: Timecard.ocr_statuses[:pending]).update_all(
      ocr_status: Timecard.ocr_statuses[:failed],
      raw_ocr_response: { "error" => message }
    )
  end
end
