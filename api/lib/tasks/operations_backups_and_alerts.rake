# frozen_string_literal: true

namespace :operations do
  namespace :storage_backup do
    desc "Print the latest and last-good document storage backup run as JSON"
    task status: :environment do
      latest = StorageBackupRun.recent.first
      last_good = StorageBackupRun.last_good

      format_run = lambda do |run|
        return nil unless run

        {
          id: run.id,
          status: run.status,
          reason: run.reason,
          source_bucket: run.source_bucket,
          backup_bucket: run.backup_bucket,
          started_at: run.started_at.utc.iso8601,
          finished_at: run.finished_at.utc.iso8601,
          scanned_count: run.scanned_count,
          copied_count: run.copied_count,
          skipped_count: run.skipped_count,
          failed_count: run.failed_count,
          bytes_copied: run.bytes_copied,
          duration_ms: run.duration_ms,
          truncated: run.truncated
        }
      end

      puts JSON.generate(
        event: "storage_backup_status",
        last_good_at: last_good&.finished_at&.utc&.iso8601,
        last_good: format_run.call(last_good),
        latest: format_run.call(latest)
      )
    end

    desc "Run one bounded document storage backup pass immediately"
    task run: :environment do
      result = StorageBackupService.new.call
      puts JSON.generate(
        event: "storage_backup_run",
        run_id: result.run_id,
        status: result.status,
        reason: result.reason,
        scanned_count: result.scanned_count,
        copied_count: result.copied_count,
        skipped_count: result.skipped_count,
        failed_count: result.failed_count,
        bytes_copied: result.bytes_copied,
        duration_ms: result.duration_ms,
        truncated: result.truncated
      )
    end
  end

  namespace :tax_document_backup do
    desc "Run one bounded Tax Documents Vault backup pass immediately (no-op until TAX_BACKUP_S3_* and TAX_DOCUMENTS_BUCKET are set)"
    task run: :environment do
      after_id = Integer(ENV.fetch("AFTER_ID", "0"), 10)
      result = TaxDocumentBackupService.new.call(after_id: after_id)
      puts JSON.generate(
        event: "tax_document_backup_run",
        status: result.status,
        reason: result.reason,
        copied_count: result.copied_count,
        skipped_count: result.skipped_count,
        failed_count: result.failed_count,
        last_id: result.last_id,
        truncated: result.truncated
      )
    end

    desc "Print Tax storage, Tax backup, and Tax malware scanner configuration readiness (setting names only, no secrets)"
    task readiness: :environment do
      storage_failure = TaxDocumentStorage.configuration_failure
      backup_failure = TaxDocumentBackupService.configuration_failure
      scanner_failure = TaxDocumentScanner.configuration_failure
      puts JSON.generate(
        event: "tax_document_storage_readiness",
        storage_ready: storage_failure.nil?,
        storage_detail: storage_failure || "configured",
        backup_ready: backup_failure.nil?,
        backup_detail: backup_failure || "configured",
        scanner_ready: scanner_failure.nil?,
        scanner_engine: TaxDocumentScanner.configured_engine,
        scanner_detail: scanner_failure || "configured"
      )
    end
  end

  namespace :error_alert do
    desc "Send one synthetic non-PII error alert to verify ERROR_ALERT_RECIPIENTS delivery"
    task test: :environment do
      error = StandardError.new("Synthetic recovery drill error alert test (no PII)")
      Rails.error.report(
        error,
        handled: true,
        severity: :error,
        context: { job_class: "OperationsErrorAlertTest" },
        source: "operations.error_alert.test"
      )
      puts JSON.generate(
        event: "error_alert_test_dispatched",
        configured: ENV["ERROR_ALERT_RECIPIENTS"].to_s.strip.present?,
        environment: ENV["DEPLOYMENT_ENV"].presence || Rails.env.to_s
      )
    end
  end
end
