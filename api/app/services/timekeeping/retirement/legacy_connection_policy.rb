# frozen_string_literal: true

module Timekeeping
  module Retirement
    # The original source owns the work even if a different connection is now
    # active for this company. A native period fence alone never retires it.
    module LegacyConnectionPolicy
      JOB_ACTION = "timekeeping_retirement#legacy_job_retired"
      INBOUND_ACTION = "timekeeping_retirement#legacy_inbound_refused"

      # ConnectedPayrollJob normally defers these indefinitely while paused,
      # before entering perform. Resolve just the original queued record.
      PAUSED_JOBS = {
        "AirePayrollCalendarSourceRefreshJob" => TimeTrackingSource,
        "AirePayrollCalendarDeliveryJob" => AirePayrollCalendarPublication,
        "AirePayrollEventVerificationJob" => AirePayrollEvent,
        "AirePayrollStatusSyncJob" => AirePayrollAcknowledgement,
        "AirePayrollEntryStatusSyncJob" => AirePayrollEntryAcknowledgement,
        "AireManualAllocationSyncJob" => TimeTrackingManualAllocation,
        "TimeTrackingCorrectionReceiptJob" => TimeTrackingCorrectionReceipt
      }.freeze

      module_function

      def retired_while_paused?(job)
        model = PAUSED_JOBS[job.class.name]
        record = model&.find_by(id: job.arguments.first)
        record && stop?(record)
      end

      def stop?(record)
        source = case record
        when TimeTrackingSource then record
        when AirePayrollCalendarPublication then record.aire_payroll_calendar_period.time_tracking_source
        when AirePayrollAcknowledgement, AirePayrollEntryAcknowledgement then record.time_tracking_import.time_tracking_source
        when TimeTrackingCorrectionReceipt then record.time_tracking_correction_disposition.time_tracking_source
        else record.time_tracking_source
        end
        return false if source.active?

        pending = !record.is_a?(TimeTrackingSource) && PendingWork.scope(record.class).exists?(id: record.id)
        record_once(source, record, JOB_ACTION, disposition: pending ? "pending_work_preserved" : "retired")
        true
      end

      # Exclude inactive work BEFORE the dispatcher limit. Otherwise a full
      # batch of preserved obligations could starve another company's close.
      def dispatchable(due)
        retired = TimeTrackingSource.where(active: false)
        return due unless retired.exists?

        inactive = PendingWork.for_sources(due.model, retired)
        logged = AuditLog.where(company_id: retired.select(:company_id), action: JOB_ACTION, record_type: due.model.name)
          .where.not(record_id: nil)
        due.merge(inactive).where.not(id: logged.select(:record_id)).limit(100).each do |row|
          # A failed write must not poison a caller's transaction. The next sweep retries the missing audit.
          AuditLog.transaction(requires_new: true) { stop?(row) }
        rescue StandardError => e
          Rails.logger.error("Retirement audit failed: #{e.class.name}")
        end
        due.where.not(id: inactive.select(:id))
      end

      def refuse_inbound(source, event_id)
        record_once(source, source, INBOUND_ACTION, disposition: "refused", event_sha256: Digest::SHA256.hexdigest(event_id))
      end

      # A transaction-scoped lock makes concurrent deliveries share one
      # append-only disposition without adding a unique index or editing proof.
      def record_once(source, record, action, **metadata)
        identity = { company_id: source.company_id, action: action, record_type: record.class.name, record_id: record.id }
        key = TimeTracking::CanonicalPayload.checksum([ identity, metadata ])
        AuditLog.transaction do
          AuditLog.connection.execute("SELECT pg_advisory_xact_lock(#{key[0, 15].to_i(16)})")
          # Contains, not equals: the log adds where an entry came from.
          next if AuditLog.where(identity).exists?([ "metadata @> ?::jsonb", metadata.to_json ])

          Current.with_isolated_actor(AuditActor.system_job(name)) do
            AuditLog.record!(**identity, actor: Current.actor, event_category: "integration", metadata: metadata)
          end
        end
      end
      private_class_method :record_once
    end
  end
end
