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
