# frozen_string_literal: true

class ReleaseNoteScreenshotCleanupJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(cleanup_id = nil)
    scope = ReleaseNoteScreenshotCleanup.pending
    # Fewest attempts first so repeatedly failing keys cannot starve newer ones.
    scope = cleanup_id ? scope.where(id: cleanup_id) : scope.order(:attempts, :id).limit(100)
    # process_now! skips a key CertifiedPayroll::RetentionHold holds (CP-1.8a) before it deletes.
    scope.each(&:process_now!)
  end
end
