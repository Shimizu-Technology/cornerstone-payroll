# frozen_string_literal: true

module Timekeeping
  module Retirement
    # A reservation, a retry delay or quarantine is never proof of delivery.
    module PendingWork
      INVENTORY = {
        "batch_acknowledgements" => AirePayrollAcknowledgement,
        "entry_acknowledgements" => AirePayrollEntryAcknowledgement,
        "correction_receipts" => TimeTrackingCorrectionReceipt,
        "calendar_publications" => AirePayrollCalendarPublication,
        "events" => AirePayrollEvent,
        "late_hours_runs" => TimeTrackingLateHoursRun,
        "manual_allocations" => TimeTrackingManualAllocation,
        "history_operations" => AireHistoryOperation
      }.freeze

      module_function

      def counts(company)
        sources = TimeTrackingSource.where(company_id: company.id)
        INVENTORY.transform_values { |model| for_sources(model, sources).merge(scope(model)).count }
      end

      def for_sources(model, sources)
        case model.name
        when "AirePayrollAcknowledgement", "AirePayrollEntryAcknowledgement"
          model.where(time_tracking_import_id: TimeTrackingImport.where(time_tracking_source_id: sources).select(:id))
        when "TimeTrackingCorrectionReceipt"
          model.where(time_tracking_correction_disposition_id: TimeTrackingCorrectionDisposition.where(time_tracking_source_id: sources).select(:id))
        when "AirePayrollCalendarPublication"
          model.where(aire_payroll_calendar_period_id: AirePayrollCalendarPeriod.where(time_tracking_source_id: sources).select(:id))
        else
          model.where(time_tracking_source_id: sources)
        end
      end

      def scope(model)
        case model.name
        when "AirePayrollAcknowledgement", "AirePayrollEntryAcknowledgement", "TimeTrackingCorrectionReceipt"
          model.where(delivered_at: nil)
        when "AirePayrollCalendarPublication"
          # A missing timer on the last failed revision does not establish
          # delivery. Only an older, unscheduled failure has been replaced.
          latest = model.where(<<~SQL.squish)
            NOT EXISTS (SELECT 1 FROM aire_payroll_calendar_publications newer
              WHERE newer.aire_payroll_calendar_period_id = aire_payroll_calendar_publications.aire_payroll_calendar_period_id
                AND newer.schedule_version > aire_payroll_calendar_publications.schedule_version)
          SQL
          failed = model.where(delivery_status: "failed")
          model.where(delivery_status: "pending").or(failed.where.not(next_delivery_attempt_at: nil)).or(failed.merge(latest))
        when "AirePayrollEvent"
          model.where(verification_status: %w[pending failed])
        when "TimeTrackingLateHoursRun"
          model.where(applied_at: nil).where.not(state: %w[rejected cancelled])
        when "TimeTrackingManualAllocation"
          model.where(status: %w[pending_commit committed]).or(model.where.not(payment_cancellation_intent: {}))
            .or(model.pending_payment_resolution).or(model.not_voided.where.not(payment_issue_intent: {}))
            .or(model.not_voided.where.not(last_sync_error: nil))
        when "AireHistoryOperation"
          model.where(status: "queued")
        else
          raise ArgumentError, "Unknown legacy work type"
        end
      end
    end
  end
end
