# frozen_string_literal: true

# Retryable operational intent to delete an unreferenced release-note screenshot
# object from R2 storage after the DB removal or failed upload settles.
class ReleaseNoteScreenshotCleanup < ApplicationRecord
  belongs_to :organization

  validates :organization_id, presence: true
  validates :storage_key, presence: true, length: { maximum: 500 }, uniqueness: true

  scope :pending, -> { where(completed_at: nil) }

  after_create_commit :enqueue_cleanup

  # Attempts immediate cleanup after commit. Marks completed_at on success;
  # records attempts and last_error_class on failure so the background job retries.
  def process_now!(storage: nil)
    with_lock do
      return true if completed_at.present?

      self.attempts += 1
      begin
        if CertifiedPayroll::RetentionHold.held?(storage_key)
          Rails.logger.warn("[ReleaseNoteScreenshotCleanup] Skipped cleanup for a retained certified payroll key")
        elsif ReleaseNoteScreenshot.exists?(storage_key: storage_key)
          Rails.logger.warn("[ReleaseNoteScreenshotCleanup] Skipped cleanup for committed screenshot key #{storage_key}")
        else
          (storage || R2StorageService.new).delete(storage_key)
        end
        self.completed_at = Time.current
        self.last_error_class = nil
        save!
        true
      rescue StandardError => e
        self.last_error_class = e.class.name
        save!
        Rails.logger.warn("[ReleaseNoteScreenshotCleanup] Failed to delete #{storage_key}: #{e.class}: #{e.message}")
        false
      end
    end
  end

  private

  def enqueue_cleanup
    ReleaseNoteScreenshotCleanupJob.perform_later(id)
  rescue StandardError => e
    # The recurring dispatcher recovers after a queue outage.
    Rails.logger.error("[ReleaseNoteScreenshotCleanup] Enqueue failed: #{e.class.name}")
  end
end
