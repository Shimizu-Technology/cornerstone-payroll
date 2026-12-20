# frozen_string_literal: true

require "net/http"

module Timekeeping
  module Retirement
    class LegacyConnectionsVerifier
      Isolation = Cutover::LegacyContinuityGuard::Isolation
      CHECKS = %w[
        pending_work_and_acknowledgements scheduled_jobs_detached_safety
        late_inbound_and_queued_message_disposition historical_operations_without_legacy_service rollback_isolation
      ].freeze

      # Count even a swallowed attempt. Block AIRE before DNS, and Net::HTTP
      # before opening a connection or writing to an already-open connection.
      module ClientFence
        private

        def request_json(...)
          LegacyConnectionsVerifier.block_http!
          super
        end
      end

      module HttpFence
        def start(...)
          LegacyConnectionsVerifier.block_http!
          super
        end

        def request(...)
          LegacyConnectionsVerifier.block_http!
          super
        end
      end

      def self.block_http!
        counters = Thread.current[Isolation::THREAD_KEY]
        return unless counters&.key?(:http)

        counters[:http] += 1
        raise Isolation::OutboundAttempt, "Detached rehearsal forbids HTTP"
      end

      def self.containment_problem
        return "isolated_environment_required" if ENV["DEPLOYMENT_ENV"] == "production"
        return "isolated_environment_required" if Rails.env.production? && ENV["DEPLOYMENT_ENV"] != "rehearsal"

        Isolation.containment_problem
      end

      def initialize(company:)
        @company = company
      end

      def verify
        @checks = {}
        problem = self.class.containment_problem
        return report(problem) if problem

        Isolation.silence_sql do
          counts = inspect_only { PendingWork.counts(@company) }
          check("pending_work_and_acknowledgements", counts.values.all?(&:zero?), counts)
          return report("active_connection") if inspect_only { sources.active.exists? }
          return report("no_detached_source") unless inspect_only { sources.where(source_type: "aire_services").exists? }

          rehearse
        end
        report("missing_evidence")
      rescue StandardError
        # Never serialize exceptions, input, job arguments or provider messages.
        check("rollback_isolation", false, "reason" => "verification_error")
        report("verification_error")
      end

      def self.digest(report)
        TimeTracking::CanonicalPayload.checksum(report.except("digest_sha256"))
      end

      private

      def inspect_only(&block)
        TenantScope.with_company(@company.id) { ActiveRecord::Base.while_preventing_writes(&block) }
      end

      def sources
        TimeTrackingSource.where(company_id: @company.id)
      end

      def rehearse
        Isolation.fence(TimeTracking::Client, ClientFence)
        Isolation.fence(Net::HTTP, HttpFence)
        before = fingerprint
        proof = nil
        # Materialize an outer transaction even for a standalone rake run,
        # so Isolation.run always has a real savepoint and a second rollback.
        ApplicationRecord.transaction(requires_new: true) do
          _, proof = Isolation.run(@company) do
            @outbound = Thread.current.fetch(Isolation::THREAD_KEY)
            @outbound[:http] = 0
            history
            exercise_jobs
          end
          raise ActiveRecord::Rollback
        end
        proof["connector_rows_unchanged"] = before == fingerprint
        proof["clean"] &&= proof["connector_rows_unchanged"]
        check("rollback_isolation", proof.fetch("clean"), proof)
      end

      # The shared isolation proof checks counts and highest IDs. Also detect
      # in-place edits to the connector rows, without exporting their contents.
      def fingerprint
        inspect_only do
          scopes = PendingWork::INVENTORY.values.map { |model| PendingWork.for_sources(model, sources) }
          scopes += [ sources, TimeTrackingImport.where(company_id: @company.id), AirePayrollCalendarPeriod.where(company_id: @company.id) ]
          scopes.map do |scope|
            scope.order(:id).pluck(Arel.sql("md5(#{scope.table_name}::text)"))
          end
        end
      end

      def history
        key = "historical_operations_without_legacy_service"
        inspect_only do
          snapshot = ExternalWorkforceSnapshot.where(company_id: @company.id, source_system: "aire").order(:id).last
          return skipped(key, "verified_snapshot_required") unless snapshot&.status == "verified" && snapshot.expected_record_count.positive?

          result = ExternalWorkforceHistory::SnapshotVerifier.new.check(snapshot)
          check(key, result.fetch(:verified) && @outbound.values.all?(&:zero?), "records_checked" => result.fetch(:record_total))
        end
      rescue StandardError
        check(key, false, "reason" => "archive_unreadable")
      end

      def exercise_jobs
        scheduled = "scheduled_jobs_detached_safety"
        late = "late_inbound_and_queued_message_disposition"
        unless ConnectedPayrollMode.enabled?
          return [ scheduled, late ].each { |key| skipped(key, "connected_payroll_paused") }
        end

        probe = TenantScope.with_company(@company.id) { DetachedConnectionProbe.prepare(@company) }
        return unless probe

        before = @outbound.dup
        check(scheduled, probe.scheduled_safe? && @outbound == before, "jobs_exercised" => probe.jobs_exercised)
        before = @outbound.dup
        check(late, probe.late_safe? && @outbound == before)
      rescue StandardError
        check(@checks.key?(scheduled) ? late : scheduled, false, "reason" => "probe_error")
      end

      def check(key, passed, detail = {})
        @checks[key] = { "key" => key, "status" => passed ? "pass" : "fail", "detail" => detail }
      end

      def skipped(key, reason)
        @checks[key] = { "key" => key, "status" => "not_run", "detail" => { "reason" => reason } }
      end

      def report(reason)
        CHECKS.each { |key| skipped(key, reason) unless @checks.key?(key) }
        checks = @checks.values_at(*CHECKS)
        body = {
          "contract" => "timekeeping_retirement.legacy_connections.v1", "checks" => checks,
          "incomplete" => checks.any? { |row| row["status"] == "not_run" },
          "passed" => checks.all? { |row| row["status"] == "pass" }
        }
        TimeTracking::CanonicalPayload.canonicalize(body.merge("digest_sha256" => self.class.digest(body)))
      end
    end
  end
end
