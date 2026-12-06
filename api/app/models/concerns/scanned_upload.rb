# frozen_string_literal: true

# The scanner seam for a stored upload: its current scan status, the storage
# keys a scanner reads, and a compare-and-set result write. See
# ClientDocumentScanner for the enforcement switch.
module ScannedUpload
  extend ActiveSupport::Concern

  included do
    class_attribute :upload_scan_status_column, instance_writer: false, default: "scan_status"
    class_attribute :upload_scan_key_column, instance_writer: false
  end

  class_methods do
    # Queues ScanUploadJob after a commit that leaves the upload pending. The
    # no-op scanner starts uploads not_scanned, so it never queues one. Name a
    # key_column when a replacement file reuses the row (logos), so a result
    # lands only if the scanned file is still the current one.
    def scans_uploads(status_column: "scan_status", key_column: nil, &storage_keys)
      self.upload_scan_status_column = status_column.to_s
      self.upload_scan_key_column = key_column&.to_s
      define_method(:scan_storage_keys) { Array(instance_exec(&storage_keys)).compact_blank }
      after_commit :enqueue_upload_scan, on: %i[create update], if: :upload_scan_requested?
    end

    # The rows that hold scan state, for the recovery sweep.
    def upload_scan_states = all
    def upload_scan_record_id(state) = state.id
  end

  def upload_scan_status
    self[upload_scan_status_column]
  end

  def upload_scan_usable?
    ClientDocumentScanner.usable_status?(upload_scan_status)
  end

  def record_scan_result!(from:, to:)
    scanned = self.class.where(id: id, upload_scan_status_column => from)
    scanned = scanned.where(upload_scan_key_column => self[upload_scan_key_column]) if upload_scan_key_column
    scanned.update_all(upload_scan_status_column => to, updated_at: Time.current) == 1
  end

  def ensure_upload_usable!(purpose = :download)
    ClientDocumentScanner.ensure_allowed!(self, purpose: purpose)
  end

  private

  def upload_scan_requested?
    saved_change_to_attribute?(upload_scan_status_column) && upload_scan_status == "pending"
  end

  def enqueue_upload_scan
    ScanUploadJob.perform_later(self.class.name, id)
  rescue StandardError => e
    # The upload has committed. Keep it pending for the recovery sweep.
    Rails.logger.error("#{self.class.name} scan enqueue failed for #{id}: #{e.class}")
  end
end
