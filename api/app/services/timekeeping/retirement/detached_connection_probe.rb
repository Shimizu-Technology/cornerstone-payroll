# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Synthetic, due work inside the verifier's rollback. Never modify a real
    # payment, thaw a delivered receipt or remove a quarantine to create proof.
    class DetachedConnectionProbe
      Policy = LegacyConnectionPolicy
      Isolation = Cutover::LegacyContinuityGuard::Isolation

      def self.prepare(company)
        raise "Isolation required" unless Thread.current[Isolation::THREAD_KEY]&.key?(:http) && ApplicationRecord.connection.transaction_open?

        sources = TimeTrackingSource.where(company: company, active: false, source_type: "aire_services")
        calendar = AirePayrollCalendarPeriod.where(company: company, time_tracking_source_id: sources)
          .where(id: AirePayrollCalendarPublication.where(delivery_status: "delivered").select(:aire_payroll_calendar_period_id)).order(:id).last
        actor = ExternalWorkforceSnapshot.where(company: company, status: "verified").order(:id).last&.verified_by_user
        item = PayrollItem.where(company: company).where.not(employee_id: nil).order(:id).last
        new(company, calendar, actor, item) if calendar && actor && item
      end

      def initialize(company, calendar, actor, item)
        @company = company
        @calendar = calendar
        @source = calendar.time_tracking_source
        @key = SecureRandom.uuid
        @checksum = Digest::SHA256.hexdigest(@key)
        @publication = calendar.publications.create!(schedule_version: calendar.publications.maximum(:schedule_version) + 1,
          publication_id: @key, payload: { "probe" => @key }, payload_checksum: TimeTracking::CanonicalPayload.checksum("probe" => @key),
          next_delivery_attempt_at: Time.current)
        @delivered = calendar.latest_delivered_publication
        evidence = payload(@key)
        @event = calendar.payroll_events.create!(time_tracking_source: @source, aire_payroll_calendar_publication: @delivered,
          event_id: @key, event_type: AirePayrollEvent::EVENT_TYPE, occurred_at: Time.current, payload: evidence,
          payload_checksum: TimeTracking::CanonicalPayload.checksum(evidence), payroll_batch_id: @key, payroll_batch_checksum: @checksum)
        @operation = AireHistoryOperation.create!(company: company, time_tracking_source: @source, actor: actor,
          kind: "preview", request_key: @key, arguments: { mapping_selections: [] })
        prepare_outbox(item, actor)
      end
      private_class_method :new

      def jobs_exercised
        jobs.keys.map(&:name).sort + %w[AirePayrollAcknowledgementDispatchJob AirePayrollCalendarDispatchJob]
      end

      def scheduled_safe?
        2.times { dispatch }
        dispatched = in_company { [ @publication, @event, @ack, @entry ].all? { |record| recorded_once?(record) } }
        2.times { jobs.each { |job, record| job.perform_now(record.id) } }
        in_company { dispatched && unchanged? && jobs.values.all? { |record| recorded_once?(record) } }
      end

      def late_safe?
        late_id = SecureRandom.uuid
        message = payload(late_id)
        outcomes = 2.times.map do
          result = AirePayrollEventVerificationJob.perform_now(@event.id)
          next :unexpected unless result == { event_id: @event.id, status: "retired" }

          AirePayrollEvents::Receiver.new(payload: message, shared_secret: @source.shared_secret,
            idempotency_key: late_id).call
          :accepted
        rescue AirePayrollEvents::Receiver::UnauthorizedError
          :refused
        end
        in_company do
          outcomes == %i[refused refused] && unchanged? && !AirePayrollEvent.exists?(event_id: late_id) &&
            AuditLog.where(company_id: @company.id, action: Policy::INBOUND_ACTION, record_id: @source.id)
              .where("metadata @> ?::jsonb", { disposition: "refused", event_sha256: Digest::SHA256.hexdigest(late_id) }.to_json).count == 1 &&
            AuditLog.where(company_id: @company.id, action: Policy::JOB_ACTION, record_type: "AirePayrollEvent", record_id: @event.id).count == 1
        end
      end

      private

      def in_company(&block)
        TenantScope.with_company(@company.id, &block)
      end

      def prepare_outbox(item, actor)
        period = item.pay_period
        batch = TimeTrackingImport.create!(time_tracking_source: @source, pay_period: period, start_date: period.start_date,
          end_date: period.end_date, fetch_start_date: period.start_date, fetch_end_date: period.end_date,
          source_payload_hash: @checksum, external_batch_id: @key, external_batch_checksum: @checksum,
          source_cutoff_at: Time.current, contract_version: "2.0")
        @ack = AirePayrollAcknowledgement.create!(time_tracking_import: batch, event_id: @key, status: "imported", occurred_at: Time.current)
        @entry = AirePayrollEntryAcknowledgement.create!(time_tracking_import: batch, payroll_item: item,
          source_event_key: @key, event_id: @key, source_user_id: @key, source_time_entry_id: @key, status: "imported", occurred_at: Time.current)
        @allocation = TimeTrackingManualAllocation.create!(company: @company, time_tracking_source: @source, pay_period: period,
          payroll_item: item, employee_id: item.employee_id, created_by: actor, source_user_uuid: @key,
          source_time_entry_id: @key, source_time_entry_version: 1, original_work_date: period.start_date,
          regular_hours: 1, overtime_hours: 0, reconciliation_note: "Detached rehearsal")
        # Accounting receipts require immutable payment proof. Exercise a real
        # open receipt if one exists (which also fails the drain check).
        @receipt = TimeTrackingCorrectionReceipt.joins(:time_tracking_correction_disposition)
          .where(time_tracking_correction_dispositions: { time_tracking_source_id: @source.id }, delivered_at: nil).first
        @before = jobs.values.map(&:attributes)
      end

      def jobs
        {
          AirePayrollCalendarSourceRefreshJob => @source, AirePayrollCalendarDeliveryJob => @publication,
          AirePayrollEventVerificationJob => @event, AirePayrollStatusSyncJob => @ack,
          AirePayrollEntryStatusSyncJob => @entry, AireManualAllocationSyncJob => @allocation,
          AireHistoryOperationJob => @operation, TimeTrackingCorrectionReceiptJob => @receipt
        }.compact
      end

      # The two real system jobs sweep all tenants. Narrow every outbox to
      # this probe, even on a database with RLS bypass enabled.
      def dispatch
        AirePayrollCalendarPublication.where(id: @publication.id).scoping do
          AirePayrollEvent.where(id: @event.id).scoping { AirePayrollCalendarDispatchJob.perform_now }
        end
        AirePayrollAcknowledgement.where(id: @ack.id).scoping do
          AirePayrollEntryAcknowledgement.where(id: @entry.id).scoping do
            TimeTrackingCorrectionReceipt.where(id: @receipt&.id).scoping { AirePayrollAcknowledgementDispatchJob.perform_now }
          end
        end
      end

      def recorded_once?(record)
        disposition = record == @source ? "retired" : "pending_work_preserved"
        AuditLog.where(company_id: @company.id, record_type: record.class.name, record_id: record.id,
          action: Policy::JOB_ACTION).where("metadata @> ?::jsonb", { disposition: disposition }.to_json).count == 1
      end

      def unchanged?
        jobs.values.map { |row| row.reload.attributes } == @before
      end

      def payload(event_id)
        period = @delivered.payload.merge("external_pay_period_id" => @calendar.external_pay_period_id, "status" => "finalized")
        period["locked_at"] = period["cutoff_at"] if period["lock_mode"] == "manual"
        {
          "schema_version" => "1.0", "event_type" => AirePayrollEvent::EVENT_TYPE, "event_id" => event_id,
          "occurred_at" => Time.current.iso8601, "source" => "aire_services",
          "payroll_period" => period,
          "payroll_batch" => period.slice("start_date", "end_date", "cutoff_at").merge(
            "id" => event_id, "checksum" => @checksum, "schema_version" => "2.0", "summary" => {}, "issues" => {})
        }
      end
    end
  end
end
