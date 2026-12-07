# frozen_string_literal: true

# Scans one quarantined Tax document and settles it (#973). It fails closed:
# without a verified isolated Tax runtime or a real malware scanner
# (TaxDocumentScanner.ensure_ready!) it raises before reading anything, and
# the document stays pending and undownloadable.
#
# - clean: the file is copied into the vault (size and SHA-256 re-checked), the row
#   records the vault key and drops the quarantine key, then the quarantine
#   object is removed.
# - infected: the quarantine object is removed, then the row drops its key
#   (kept if the removal failed, for a later cleanup).
# - error, or a scanner exception: the row is marked error and the file stays
#   in quarantine; it's never served.
#
# Every read and write runs in an audited TenantScope.as_tax_system entry,
# and a result is recorded only if the row is still pending and undeleted, so
# a document deleted mid-scan never reaches the vault (its copy is removed).
class ScanTaxReturnDocumentJob < ApplicationJob
  queue_as :default

  def perform(document_id, organization_id)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    TaxDocumentScanner.ensure_ready!
    storage = TaxDocumentStorage.new

    document = tax_system(organization_id, document_id, "tax_document_scan_load") do
      TaxReturnDocument.live.find_by(id: document_id, organization_id: organization_id, scan_status: "pending")
    end
    return unless document

    status = begin
      TaxDocumentScanner.scan(document, storage: storage)
    rescue StandardError
      settle!(document, "error")
      raise
    end

    case status
    when "clean" then promote!(document, storage)
    when "infected" then discard!(document, storage)
    when "pending" then nil
    else settle!(document, status)
    end
  end

  private

  def promote!(document, storage)
    vault_key = TaxDocumentStorage.key_for(TaxDocumentStorage::VAULT_PREFIX, organization_id: document.organization_id,
      tax_return_id: document.tax_return_id, filename: document.filename)
    begin
      storage.promote!(document.quarantine_key, vault_key, content_type: document.content_type,
        checksum: document.checksum_sha256, byte_size: document.byte_size)
    rescue TaxDocumentStorage::StorageError
      settle!(document, "error")
      raise
    end

    settled = begin
      settle!(document, "clean", storage_key: vault_key, quarantine_key: nil)
    rescue StandardError
      # A failed result write (database or audit) must not leave an
      # unreferenced vault copy behind; the row stays pending for a retry.
      remove(storage, vault_key, document)
      raise
    end
    remove(storage, settled ? document.quarantine_key : vault_key, document)
  end

  def discard!(document, storage)
    removed = remove(storage, document.quarantine_key, document)
    settle!(document, "infected", **(removed ? { quarantine_key: nil } : {}))
  end

  # Compare-and-set from pending, so only one result lands and a deleted
  # document is left alone. Returns whether this result was recorded.
  def settle!(document, status, **attributes)
    now = Time.current
    tax_system(document.organization_id, document.id, "tax_document_scan_result", result: status) do
      TaxReturnDocument.live.where(id: document.id, organization_id: document.organization_id, scan_status: "pending")
        .update_all(attributes.merge(scan_status: status, scanned_at: now, updated_at: now)) == 1
    end
  end

  def tax_system(organization_id, document_id, action, **metadata, &)
    TenantScope.as_tax_system(reason: "Scan a quarantined Tax document", actor: self.class.name,
      organization_id: organization_id, action: action, metadata: { tax_return_document_id: document_id }.merge(metadata), &)
  end

  # A leftover object is never served or backed up, so a failed removal is
  # logged rather than retried here. Returns whether the object was removed.
  def remove(storage, key, document)
    storage.delete(key)
    true
  rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
    PayrollTelemetry.log(:warn, "tax_document_storage_cleanup_failed", tax_return_document_id: document.id,
      organization_id: document.organization_id, error_class: error.class.name)
    false
  end
end
