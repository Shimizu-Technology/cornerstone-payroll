# frozen_string_literal: true

# Scans one quarantined Tax document and settles it (#973 / p2.06b). It fails
# closed: without a verified isolated Tax runtime or a real malware scanner
# (TaxDocumentScanner.ensure_ready!) it raises before reading anything, and
# the document stays pending and undownloadable.
#
# - clean: the file is copied into the vault (size and SHA-256 re-checked), the row
#   records the vault key and drops the quarantine key, then the quarantine
#   object is removed.
# - infected: the quarantine object is removed, then the row drops its key
#   (kept if the removal failed, for a later cleanup), and a scrubbed security
#   alert is reported via Rails.error.report (table + ID + status only, zero PII).
# - pending / transient scanner outage: the row stays pending (blocked) and
#   re-enqueues with bounded backoff (30s -> 2m -> 10m -> 30m -> 1h -> 2h).
#   Emits a scrubbed stuck-pending alert once past 30 minutes, and settles to
#   terminal "error" after the final attempt.
# - error, or a non-transient scanner exception (e.g. ChecksumMismatch,
#   ObjectTooLarge): the row is marked error, the file stays in quarantine
#   (never served), and a scrubbed error alert is reported.
#
# Every read and write runs in an audited TenantScope.as_tax_system entry,
# and a result is recorded only if the row is still pending and undeleted, so
# a document deleted mid-scan never reaches the vault (its copy is removed).
#
# A file that is refused (infected or error) no longer answers what staff
# asked for (TaxDocumentRequest): in the same transaction each request it was
# marked on goes back to needed, saying the last file couldn't be used, with
# its own audit entry.
class ScanTaxReturnDocumentJob < ApplicationJob
  queue_as :tax_documents

  POLL_DELAYS = [
    30.seconds,
    2.minutes,
    10.minutes,
    30.minutes,
    1.hour,
    2.hours
  ].freeze
  STUCK_ALERT_AFTER = 30.minutes
  STUCK_ALERT_ATTEMPT = 4
  POLL_LEASE_PREFIX = "tax_doc_scan_poll_lease:"
  POLL_LEASE_BUFFER = 5.minutes
  PENDING_SINCE_PREFIX = "tax_doc_scan_pending_since:"
  PENDING_SINCE_TTL = 24.hours

  def self.poll_lease_key(document_id)
    "#{POLL_LEASE_PREFIX}#{Integer(document_id)}"
  end

  def self.pending_since_key(document_id)
    "#{PENDING_SINCE_PREFIX}#{Integer(document_id)}"
  end

  def self.poll_lease_active?(document_id)
    Rails.cache.read(poll_lease_key(document_id)).present?
  rescue StandardError
    false
  end

  def self.claim_poll_lease!(document_id, ttl:)
    Rails.cache.write(poll_lease_key(document_id), Time.current.to_i, expires_in: ttl)
  rescue StandardError
    false
  end

  def self.clear_poll_lease!(document_id)
    Rails.cache.delete(poll_lease_key(document_id))
  rescue StandardError
    false
  end

  def self.record_pending_since!(document_id, time = Time.current)
    Rails.cache.write(pending_since_key(document_id), time.to_i, expires_in: PENDING_SINCE_TTL)
  rescue StandardError
    false
  end

  def self.pending_since(document_id)
    epoch = Rails.cache.read(pending_since_key(document_id))
    Time.zone.at(Integer(epoch)) if epoch.present?
  rescue StandardError
    nil
  end

  def self.clear_pending_since!(document_id)
    Rails.cache.delete(pending_since_key(document_id))
  rescue StandardError
    false
  end

  def self.clear_scan_tracking!(document_id)
    clear_poll_lease!(document_id)
    clear_pending_since!(document_id)
  end

  def perform(document_id, organization_id, attempt: 0, force_upload: false)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    TaxDocumentScanner.ensure_ready!
    storage = TaxDocumentStorage.new

    document = tax_system(organization_id, document_id, "tax_document_scan_load") do
      TaxReturnDocument.live.find_by(id: document_id, organization_id: organization_id, scan_status: "pending")
    end
    return unless document

    attempt_index = [ Integer(attempt), 0 ].max
    status = begin
      TaxDocumentScanner.scan(document, storage: storage, force_upload: force_upload)
    rescue ClientDocumentScanner::TransientError => error
      handle_pending_or_exhaust!(document, attempt: attempt_index, reason: "transient_error", error_class: error.class.name)
      return
    rescue StandardError
      settled = settle!(document, "error")
      TaxDocumentScanner.cleanup(document)
      self.class.clear_scan_tracking!(document.id)
      report_scan_alert!(TaxDocumentScanner::ScanErrorAlert, document, status: "error") if settled
      raise
    end

    case status
    when "clean"
      self.class.clear_scan_tracking!(document.id)
      promote!(document, storage)
    when "infected"
      self.class.clear_scan_tracking!(document.id)
      discard!(document, storage)
    when "pending"
      handle_pending_or_exhaust!(document, attempt: attempt_index, reason: "awaiting_verdict")
    else
      self.class.clear_scan_tracking!(document.id)
      settled = settle!(document, status)
      report_scan_alert!(TaxDocumentScanner::ScanErrorAlert, document, status: status) if settled && status == "error"
    end
  end

  private

  def handle_pending_or_exhaust!(document, attempt:, reason:, error_class: nil)
    if attempt >= POLL_DELAYS.length
      TaxDocumentScanner.cleanup(document)
      self.class.clear_scan_tracking!(document.id)
      settled = settle!(document, "error")
      report_scan_alert!(TaxDocumentScanner::ScanErrorAlert, document, status: "error") if settled
      PayrollTelemetry.log(:warn, "tax_document_scan_exhausted",
        tax_return_document_id: document.id,
        organization_id: document.organization_id,
        attempts: attempt,
        reason: reason,
        error_class: error_class)
      return
    end

    pending_started_at = self.class.pending_since(document.id) || document.updated_at
    if attempt >= STUCK_ALERT_ATTEMPT || pending_started_at <= STUCK_ALERT_AFTER.ago
      report_scan_alert!(TaxDocumentScanner::StuckPendingAlert, document, status: "pending")
    end

    delay = POLL_DELAYS[attempt]
    self.class.record_pending_since!(document.id, pending_started_at) if self.class.pending_since(document.id).nil?
    self.class.claim_poll_lease!(document.id, ttl: delay + POLL_LEASE_BUFFER)
    PayrollTelemetry.log(:info, "tax_document_scan_deferred",
      tax_return_document_id: document.id,
      organization_id: document.organization_id,
      attempt: attempt + 1,
      wait_seconds: delay.to_i,
      reason: reason,
      error_class: error_class)
    self.class.set(wait: delay).perform_later(document.id, document.organization_id, attempt: attempt + 1)
  end

  def promote!(document, storage)
    vault_key = TaxDocumentStorage.key_for(TaxDocumentStorage::VAULT_PREFIX, organization_id: document.organization_id,
      filename: document.filename, **document.storage_namespace)
    begin
      storage.promote!(document.quarantine_key, vault_key, content_type: document.content_type,
        checksum: document.checksum_sha256, byte_size: document.byte_size)
    rescue TaxDocumentStorage::StorageError
      settled = settle!(document, "error")
      report_scan_alert!(TaxDocumentScanner::ScanErrorAlert, document, status: "error") if settled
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
    settled = settle!(document, "infected", **(removed ? { quarantine_key: nil } : {}))
    report_scan_alert!(TaxDocumentScanner::InfectedDocumentAlert, document, status: "infected") if settled
  end

  # Compare-and-set from pending, so only one result lands and a deleted
  # document is left alone. Returns whether this result was recorded.
  def settle!(document, status, **attributes)
    now = Time.current
    refused = TaxDocumentRequest::FILE_PROBLEMS.include?(status)
    tax_system(document.organization_id, document.id, "tax_document_scan_result", result: status) do
      TaxReturnDocument.transaction do
        # Staff lock the return first too, so nobody asks for the same name while its request reopens.
        TaxReturn.for_organization(document.organization_id).lock("FOR NO KEY UPDATE").find_by(id: document.tax_return_id) if refused && document.tax_return_id
        recorded = TaxReturnDocument.live.where(id: document.id, organization_id: document.organization_id, scan_status: "pending")
          .update_all(attributes.merge(scan_status: status, scanned_at: now, updated_at: now)) == 1
        reopen_document_requests!(document, status) if recorded && refused
        recorded
      end
    end
  end

  def reopen_document_requests!(document, status)
    TaxDocumentRequest.file_lost!(document, file_problem: status) do |request, open|
      TaxAuditLog.append!(organization_id: request.organization_id, tax_client_id: request.tax_client_id, actor_type: "system",
        actor_label: self.class.name, event_category: "mutation", action: "tax_document_requests#file_refused", outcome: "success",
        resource_type: "TaxDocumentRequest", resource_id: request.id, reason: "The file didn't pass its virus check",
        metadata: { tax_return_id: request.tax_return_id, tax_return_document_id: document.id, scan_status: status,
                    status: request.status, still_needed_as: open&.id,
                    changed_fields: %w[file_problem status tax_return_document_id] }.compact)
    end
  end

  def tax_system(organization_id, document_id, action, **metadata, &)
    TenantScope.as_tax_system(reason: "Scan a quarantined Tax document", actor: self.class.name,
      organization_id: organization_id, action: action, metadata: { tax_return_document_id: document_id }.merge(metadata), &)
  end

  # Scrubbed operational/security alert: table, ID, and status only — never
  # filenames, organization names, client names, or payloads.
  def report_scan_alert!(alert_class, document, status:)
    Rails.error.report(
      alert_class.new("tax_return_documents id=#{document.id} status=#{status}"),
      handled: true,
      severity: :error,
      context: { job_class: self.class.name },
      source: "tax_document_scanner"
    )
  rescue StandardError => error
    PayrollTelemetry.log(:warn, "tax_document_scan_alert_failed",
      tax_return_document_id: document.id,
      error_class: error.class.name)
  end

  # A leftover object is never served or backed up, so a failed removal is
  # logged rather than retried here. Returns whether the object was removed.
  def remove(storage, key, document)
    CertifiedPayroll::RetentionHold.refuse_delete!(key)
    storage.delete(key)
    true
  rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
    PayrollTelemetry.log(:warn, "tax_document_storage_cleanup_failed", tax_return_document_id: document.id,
      organization_id: document.organization_id, error_class: error.class.name)
    false
  end
end
