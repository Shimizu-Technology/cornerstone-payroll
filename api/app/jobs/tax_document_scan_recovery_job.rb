# frozen_string_literal: true

# Periodic recovery sweep for Tax Documents Vault rows left pending after a
# worker crash, queue loss, or scanner outage (p2.06b).
#
# - Completely inert (touches no Tax table and needs no isolated runtime) while
#   Tax malware scanning or Tax storage is unconfigured.
# - Skips documents that have an active ScanTaxReturnDocumentJob poll lease so
#   long legitimate backoff waits (30m/1h/2h) do not spawn duplicate chains.
# - Measures pending age from the current pending cycle's start (recorded in
#   Solid Cache or the row's updated_at, never created_at) so rescanned
#   documents get a fresh retry and alert window.
# - Emits a scrubbed Rails.error.report alert (table + ID + status only, zero
#   PII) for any live document pending longer than 30 minutes.
# - Caps recovery at MAX_PENDING_AGE by handing the job the final attempt index
#   so an abandoned scan converges to terminal "error" instead of looping forever.
class TaxDocumentScanRecoveryJob < ApplicationJob
  queue_as :tax_documents

  STALE_AFTER = 15.minutes
  STUCK_ALERT_AFTER = 30.minutes
  MAX_PENDING_AGE = 4.hours
  BATCH_SIZE = 100
  RECOVERY_ATTEMPT = 3

  def perform
    return if TaxDocumentScanner.readiness_failure.present? || TaxDocumentStorage.configuration_failure.present?

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    now = Time.current

    stale_rows = TenantScope.as_tax_system(
      reason: "Recover pending Tax document scans",
      actor: self.class.name,
      action: "tax_document_scan_recovery",
      metadata: { stale_before: (now - STALE_AFTER).utc.iso8601, limit: BATCH_SIZE }
    ) do
      TaxReturnDocument.live
        .where(scan_status: "pending", updated_at: ...(now - STALE_AFTER))
        .order(:updated_at, :id)
        .limit(BATCH_SIZE)
        .pluck(:id, :organization_id, :updated_at)
    end

    stale_rows.each do |id, organization_id, updated_at|
      pending_started_at = ScanTaxReturnDocumentJob.pending_since(id) || updated_at
      if pending_started_at <= now - STUCK_ALERT_AFTER
        report_stuck_pending!(id)
      end

      next if ScanTaxReturnDocumentJob.poll_lease_active?(id)

      claimed = claim_for_recovery!(id, organization_id, previous_updated_at: updated_at, now: now)
      next unless claimed

      ScanTaxReturnDocumentJob.record_pending_since!(id, pending_started_at) if ScanTaxReturnDocumentJob.pending_since(id).nil?
      exhausted = pending_started_at <= now - MAX_PENDING_AGE
      attempt = exhausted ? ScanTaxReturnDocumentJob::POLL_DELAYS.length : RECOVERY_ATTEMPT
      ScanTaxReturnDocumentJob.claim_poll_lease!(id, ttl: STALE_AFTER)
      ScanTaxReturnDocumentJob.perform_later(id, organization_id, attempt: attempt)
    rescue StandardError => error
      PayrollTelemetry.log(:error, "tax_document_scan_recovery_enqueue_failed",
        tax_return_document_id: id,
        organization_id: organization_id,
        error_class: error.class.name)
    end
  end

  private

  def claim_for_recovery!(id, organization_id, previous_updated_at:, now:)
    TenantScope.as_tax_system(
      reason: "Claim stale pending Tax document for scan recovery",
      actor: self.class.name,
      organization_id: organization_id,
      action: "tax_document_scan_recovery_claim",
      metadata: { tax_return_document_id: id }
    ) do
      TaxReturnDocument.live
        .where(id: id, organization_id: organization_id, scan_status: "pending", updated_at: previous_updated_at)
        .update_all(updated_at: now) == 1
    end
  end

  def report_stuck_pending!(document_id)
    Rails.error.report(
      TaxDocumentScanner::StuckPendingAlert.new("tax_return_documents id=#{document_id} status=pending"),
      handled: true,
      severity: :error,
      context: { job_class: self.class.name },
      source: "tax_document_scanner"
    )
  rescue StandardError => error
    PayrollTelemetry.log(:warn, "tax_document_scan_alert_failed",
      tax_return_document_id: document_id,
      error_class: error.class.name)
  end
end
