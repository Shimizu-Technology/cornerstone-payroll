# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    # Both adapters use the same trust anchor. An export cannot select its own
    # company, dates, source installation, or checksum.
    class Batch
      class Stored
        def read(import)
          import.raw_payload.deep_dup
        end
      end

      class Snapshot
        def initialize(payload)
          @payload = payload.deep_dup
        end

        def read(_import)
          @payload.deep_dup
        end
      end

      attr_reader :payload, :import, :source

      def initialize(period, batch_id, adapter)
        @import = period.time_tracking_imports.where(company_id: period.company_id, status: "applied")
          .where.not(external_batch_id: nil).sole
        @source = import.time_tracking_source
        raise Refused unless source.company_id == period.company_id && source.source_type == "aire_services" &&
          import.external_batch_id == batch_id && import.contract_version == "2.0" &&
          import.start_date == period.start_date && import.end_date == period.end_date

        @payload = adapter.read(import)
        TimeTracking::PayrollBatchPayloadValidator.new(payload: payload, start_date: period.start_date,
          end_date: period.end_date).validate!
        TimeTracking::ConnectionIdentity.validate!(source: source, payload: payload)
        raise Refused unless payload["batch_id"] == batch_id && payload["purpose"] != "supplemental" &&
          Time.iso8601(payload.fetch("cutoff_at")) == import.source_cutoff_at &&
          checksum == import.external_batch_checksum && checksum == import.source_payload_hash

        calendar = AirePayrollCalendarPeriod.find_by(pay_period: period, time_tracking_source: source)
        event = AirePayrollEvent.find_by(time_tracking_source: source, payroll_batch_id: batch_id)
        return unless event || calendar

        raise Refused unless event&.verified? && event.payroll_batch_checksum == checksum &&
          calendar&.company_id == period.company_id && calendar.latest_verified_event == event
      end

      def checksum
        payload.fetch("export").fetch("checksum")
      end

      # The import validator allows 0.01h of rounding drift. The comparison
      # must report even that difference, including in the source rollups.
      def compare_totals(report, worker, row, lines)
        fields = %w[total_hours regular_hours overtime_hours]
        sums = fields.index_with { |key| lines.sum(0.to_d) { |line| BigDecimal(line.fetch(key).to_s) } }
        declared = fields.index_with { |key| BigDecimal(row.fetch(key).to_s) }
        report.compare(worker, "source_totals", sums, declared)
      end

      def workers
        rows = payload.fetch("employees").index_by { |row| row.fetch("source_user_id").to_s }
          .transform_values { |row| row.except("holds") }
        payload.fetch("exclusions").each do |held|
          id = held.fetch("source_user_id").to_s
          worker = rows[id] ||= held.slice("source_user_id", "source_user_uuid").merge("adjustments" => [])
          raise Refused if held["source_user_uuid"].present? && worker["source_user_uuid"].present? &&
            held["source_user_uuid"] != worker["source_user_uuid"]

          worker["source_user_uuid"] ||= held["source_user_uuid"]
          (worker["holds"] ||= []) << held
        end
        rows.sort
      end
    end
  end
end
