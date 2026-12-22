# frozen_string_literal: true

# Daily copy of clean Tax Documents Vault objects to the dedicated write-only
# Tax backup bucket. Stays inert (skips before touching any Tax table or
# isolated runtime check) until TAX_BACKUP_S3_* and TAX_DOCUMENTS_BUCKET are
# configured in production.
class TaxDocumentBackupJob < ApplicationJob
  queue_as :tax_documents

  def perform(after_id: 0)
    TaxDocumentBackupService.new.call(after_id: after_id)
  end
end
