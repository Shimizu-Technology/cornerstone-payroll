# frozen_string_literal: true

class PortalUploadCleanupJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(cleanup_id = nil)
    scope = PortalUploadCleanup.where(completed_at: nil)
    # Fewest attempts first, so files that keep failing cannot starve newer ones.
    scope = cleanup_id ? scope.where(id: cleanup_id) : scope.order(:attempts, :id).limit(100)
    scope.each do |cleanup|
      cleanup.with_lock do
        next if cleanup.completed_at

        cleanup.attempts += 1
        begin
          # Keep certified payroll records under retention (CP-1.8a) and objects referenced by committed signed form evidence.
          if CertifiedPayroll::RetentionHold.held?(cleanup.file_key) ||
              EmployeeSignedFormUpload.exists?(storage_key: cleanup.file_key) ||
              EmployeeW4Signature.exists?(pdf_storage_key: cleanup.file_key) ||
              EmployeeW9Submission.exists?(pdf_storage_key: cleanup.file_key) ||
              CertifiedPayrollWageDetermination.document_key_used?(cleanup.file_key) ||
              CertifiedPayrollSignature.unscoped.exists?(pdf_storage_key: cleanup.file_key)
            Rails.logger.warn("Skipped portal upload cleanup for a retained certified payroll file or committed signed form key")
          else
            R2StorageService.new.delete(cleanup.file_key)
          end
          cleanup.completed_at = Time.current
          cleanup.last_error_class = nil
        rescue StandardError => error
          cleanup.last_error_class = error.class.name
        end
        cleanup.save!
      end
    end
  end
end
