# frozen_string_literal: true

require "bigdecimal"
require "date"
require "digest"
require "json"
require "securerandom"
require "time"

module Timekeeping
  module Cutover
    # Dark-gated Phase 4 slice p4.03 (#894) preflight and savepoint-isolated
    # rehearsal for switching a company from AIRE (`aire-services`) to native
    # Cornerstone Payroll phone & kiosk clocking at `native_effective_on`
    # (Pacific/Guam).
    #
    # - `evaluate` is strictly read-only.
    # - `rehearse_boundary!` refuses to run in production (outside a validated
    #   RehearsalDeployment), refuses when outbound email/Resend/connected
    #   payroll or a non-test queue/mailer adapter is active, exercises the
    #   genuine PhoneClock, Kiosk, AirePayrollEvents::Receiver, and (when
    #   deployed) Timekeeping::PeriodOwnershipFence services inside an explicit
    #   rolled-back savepoint, and asserts row-level MD5 persistence parity and
    #   zero unauthorized outbound deliveries after rollback.
    # - Fails closed on `p3.16` `TimekeepingPeriodOwnershipFence` absence or
    #   non-`native_active` states, and requires a real, digest-verified `p3.18`
    #   shadow report with `unexplained_diff == 0`.
    class BoundaryActivationPreflight
      BUSINESS_TIMEZONE = PayrollBusinessClock::TIME_ZONE
      PAYMENT_OWNERS = ActivationEvidencePacket::PAYMENT_OWNERS
      FENCE_STATES = ActivationEvidencePacket::FENCE_STATES
      LEGACY_OWNER = "legacy_last_payroll"
      NATIVE_OWNER = "native_payroll"
      OWNERSHIP_REFUSAL_CODE = "period_owned_by_native_timekeeping"
      RELEASE_SHA_PATTERN = ActivationEvidencePacket::RELEASE_SHA_PATTERN
      SHA256_PATTERN = ActivationEvidencePacket::SHA256_PATTERN
      ISO_DATE_PATTERN = ActivationEvidencePacket::ISO_DATE_PATTERN
      ISO_TIMESTAMP_PATTERN = /\A(\d{4}-\d{2}-\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|([+-])(\d{2}):(\d{2}))\z/
      CLOCK_MODES = ActivationEvidencePacket::CLOCK_MODES
      SHADOW_CLASSIFICATIONS = %w[exact_match explained_diff unexplained_diff].freeze
      TRUTHY = RehearsalDeployment::TRUTHY

      WATCHED_TABLES = [
        TimekeepingShift,
        TimekeepingPunch,
        TimekeepingClockAction,
        TimekeepingClockSubject,
        TimekeepingKioskDevice,
        TimekeepingKioskSession,
        TimekeepingKioskActionIntent,
        TimeTrackingSource,
        AirePayrollEvent,
        AirePayrollCalendarPeriod,
        AirePayrollCalendarPublication,
        PayPeriod,
        PayrollItem,
        NonEmployeeCheck,
        PayrollLateCorrectionDisposition,
        TimeTrackingLateHoursRun,
        CompanyModuleSwitch,
        AuditLog
      ].freeze

      class Error < StandardError
        attr_reader :code, :details

        def initialize(code, message, details: {})
          @code = code
          @details = details
          super(message)
        end
      end

      class InvalidInputError < Error; end
      class UnsafeEnvironmentError < Error; end
      class RehearsalPersistenceError < Error; end

      PreflightResult = Data.define(
        :company_id,
        :native_effective_on,
        :business_timezone,
        :payroll_release_sha,
        :external_release_sha,
        :shadow_report_sha256,
        :recorded_at_utc,
        :ready,
        :readiness_checks,
        :payment_owners,
        :payment_owner_summary
      ) do
        def ready?
          ready == true
        end

        def to_h
          {
            "company_id" => company_id,
            "native_effective_on" => native_effective_on.iso8601,
            "business_timezone" => business_timezone,
            "payroll_release_sha" => payroll_release_sha,
            "external_release_sha" => external_release_sha,
            "shadow_report_sha256" => shadow_report_sha256,
            "recorded_at_utc" => recorded_at_utc,
            "ready" => ready?,
            "readiness_checks" => readiness_checks,
            "payment_owners" => payment_owners,
            "payment_owner_summary" => payment_owner_summary
          }
        end
      end

      RehearsalResult = Data.define(
        :preflight,
        :rehearsal_proof,
        :evidence_packet,
        :rehearsal_passed,
        :accepted
      ) do
        def ready?
          preflight.ready?
        end

        def rehearsal_passed?
          rehearsal_passed == true
        end

        def accepted?
          accepted == true
        end

        def to_h
          evidence_packet
        end
      end

      attr_reader :company, :native_effective_on, :payroll_release_sha,
                  :external_release_sha, :shadow_report_sha256,
                  :shadow_report_summary, :now, :rehearsal_clock_at

      def initialize(
        company:,
        native_effective_on:,
        payroll_release_sha:,
        external_release_sha:,
        shadow_report_sha256:,
        shadow_report:,
        payment_owner_assignments: {},
        env: ENV,
        now: Time.current,
        rehearsal_clock_at: nil
      )
        @company = validate_company!(company)
        @native_effective_on = parse_effective_date!(native_effective_on)
        @payroll_release_sha = validate_release_sha!(payroll_release_sha, field: "payroll_release_sha")
        @external_release_sha = validate_release_sha!(external_release_sha, field: "external_release_sha")
        @shadow_report_sha256 = validate_sha256!(shadow_report_sha256, field: "shadow_report_sha256")
        @shadow_report_summary = validate_p318_shadow_report!(shadow_report)
        @payment_owner_assignments = normalize_owner_assignments!(payment_owner_assignments)
        @env = env
        @now = now.utc
        @rehearsal_clock_at = parse_rehearsal_clock_at!(rehearsal_clock_at)
      end

      # Strictly read-only preflight check. Never mutates database rows or
      # enqueues outbound jobs/mail.
      def evaluate
        TenantScope.with_company(company.id) do
          ActiveRecord::Base.uncached do
            pinning_check = evaluate_release_and_date_pinning
            boundary_check = evaluate_boundary_spanning_pay_periods
            shifts_check = evaluate_open_native_shifts
            clock_check = evaluate_phone_clock_and_kiosk_readiness
            fence_check = evaluate_period_ownership_fence
            ownership = evaluate_unique_payment_owners

            readiness_checks = {
              "release_and_date_pinning" => pinning_check,
              "no_boundary_spanning_pay_periods" => boundary_check,
              "no_open_native_shifts" => shifts_check,
              "phone_clock_and_kiosk_readiness" => clock_check,
              "period_ownership_fence_ready" => fence_check,
              "unique_payment_owners" => ownership.fetch(:check)
            }

            ready = readiness_checks.values.all? { |check| check["passed"] == true }

            PreflightResult.new(
              company_id: company.id,
              native_effective_on: native_effective_on,
              business_timezone: BUSINESS_TIMEZONE,
              payroll_release_sha: payroll_release_sha,
              external_release_sha: external_release_sha,
              shadow_report_sha256: shadow_report_sha256,
              recorded_at_utc: now.utc.iso8601,
              ready: ready,
              readiness_checks: readiness_checks,
              payment_owners: ownership.fetch(:assigned_entries),
              payment_owner_summary: ownership.fetch(:summary)
            )
          end
        end
      end

      # Runs preflight + savepoint-isolated rehearsal against genuine Payroll
      # services, rolls back unconditionally, asserts row-level persistence
      # parity and zero unauthorized outbound side effects, and emits a
      # sealed, tamper-checked zero-PII ActivationEvidencePacket.
      def rehearse_boundary!
        guard_rehearsal_environment!
        preflight = evaluate

        before_tx_depth = ActiveRecord::Base.connection.open_transactions
        before_snapshot = TenantScope.with_company(company.id) { capture_persistence_snapshot }
        before_mail_count = ActionMailer::Base.deliveries.size
        before_job_count = ActiveJob::Base.queue_adapter.enqueued_jobs.size

        rehearsal_scenarios = {}
        live_fence = TenantScope.with_company(company.id) { resolve_live_ownership_fence }
        fence_live_active = live_fence_native_active?(live_fence)
        fence_mode = fence_live_active && live_fence_service_available? ? "live_p3_16_fence" : "blocked_pending_p3_16_fence"

        rehearsal_source_id = nil
        rolled_back = false

        ActiveRecord::Base.transaction(requires_new: true) do
          rehearsal_scenarios["phone_and_kiosk_boundary_acceptance"] =
            TenantScope.with_company(company.id) { rehearse_phone_and_kiosk_boundary }

          rehearsal_scenarios["retired_external_path_refusal"] =
            TenantScope.with_company(company.id) { rehearse_retired_external_path(live_fence, fence_live_active: fence_live_active) }

          delayed_result, rehearsal_source_id = rehearse_delayed_external_events(live_fence, fence_live_active: fence_live_active)
          rehearsal_scenarios["delayed_external_event_recovery"] = delayed_result

          rehearsal_scenarios["duplicate_and_stale_request_fencing"] =
            TenantScope.with_company(company.id) { rehearse_duplicate_and_stale_requests(live_fence, fence_live_active: fence_live_active) }

          rehearsal_scenarios["pending_obligations_invariant"] =
            TenantScope.with_company(company.id) { rehearse_pending_obligations_invariant(preflight) }

          rolled_back = true
          raise ActiveRecord::Rollback
        end

        after_tx_depth = ActiveRecord::Base.connection.open_transactions
        transaction_depth_restored = after_tx_depth == before_tx_depth
        after_snapshot = TenantScope.with_company(company.id) { capture_persistence_snapshot }
        after_mail_count = ActionMailer::Base.deliveries.size

        # AirePayrollEvents::Receiver#reconcile_source_state queues a paused
        # ConnectedPayrollJob refresh on the in-memory TestAdapter; verify zero
        # other jobs (mail, webhooks, verification dispatch) were enqueued and
        # roll back that in-memory TestAdapter entry alongside the savepoint.
        enqueued_after = ActiveJob::Base.queue_adapter.enqueued_jobs
        added_jobs = enqueued_after[before_job_count..] || []
        allowed_refresh_jobs, unauthorized_jobs = added_jobs.partition do |entry|
          job_class_name = (entry[:job] || entry["job_class"]).to_s
          job_args = entry.key?(:args) ? entry[:args] : entry["arguments"]
          rehearsal_source_id &&
            job_class_name == "AirePayrollCalendarSourceRefreshJob" &&
            job_args == [ rehearsal_source_id ]
        end
        if unauthorized_jobs.empty? && allowed_refresh_jobs.any?
          enqueued_after.slice!(before_job_count, added_jobs.size)
        end

        persistence_diffs = diff_persistence_snapshots(before_snapshot, after_snapshot)
        mail_delta = after_mail_count - before_mail_count
        job_delta = unauthorized_jobs.size

        zero_side_effects_passed = rolled_back && transaction_depth_restored &&
          persistence_diffs.empty? && mail_delta.zero? && job_delta.zero?

        rehearsal_scenarios["zero_persisted_side_effects"] = {
          "passed" => zero_side_effects_passed,
          "status" => zero_side_effects_passed ? "passed" : "failed",
          "code" => zero_side_effects_passed ? "ok" : "persisted_side_effects_detected",
          "watched_table_count" => WATCHED_TABLES.size,
          "table_diff_count" => persistence_diffs.size,
          "table_diffs" => persistence_diffs,
          "outbound_mail_delta" => mail_delta,
          "enqueued_job_delta" => job_delta,
          "transaction_depth_restored" => transaction_depth_restored
        }

        unless zero_side_effects_passed
          raise RehearsalPersistenceError.new(
            "rehearsal_not_isolated",
            "Savepoint rehearsal detected persisted database or unauthorized outbound side effects.",
            details: {
              table_diffs: persistence_diffs,
              outbound_mail_delta: mail_delta,
              enqueued_job_delta: job_delta,
              transaction_depth_restored: transaction_depth_restored
            }
          )
        end

        rehearsal_passed = rehearsal_scenarios.values.all? { |item| item["passed"] == true && item["status"] == "passed" }
        rehearsal_proof = {
          "passed" => rehearsal_passed,
          "savepoint_rolled_back" => rolled_back,
          "fence_mode" => fence_mode,
          "clock_mode" => rehearsal_clock_at ? "simulated_boundary_clock" : "live_wall_clock",
          "scenarios" => rehearsal_scenarios
        }
        rehearsal_proof["simulated_clock_at_utc"] = rehearsal_clock_at.utc.iso8601 if rehearsal_clock_at

        accepted = preflight.ready? && rehearsal_passed && fence_mode == "live_p3_16_fence"
        evidence_packet = ActivationEvidencePacket.build(
          company_id: company.id,
          payroll_release_sha: payroll_release_sha,
          external_release_sha: external_release_sha,
          native_effective_on: native_effective_on,
          shadow_report_sha256: shadow_report_sha256,
          readiness_checks: preflight.readiness_checks,
          rehearsal_proof: rehearsal_proof,
          payment_owners: preflight.payment_owners,
          live_activation_ready: accepted,
          recorded_at_utc: now,
          business_timezone: BUSINESS_TIMEZONE
        )

        ActivationEvidencePacket.verify!(evidence_packet)

        RehearsalResult.new(
          preflight: preflight,
          rehearsal_proof: rehearsal_proof,
          evidence_packet: evidence_packet,
          rehearsal_passed: rehearsal_passed,
          accepted: accepted
        )
      end

      private

      def guard_rehearsal_environment!
        if Rails.env.production?
          unless isolated_rehearsal_deployment?
            raise UnsafeEnvironmentError.new(
              "production_rehearsal_refused",
              "Boundary rehearsal is refused in production outside a validated isolated RehearsalDeployment."
            )
          end
        end

        if TRUTHY.include?(@env["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"].to_s.strip.downcase)
          raise UnsafeEnvironmentError.new(
            "outbound_email_enabled",
            "Turn PORTAL_EMAIL_NOTIFICATIONS_ENABLED off before running boundary rehearsal."
          )
        end

        if @env["RESEND_API_KEY"].to_s.strip.present?
          raise UnsafeEnvironmentError.new(
            "resend_api_key_present",
            "Unset RESEND_API_KEY before running boundary rehearsal."
          )
        end

        if ConnectedPayrollMode.enabled?(env: @env, environment: Rails.env) || ConnectedPayrollMode.enabled?
          raise UnsafeEnvironmentError.new(
            "connected_payroll_mode_enabled",
            "Set CONNECTED_PAYROLL_MODE=paused before running boundary rehearsal."
          )
        end

        unless defined?(ActionMailer::Base) && ActionMailer::Base.delivery_method == :test &&
            ActionMailer::Base.deliveries.respond_to?(:size)
          raise UnsafeEnvironmentError.new(
            "unsupported_mailer_delivery_method",
            "Boundary rehearsal requires ActionMailer::Base.delivery_method == :test."
          )
        end

        adapter = ActiveJob::Base.queue_adapter
        unless adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter) &&
            !adapter.perform_enqueued_jobs &&
            !adapter.perform_enqueued_at_jobs
          raise UnsafeEnvironmentError.new(
            "unsupported_queue_adapter",
            "Boundary rehearsal requires ActiveJob::QueueAdapters::TestAdapter with perform_enqueued_jobs and perform_enqueued_at_jobs disabled."
          )
        end
      end

      def isolated_rehearsal_deployment?
        return false unless RehearsalDeployment.rehearsal?(@env)

        RehearsalDeployment.validate!(env: @env)
        configs = RehearsalDeployment.rails_database_configs + [ RehearsalDeployment.connected_database_config ]
        RehearsalDeployment.database_failure(@env, configs).nil?
      rescue RehearsalDeployment::ConfigurationError
        false
      end

      def validate_company!(value)
        unless value.is_a?(Company) && value.persisted?
          raise InvalidInputError.new("company_invalid", "A persisted Company record is required.")
        end

        value
      end

      def parse_effective_date!(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        text = value.is_a?(String) ? value.strip : ""
        unless text.match?(ISO_DATE_PATTERN)
          raise InvalidInputError.new("native_effective_on_invalid", "native_effective_on must be an ISO YYYY-MM-DD Guam date.")
        end

        Date.iso8601(text)
      rescue Date::Error
        raise InvalidInputError.new("native_effective_on_invalid", "native_effective_on must be a valid calendar date.")
      end

      def parse_rehearsal_clock_at!(value)
        return nil if value.nil?

        parsed = if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
          value.utc
        elsif value.is_a?(String)
          text = value.strip
          match = text.match(ISO_TIMESTAMP_PATTERN)
          unless match
            raise InvalidInputError.new(
              "rehearsal_clock_at_invalid",
              "rehearsal_clock_at must be an ISO-8601 timestamp with UTC (Z) or numeric offset (e.g. 2027-01-01T00:05:00+10:00)."
            )
          end

          date_str, hour_str, minute_str, second_str, _frac, zone_str, _sign, offset_hour_str, offset_minute_str = match.captures
          Date.iso8601(date_str)
          validate_clock_components!(
            hour: hour_str.to_i,
            minute: minute_str.to_i,
            second: second_str.to_i,
            offset_hour: zone_str == "Z" ? 0 : offset_hour_str.to_i,
            offset_minute: zone_str == "Z" ? 0 : offset_minute_str.to_i
          )
          Time.iso8601(text).utc
        else
          raise InvalidInputError.new(
            "rehearsal_clock_at_invalid",
            "rehearsal_clock_at must be an ISO-8601 timestamp with UTC (Z) or numeric offset."
          )
        end

        # Normalize to exact whole-second UTC so the evaluated rehearsal instant
        # (expires_at, locked_until, punches, events) matches simulated_clock_at_utc
        # with zero sub-second discrepancy.
        normalized = parsed.utc.change(usec: 0)

        if PayrollBusinessClock.date_for(normalized) < native_effective_on
          raise InvalidInputError.new(
            "rehearsal_clock_at_before_effective_date",
            "rehearsal_clock_at must be on or after native_effective_on (#{native_effective_on.iso8601}) in #{BUSINESS_TIMEZONE}."
          )
        end

        normalized
      rescue ArgumentError, Date::Error
        raise InvalidInputError.new(
          "rehearsal_clock_at_invalid",
          "rehearsal_clock_at must be a valid ISO-8601 timestamp."
        )
      end

      def validate_clock_components!(hour:, minute:, second:, offset_hour:, offset_minute:)
        valid = (0..23).cover?(hour) &&
          (0..59).cover?(minute) &&
          (0..59).cover?(second) &&
          (0..23).cover?(offset_hour) &&
          (0..59).cover?(offset_minute)
        return if valid

        raise InvalidInputError.new(
          "rehearsal_clock_at_invalid",
          "rehearsal_clock_at contains out-of-range time or timezone offset components."
        )
      end

      def rehearsal_time
        rehearsal_clock_at || now
      end

      def validate_release_sha!(value, field:)
        text = value.is_a?(String) ? value.strip : ""
        unless text.match?(RELEASE_SHA_PATTERN)
          raise InvalidInputError.new("#{field}_invalid", "#{field} must be a 40-character lowercase hex commit SHA.")
        end

        text
      end

      def validate_sha256!(value, field:)
        text = value.is_a?(String) ? value.strip : ""
        unless text.match?(SHA256_PATTERN)
          raise InvalidInputError.new("#{field}_invalid", "#{field} must be a 64-character lowercase hex SHA-256 digest.")
        end

        text
      end

      # Validates the actual p3.18 AireShadowComparator::Report payload
      # (PR #1298): recomputes its canonical SHA-256, verifies company_id,
      # version, period end < native_effective_on, counts.unexplained_diff == 0,
      # zero unexplained comparison rows, and optional passed == true.
      def validate_p318_shadow_report!(raw_report)
        if raw_report.nil?
          raise InvalidInputError.new("shadow_report_required", "A p3.18 shadow comparator report payload is required.")
        end

        report = if raw_report.is_a?(String)
          begin
            JSON.parse(raw_report)
          rescue JSON::ParserError
            raise InvalidInputError.new("shadow_report_invalid", "shadow_report JSON could not be parsed.")
          end
        elsif raw_report.is_a?(Hash)
          JSON.parse(JSON.generate(raw_report))
        else
          raise InvalidInputError.new("shadow_report_invalid", "shadow_report must be a Hash or JSON string.")
        end

        unless report.is_a?(Hash)
          raise InvalidInputError.new("shadow_report_invalid", "shadow_report must be a JSON object.")
        end

        unless report["version"] == 1
          raise InvalidInputError.new("shadow_report_version_invalid", "shadow_report version must be 1.")
        end

        unless report["company_id"] == company.id
          raise InvalidInputError.new("shadow_report_company_mismatch", "shadow_report company_id does not match target company.")
        end

        pay_period_id = report["pay_period_id"]
        unless pay_period_id.is_a?(Integer) && pay_period_id.positive?
          raise InvalidInputError.new("shadow_report_pay_period_invalid", "shadow_report pay_period_id must be a positive integer.")
        end

        start_date = parse_report_date!(report["start_date"], "shadow_report.start_date")
        end_date = parse_report_date!(report["end_date"], "shadow_report.end_date")
        if end_date < start_date || end_date >= native_effective_on
          raise InvalidInputError.new(
            "shadow_report_period_invalid",
            "shadow_report period must be a valid range ending before native_effective_on."
          )
        end

        declared_sha = report["report_sha256"]
        unless declared_sha.is_a?(String) && declared_sha.match?(SHA256_PATTERN) &&
            ActiveSupport::SecurityUtils.secure_compare(declared_sha, @shadow_report_sha256)
          raise InvalidInputError.new(
            "shadow_report_sha256_mismatch",
            "shadow_report report_sha256 does not match pinned shadow_report_sha256."
          )
        end

        computed_sha = TimeTracking::CanonicalPayload.checksum(report.except("report_sha256"))
        unless ActiveSupport::SecurityUtils.secure_compare(computed_sha, @shadow_report_sha256)
          raise InvalidInputError.new(
            "shadow_report_digest_mismatch",
            "Recomputed canonical SHA-256 of shadow_report does not match shadow_report_sha256."
          )
        end

        counts = report["counts"]
        unless counts.is_a?(Hash) &&
            SHADOW_CLASSIFICATIONS.all? { |k| counts[k].is_a?(Integer) && counts[k] >= 0 }
          raise InvalidInputError.new("shadow_report_counts_invalid", "shadow_report counts must include exact_match, explained_diff, and unexplained_diff integers.")
        end

        comparisons = report["comparisons"]
        unless comparisons.is_a?(Array)
          raise InvalidInputError.new("shadow_report_comparisons_invalid", "shadow_report comparisons must be an array.")
        end

        tallies = SHADOW_CLASSIFICATIONS.index_with(0)
        comparisons.each do |row|
          unless row.is_a?(Hash) && SHADOW_CLASSIFICATIONS.include?(row["classification"])
            raise InvalidInputError.new(
              "shadow_report_comparisons_invalid",
              "Every shadow_report comparison row must be an object with a valid classification."
            )
          end
          tallies[row["classification"]] += 1
        end

        unless SHADOW_CLASSIFICATIONS.all? { |k| counts[k] == tallies[k] }
          raise InvalidInputError.new(
            "shadow_report_counts_mismatch",
            "shadow_report counts do not match comparison row tallies."
          )
        end

        unless tallies["unexplained_diff"].zero?
          raise InvalidInputError.new(
            "shadow_unexplained_diff_nonzero",
            "p3.18 shadow report must have counts.unexplained_diff == 0."
          )
        end

        if report.key?("passed") && report["passed"] != true
          raise InvalidInputError.new("shadow_report_not_passed", "shadow_report.passed must be true.")
        end

        {
          "pay_period_id" => pay_period_id,
          "exact_match" => tallies["exact_match"],
          "explained_diff" => tallies["explained_diff"],
          "unexplained_diff" => tallies["unexplained_diff"]
        }
      end

      def parse_report_date!(value, field)
        unless value.is_a?(String) && value.match?(ISO_DATE_PATTERN)
          raise InvalidInputError.new("shadow_report_date_invalid", "#{field} must be YYYY-MM-DD.")
        end

        Date.iso8601(value)
      rescue Date::Error
        raise InvalidInputError.new("shadow_report_date_invalid", "#{field} must be a valid calendar date.")
      end

      def normalize_owner_assignments!(assignments)
        return {} if assignments.nil?

        unless assignments.is_a?(Hash)
          raise InvalidInputError.new("payment_owner_assignments_invalid", "payment_owner_assignments must be a Hash.")
        end

        assignments.each_with_object({}) do |(key, value), map|
          map[key.to_s.strip] = value.to_s.strip
        end
      end

      def evaluate_release_and_date_pinning
        company_operational = company.active? && company.operating? && !company.practice_copy?
        {
          "passed" => company_operational,
          "code" => company_operational ? "ok" : "company_not_active_or_operating",
          "company_active" => company.active?,
          "company_operating" => company.operating?,
          "company_practice_copy" => company.practice_copy?,
          "payroll_release_sha" => payroll_release_sha,
          "external_release_sha" => external_release_sha,
          "native_effective_on" => native_effective_on.iso8601,
          "business_timezone" => BUSINESS_TIMEZONE,
          "shadow_report_sha256" => shadow_report_sha256,
          "shadow_report_pay_period_id" => shadow_report_summary.fetch("pay_period_id"),
          "shadow_exact_match_count" => shadow_report_summary.fetch("exact_match"),
          "shadow_explained_diff_count" => shadow_report_summary.fetch("explained_diff"),
          "shadow_unexplained_diff_count" => shadow_report_summary.fetch("unexplained_diff")
        }
      end

      def evaluate_boundary_spanning_pay_periods
        spanning_ids = active_payable_periods_scope
          .where("start_date < ? AND end_date >= ?", native_effective_on, native_effective_on)
          .order(:start_date, :id)
          .pluck(:id)

        passed = spanning_ids.empty?
        {
          "passed" => passed,
          "code" => passed ? "ok" : "boundary_spanning_pay_periods_present",
          "spanning_pay_period_count" => spanning_ids.size,
          "spanning_pay_period_ids" => spanning_ids
        }
      end

      def evaluate_open_native_shifts
        open_shift_ids = TimekeepingShift.active
          .where(company_id: company.id)
          .order(:clocked_in_at, :id)
          .pluck(:id)

        passed = open_shift_ids.empty?
        {
          "passed" => passed,
          "code" => passed ? "ok" : "open_native_shifts_blocking_switch",
          "open_shift_count" => open_shift_ids.size,
          "open_shift_ids" => open_shift_ids
        }
      end

      def evaluate_phone_clock_and_kiosk_readiness
        phone_clock_allowed = ModuleSwitch.key_allowed_for_company?(company, Timekeeping::PhoneClock::SWITCH_KEY)
        # The effective activation only: a real company's pre-GA or out-of-rehearsal row is inert (ModuleSwitch.inert_activation?).
        open_switch_id = ModuleSwitch.open_activation_id(company, Timekeeping::PhoneClock::SWITCH_KEY)
        switch_effective_open = phone_clock_allowed && open_switch_id.present?
        portal_enabled = EmployeeAccountLink.portal_enabled_for?(
          company,
          retire_windows: false,
          on: PayrollBusinessClock.date_for(now)
        )
        active_sites = TimekeepingSite.active.where(company_id: company.id).order(:id).pluck(:id)

        usable_devices = if switch_effective_open
          TimekeepingKioskDevice.paired
            .where(company_id: company.id, module_switch_id: open_switch_id, site_id: active_sites)
            .where("expires_at > ?", now)
            .order(:id)
            .pluck(:id)
        else
          []
        end

        phone_worker_ids = eligible_phone_links(at: now).map(&:employee_id).uniq
        kiosk_worker_ids = eligible_kiosk_credentials(site_ids: active_sites, at: now).map(&:employee_id).uniq
        legacy_pin_worker_ids = usable_legacy_pins(site_ids: active_sites, at: now).map(&:employee_id).uniq - kiosk_worker_ids
        covering_lock = Timekeeping::PeriodLocks.covering_lock(
          company_id: company.id,
          from: native_effective_on,
          to: native_effective_on
        )
        boundary_date_unlocked = covering_lock.nil?

        kiosk_settings = Timekeeping::KioskSettings.for(company)
        cutoff_controls_open = ModuleSwitch.on?(company, Timekeeping::Cutoff::SWITCH_KEY)
        verified_snapshot_ids = ExternalWorkforceSnapshot.where(company_id: company.id, status: "verified")
          .order(:id)
          .pluck(:id)
        active_external_source_count = TimeTrackingSource.active.where(company_id: company.id).count

        blockers = []
        blockers << "phone_clock_not_enabled_for_company" unless phone_clock_allowed
        blockers << "phone_clock_switch_off" unless open_switch_id
        blockers << "employee_portal_disabled" unless portal_enabled
        blockers << "no_eligible_phone_clock_workers" if phone_worker_ids.empty?
        blockers << "no_active_timekeeping_sites" if active_sites.empty?
        blockers << "no_usable_paired_kiosk_devices" if usable_devices.empty?
        blockers << "no_active_kiosk_workers" if kiosk_worker_ids.empty? && legacy_pin_worker_ids.empty?
        blockers << "boundary_date_locked" unless boundary_date_unlocked

        passed = blockers.empty?
        {
          "passed" => passed,
          "code" => passed ? "ok" : blockers.first,
          "blockers" => blockers,
          "phone_clock_allowed_for_company" => phone_clock_allowed,
          "phone_clock_switch_open" => switch_effective_open,
          "phone_clock_module_switch_id" => open_switch_id,
          "employee_portal_enabled" => portal_enabled,
          "eligible_phone_clock_worker_count" => phone_worker_ids.size,
          "active_site_count" => active_sites.size,
          "usable_kiosk_device_count" => usable_devices.size,
          "usable_kiosk_device_ids" => usable_devices,
          "active_kiosk_worker_count" => kiosk_worker_ids.size,
          "waiting_legacy_pin_worker_count" => legacy_pin_worker_ids.size,
          "kiosk_identification_mode" => kiosk_settings.identification_mode,
          "boundary_date_unlocked" => boundary_date_unlocked,
          "blocking_period_lock_id" => covering_lock&.id,
          "cutoff_controls_switch_open" => cutoff_controls_open,
          "verified_external_snapshot_ids" => verified_snapshot_ids,
          "active_external_source_count" => active_external_source_count
        }
      end

      # Strict p3.16 `TimekeepingPeriodOwnershipFence` contract check:
      # requires model + table present, fence row present for company, valid
      # `state` == "native_active", non-nil integer `activation_generation >= 1`
      # (never defaulting a missing generation), and matching `native_effective_on`.
      def evaluate_period_ownership_fence
        unless ownership_fence_model_available?
          return fence_check_result(
            passed: false,
            code: "period_ownership_fence_missing",
            installed: false
          )
        end

        fence = resolve_live_ownership_fence
        unless fence
          return fence_check_result(
            passed: false,
            code: "period_ownership_fence_not_configured",
            installed: true
          )
        end

        fence_id = fence.respond_to?(:id) && fence.id.is_a?(Integer) && fence.id.positive? ? fence.id : nil
        fence_state = extract_fence_state(fence)
        activation_generation = extract_activation_generation(fence)
        fence_date = extract_fence_effective_on(fence)

        unless fence_state
          return fence_check_result(
            passed: false,
            code: "period_ownership_fence_state_invalid",
            installed: true,
            fence_id: fence_id,
            generation: activation_generation,
            effective_on: fence_date
          )
        end

        if activation_generation.nil?
          return fence_check_result(
            passed: false,
            code: "period_ownership_fence_generation_missing",
            installed: true,
            fence_id: fence_id,
            state: fence_state,
            effective_on: fence_date
          )
        end

        if fence_date != native_effective_on
          return fence_check_result(
            passed: false,
            code: "period_ownership_fence_date_mismatch",
            installed: true,
            fence_id: fence_id,
            state: fence_state,
            generation: activation_generation,
            effective_on: fence_date
          )
        end

        case fence_state
        when "legacy_only"
          fence_check_result(
            passed: false,
            code: "period_ownership_fence_not_active",
            installed: true,
            fence_id: fence_id,
            state: fence_state,
            generation: activation_generation,
            effective_on: fence_date
          )
        when "activating_native"
          fence_check_result(
            passed: false,
            code: "period_ownership_fence_activation_incomplete",
            installed: true,
            fence_id: fence_id,
            state: fence_state,
            generation: activation_generation,
            effective_on: fence_date
          )
        when "rolling_back_to_legacy"
          fence_check_result(
            passed: false,
            code: "period_ownership_fence_rolling_back",
            installed: true,
            fence_id: fence_id,
            state: fence_state,
            generation: activation_generation,
            effective_on: fence_date
          )
        when "native_active"
          if activation_generation < 1
            fence_check_result(
              passed: false,
              code: "period_ownership_fence_generation_invalid",
              installed: true,
              fence_id: fence_id,
              state: fence_state,
              generation: activation_generation,
              effective_on: fence_date
            )
          else
            fence_check_result(
              passed: true,
              code: "ok",
              installed: true,
              fence_id: fence_id,
              state: fence_state,
              generation: activation_generation,
              effective_on: fence_date
            )
          end
        end
      end

      def fence_check_result(passed:, code:, installed:, fence_id: nil, state: nil, generation: nil, effective_on: nil)
        {
          "passed" => passed,
          "code" => code,
          "fence_installed" => installed,
          "fence_id" => fence_id,
          "fence_state" => state,
          "activation_generation" => generation,
          "fence_native_effective_on" => effective_on&.iso8601
        }
      end

      def ownership_fence_model_available?
        return false unless defined?(::TimekeepingPeriodOwnershipFence)

        klass = ::TimekeepingPeriodOwnershipFence
        if klass.is_a?(Class) && klass < ActiveRecord::Base
          klass.table_exists?
        else
          klass.respond_to?(:where) || klass.respond_to?(:active_for)
        end
      end

      def live_fence_service_available?
        defined?(::Timekeeping::PeriodOwnershipFence) &&
          ::Timekeeping::PeriodOwnershipFence.respond_to?(:require_external_writable!)
      end

      def live_fence_transitions_available?
        defined?(::Timekeeping::PeriodOwnershipFence::Transitions)
      end

      def resolve_live_ownership_fence
        return nil unless ownership_fence_model_available?

        if defined?(::Timekeeping::PeriodOwnershipFence) && ::Timekeeping::PeriodOwnershipFence.respond_to?(:fence_for)
          return ::Timekeeping::PeriodOwnershipFence.fence_for(company)
        end

        klass = ::TimekeepingPeriodOwnershipFence
        if klass.respond_to?(:where)
          klass.where(company_id: company.id).first
        elsif klass.respond_to?(:active_for)
          klass.active_for(company)
        end
      end

      def live_fence_native_active?(fence)
        return false unless fence

        extract_fence_state(fence) == "native_active" &&
          (gen = extract_activation_generation(fence)) && gen >= 1 &&
          extract_fence_effective_on(fence) == native_effective_on
      end

      def extract_fence_state(fence)
        return nil unless fence.respond_to?(:state)

        value = fence.state.to_s
        FENCE_STATES.include?(value) ? value : nil
      end

      def extract_activation_generation(fence)
        return nil unless fence.respond_to?(:activation_generation)

        value = fence.activation_generation
        value.is_a?(Integer) && value >= 0 ? value : nil
      end

      def extract_fence_effective_on(fence)
        return nil unless fence.respond_to?(:native_effective_on)

        raw = fence.native_effective_on
        return raw if raw.is_a?(Date) && !raw.is_a?(DateTime)
        return Date.iso8601(raw.to_s) if raw.present?

        nil
      rescue Date::Error
        nil
      end

      def evaluate_unique_payment_owners
        obligations = []
        obligations.concat(collect_pending_pay_period_obligations)
        obligations.concat(collect_pending_employee_check_obligations)
        obligations.concat(collect_pending_non_employee_check_obligations)
        obligations.concat(collect_pending_late_correction_obligations)
        obligations.concat(collect_unresolved_late_hours_run_obligations)

        obligations.sort_by! { |entry| entry.fetch("obligation_id").b }

        unowned = obligations.select { |entry| entry.fetch("paying_paths").empty? }
        doubly_owned = obligations.select { |entry| entry.fetch("paying_paths").size > 1 }
        uniquely_owned = obligations.select { |entry| entry.fetch("paying_paths").size == 1 }

        assigned_entries = uniquely_owned.map do |entry|
          paths = entry.fetch("paying_paths")
          item = {
            "obligation_id" => entry.fetch("obligation_id"),
            "obligation_type" => entry.fetch("obligation_type"),
            "record_id" => entry.fetch("record_id"),
            "owner" => paths.first.fetch("owner"),
            "paying_path_count" => paths.size,
            "paying_paths" => paths
          }
          item["pay_period_id"] = entry["pay_period_id"] if entry["pay_period_id"]
          item["amount"] = entry["amount"] if entry["amount"]
          item
        end

        legacy_count = assigned_entries.count { |item| item["owner"] == LEGACY_OWNER }
        native_count = assigned_entries.count { |item| item["owner"] == NATIVE_OWNER }
        passed = unowned.empty? && doubly_owned.empty?

        summary = {
          "total_obligations" => obligations.size,
          "uniquely_owned_count" => assigned_entries.size,
          "legacy_last_payroll_count" => legacy_count,
          "native_payroll_count" => native_count,
          "unowned_count" => unowned.size,
          "doubly_owned_count" => doubly_owned.size,
          "unowned_obligation_ids" => unowned.map { |entry| entry.fetch("obligation_id") },
          "doubly_owned_obligation_ids" => doubly_owned.map { |entry| entry.fetch("obligation_id") }
        }

        code = if passed
          "ok"
        elsif doubly_owned.any?
          "doubly_owned_obligations_present"
        else
          "unowned_obligations_present"
        end

        check = {
          "passed" => passed,
          "code" => code
        }.merge(summary)

        {
          check: check,
          assigned_entries: assigned_entries,
          summary: summary
        }
      end

      def collect_pending_pay_period_obligations
        periods = active_payable_periods_scope
          .where(status: %w[draft calculated approved])
          .includes(:aire_payroll_calendar_period, :native_time_pay_applications, :time_tracking_imports, :payroll_items)
          .order(:start_date, :id)

        periods.map do |period|
          obligation_id = "pay_period:#{period.id}"
          paths = paying_paths_for_pay_period(period, obligation_id: obligation_id)
          {
            "obligation_id" => obligation_id,
            "obligation_type" => "pay_period",
            "record_id" => period.id,
            "pay_period_id" => period.id,
            "paying_paths" => paths
          }
        end
      end

      # Includes unprinted, prepared, AND printed-but-undelivered paper checks
      # (every non-voided positive-net paper check where check_status != "delivered").
      def collect_pending_employee_check_obligations
        items = PayrollItem.joins(:pay_period)
          .includes(:pay_period, :employee, :check_events, :correction_payroll_items, :non_employee_check_supersession)
          .where(company_id: company.id, voided: false)
          .where(pay_periods: { company_id: company.id, parallel_run: false, voided_at: nil })
          .where.not(pay_periods: { status: "retired_history" })
          .where("payroll_items.net_pay > 0")
          .order(:id)

        items.filter_map do |item|
          next unless item.effective_payment_delivery_method == "paper_check"
          next if item.check_status == "delivered"

          obligation_id = "payroll_item_check:#{item.id}"
          paths = paying_paths_for_pay_period(item.pay_period, obligation_id: obligation_id)

          if item.timekeeping_source == "native_time" && item.pay_period.end_date < native_effective_on
            paths << build_paying_path(NATIVE_OWNER, "item_timekeeping_source", "payroll_item:#{item.id}")
          elsif item.timekeeping_source == "import" && item.pay_period.start_date >= native_effective_on
            paths << build_paying_path(LEGACY_OWNER, "item_timekeeping_source", "payroll_item:#{item.id}")
          end

          item.correction_payroll_items.each do |correction_item|
            next if correction_item.voided? || correction_item.pay_period&.voided_at.present?
            next unless correction_item.net_pay.to_d.positive?

            corr_owner = boundary_owner_for_period(correction_item.pay_period)
            next unless corr_owner

            paths << build_paying_path(corr_owner, "corrective_payroll_item", "payroll_item:#{correction_item.id}")
          end

          paths = finalize_paying_paths(paths, obligation_id: obligation_id)

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "payroll_item_check",
            "record_id" => item.id,
            "pay_period_id" => item.pay_period_id,
            "amount" => item.net_pay.to_d.round(2).to_s("F"),
            "paying_paths" => paths
          }
        end
      end

      # Includes pending, unprinted, prepared, AND printed-but-unpaid checks
      # (`NonEmployeeCheck.active` where `paid_at: nil`).
      def collect_pending_non_employee_check_obligations
        checks = NonEmployeeCheck.active
          .where(company_id: company.id, paid_at: nil)
          .includes(:pay_period)
          .order(:id)

        checks.map do |check|
          obligation_id = "non_employee_check:#{check.id}"
          paths = if check.pay_period
            paying_paths_for_pay_period(check.pay_period, obligation_id: obligation_id)
          else
            finalize_paying_paths([], obligation_id: obligation_id)
          end

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "non_employee_check",
            "record_id" => check.id,
            "pay_period_id" => check.pay_period_id,
            "amount" => check.amount.to_d.round(2).to_s("F"),
            "paying_paths" => paths
          }
        end
      end

      # Never deduplicates distinct target pay periods under the same owner
      # label: two active target pay periods for one disposition produce
      # `paying_path_count == 2` and fail closed even if both are on the same
      # side of `native_effective_on`.
      def collect_pending_late_correction_obligations
        dispositions = PayrollLateCorrectionDisposition.where(company_id: company.id)
          .includes(:pay_period, :target_pay_period, deliveries: :target_pay_period)
          .order(:id)

        dispositions.filter_map do |disposition|
          next if disposition.delivered?

          obligation_id = "late_correction_disposition:#{disposition.id}"
          paths = []

          candidate_targets = []
          candidate_targets << disposition.target_pay_period if disposition.target_pay_period
          disposition.deliveries.each do |delivery|
            candidate_targets << delivery.target_pay_period if delivery.target_pay_period
          end

          active_targets = candidate_targets.uniq(&:id).reject { |pp| pp.voided_at.present? || pp.parallel_run? }
          active_targets.each do |target|
            boundary_owners_for_range(target.start_date, target.end_date).each do |owner|
              paths << build_paying_path(owner, "target_pay_period", "pay_period:#{target.id}")
            end
          end

          paths = finalize_paying_paths(paths, obligation_id: obligation_id)
          primary_target = disposition.effective_target_pay_period

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "late_correction_disposition",
            "record_id" => disposition.id,
            "pay_period_id" => primary_target&.id || disposition.pay_period_id,
            "paying_paths" => paths
          }
        end
      end

      def collect_unresolved_late_hours_run_obligations
        runs = TimeTrackingLateHoursRun.where(company_id: company.id)
          .includes(:origin_pay_period, :adjustment_pay_period)
          .order(:id)

        runs.filter_map do |run|
          next unless run.unresolved?

          obligation_id = "late_hours_run:#{run.id}"
          paths = paying_paths_for_pay_period(run.adjustment_pay_period, obligation_id: obligation_id)
          {
            "obligation_id" => obligation_id,
            "obligation_type" => "late_hours_run",
            "record_id" => run.id,
            "pay_period_id" => run.adjustment_pay_period_id,
            "paying_paths" => paths
          }
        end
      end

      def paying_paths_for_pay_period(period, obligation_id:)
        paths = boundary_owners_for_range(period.start_date, period.end_date).map do |owner|
          build_paying_path(owner, "pay_period_boundary", "pay_period:#{period.id}")
        end

        has_native_evidence = period.primary_hours_source == "native_time" ||
          period.native_time_pay_applications.any? ||
          period.payroll_items.any? { |item| !item.voided? && item.timekeeping_source == "native_time" }
        has_external_evidence = period.aire_payroll_calendar_period.present? ||
          period.time_tracking_imports.any? ||
          period.payroll_items.any? { |item| !item.voided? && item.timekeeping_source == "import" }

        if has_native_evidence && period.end_date < native_effective_on
          paths << build_paying_path(NATIVE_OWNER, "conflicting_native_source", "pay_period:#{period.id}")
        end
        if has_external_evidence && period.start_date >= native_effective_on
          paths << build_paying_path(LEGACY_OWNER, "conflicting_external_source", "pay_period:#{period.id}")
        end

        finalize_paying_paths(paths, obligation_id: obligation_id)
      end

      def finalize_paying_paths(paths, obligation_id:)
        result = paths.uniq { |entry| [ entry["owner"], entry["path_kind"], entry["path_id"] ] }

        if @payment_owner_assignments.key?(obligation_id)
          declared = @payment_owner_assignments[obligation_id]
          return [] unless PAYMENT_OWNERS.include?(declared)

          if result.empty?
            result << build_paying_path(declared, "explicit_owner_assignment", obligation_id)
          elsif result.any? { |entry| entry["owner"] != declared }
            result << build_paying_path(declared, "conflicting_explicit_assignment", obligation_id)
          end
        end

        result.sort_by { |entry| [ entry["owner"].b, entry["path_kind"].b, entry["path_id"].b ] }
      end

      def build_paying_path(owner, path_kind, path_id)
        {
          "owner" => owner,
          "path_kind" => path_kind,
          "path_id" => path_id
        }
      end

      def boundary_owner_for_period(period)
        return nil unless period&.start_date && period&.end_date

        owners = boundary_owners_for_range(period.start_date, period.end_date)
        owners.size == 1 ? owners.first : nil
      end

      def boundary_owners_for_range(start_date, end_date)
        return [] unless start_date && end_date

        if end_date < native_effective_on
          [ LEGACY_OWNER ]
        elsif start_date >= native_effective_on
          [ NATIVE_OWNER ]
        else
          [ LEGACY_OWNER, NATIVE_OWNER ]
        end
      end

      def active_payable_periods_scope
        PayPeriod.where(company_id: company.id, parallel_run: false, voided_at: nil)
          .where.not(status: "retired_history")
      end

      def eligible_phone_links(at: now)
        cutoff_date = [ native_effective_on, PayrollBusinessClock.date_for(at) ].max
        EmployeeAccountLink.where(company_id: company.id, status: "active")
          .includes(:employee, :user)
          .order(:id)
          .select do |link|
            emp = link.employee
            usr = link.user
            next false unless emp && usr
            next false unless Timekeeping::PhoneClock.can_clock?(
              link: link,
              user: usr,
              company: company,
              employee: emp,
              check_switch: false,
              retire_windows: false,
              now: at
            )
            next false if emp.termination_date.present? && emp.termination_date <= cutoff_date

            true
          end
      end

      def eligible_kiosk_credentials(site_ids:, at: now)
        return [] if site_ids.empty?

        assigned_employee_ids = TimekeepingWorkerAssignment.active
          .where(company_id: company.id)
          .joins(:assignment_sites)
          .where(timekeeping_worker_assignment_sites: { site_id: site_ids })
          .distinct
          .pluck(:employee_id)

        return [] if assigned_employee_ids.empty?

        cutoff_date = [ native_effective_on, PayrollBusinessClock.date_for(at) ].max
        TimekeepingKioskWorkerCredential.active
          .where(company_id: company.id, employee_id: assigned_employee_ids)
          .includes(:employee, :clock_subject)
          .order(:id)
          .select do |cred|
            emp = cred.employee
            emp&.active? && !cred.locked?(at) && (emp.termination_date.nil? || emp.termination_date > cutoff_date)
          end
      end

      # Workers whose old time clock PIN will sign them in on the first Payroll
      # day: the tablet asks for a PIN alone (an old PIN has no worker code), the
      # lookup key is set, the PIN hasn't expired by then, no Payroll worker
      # shares it, and it still belongs to the same worker.
      def usable_legacy_pins(site_ids:, at: now)
        return [] if site_ids.empty? || !Timekeeping::KioskSettings.for(company).pin_only?

        first_use_at = [ at, PayrollBusinessClock.zone.local(native_effective_on.year, native_effective_on.month, native_effective_on.day) ].max
        cutoff_date = PayrollBusinessClock.date_for(first_use_at)
        assigned = TimekeepingWorkerAssignment.active.where(company_id: company.id).joins(:assignment_sites)
          .where(timekeeping_worker_assignment_sites: { site_id: site_ids }).select(:employee_id)
        Timekeeping::KioskLegacyPins.usable_scope(company.id, now: first_use_at)
          .where(employee_id: assigned)
          .where.not(employee_id: Timekeeping::KioskLegacyPins.conflict_employee_ids(company.id, now: at))
          .includes(:employee).order(:id)
          .select { |row| (row.employee.termination_date.nil? || row.employee.termination_date > cutoff_date) && Timekeeping::KioskLegacyPins.mapping_current?(row) }
      end

      # Who the kiosk rehearsal punches as: a worker with a Payroll PIN, or one
      # who will still sign in with an old one. Nobody here knows an old PIN, so
      # that worker gets the credential their first sign-in will make
      # (Kiosk#move_legacy_pin!) with a throwaway PIN. Only ever called inside
      # the rehearsal's savepoint, which rolls it back.
      def kiosk_rehearsal_worker(site_ids:, at:)
        credential = eligible_kiosk_credentials(site_ids: site_ids, at: at).first
        return credential if credential

        usable_legacy_pins(site_ids: site_ids, at: at).each do |row|
          subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: row.employee_id)
          next unless subject
          # One sign-in per worker: a locked one can't be rehearsed with.
          next if TimekeepingKioskWorkerCredential.exists?(company_id: company.id, employee_id: row.employee_id)

          return TimekeepingKioskWorkerCredential.create!(
            company: company, employee: row.employee, clock_subject: subject, worker_code: "R#{SecureRandom.hex(4).upcase}",
            pin_verifier: Timekeeping::KioskPinVerifier.hash_pin(format("%08d", SecureRandom.random_number(10**8))),
            legacy_pin_carried_over: true, status: "active", configured_by_user: row.imported_by_user, configured_at: at
          )
        end
        nil
      end

      # Exercises the GENUINE Timekeeping::PhoneClock and Timekeeping::Kiosk
      # services inside the rolled-back savepoint. Never fabricates 201 rows
      # or bypasses ModuleSwitch eligibility.
      def rehearse_phone_and_kiosk_boundary
        unless ModuleSwitch.key_allowed_for_company?(company, Timekeeping::PhoneClock::SWITCH_KEY)
          return failed_scenario("phone_clock_not_enabled_for_company")
        end

        open_switch_id = ModuleSwitch.open_activation_id(company, Timekeeping::PhoneClock::SWITCH_KEY)
        return failed_scenario("phone_clock_switch_off") unless open_switch_id

        open_switch = CompanyModuleSwitch.find(open_switch_id)

        current_rehearsal_time = rehearsal_clock_at || Time.current
        current_work_date = PayrollBusinessClock.date_for(current_rehearsal_time)

        unless EmployeeAccountLink.portal_enabled_for?(company, retire_windows: false, on: current_work_date)
          return failed_scenario("employee_portal_disabled")
        end

        if current_work_date < native_effective_on
          return failed_scenario("boundary_date_not_yet_reached")
        end

        if Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: current_work_date, to: current_work_date)
          return failed_scenario("boundary_date_locked")
        end

        phone_link = eligible_phone_links(at: current_rehearsal_time).first
        return failed_scenario("no_eligible_phone_clock_workers") unless phone_link

        active_site_ids = TimekeepingSite.active.where(company_id: company.id).order(:id).pluck(:id)
        kiosk_device = TimekeepingKioskDevice.paired
          .where(company_id: company.id, module_switch_id: open_switch_id, site_id: active_site_ids)
          .where("expires_at > ?", current_rehearsal_time)
          .order(:id)
          .first
        return failed_scenario("no_usable_paired_kiosk_devices") unless kiosk_device

        kiosk_cred = kiosk_rehearsal_worker(site_ids: [ kiosk_device.site_id ], at: current_rehearsal_time)
        return failed_scenario("no_active_kiosk_workers_for_device_site") unless kiosk_cred

        phone_outcome = exercise_real_phone_clock!(phone_link, at: current_rehearsal_time)
        return failed_scenario("phone_clock_rehearsal_failed") unless phone_outcome["passed"]

        kiosk_outcome = exercise_real_kiosk!(
          open_switch: open_switch,
          device: kiosk_device,
          credential: kiosk_cred,
          at: current_rehearsal_time
        )

        passed = phone_outcome["passed"] == true && kiosk_outcome["passed"] == true
        {
          "passed" => passed,
          "status" => passed ? "passed" : "failed",
          "code" => passed ? "ok" : "boundary_punch_rehearsal_failed",
          "work_date" => current_work_date.iso8601,
          "phone" => phone_outcome,
          "kiosk" => kiosk_outcome
        }
      rescue Timekeeping::PhoneClock::Error, Timekeeping::Kiosk::Error, ModuleSwitch::Off => error
        raw_code = error.respond_to?(:code) ? error.code.to_s : nil
        code = ActivationEvidencePacket::PHONE_KIOSK_SCENARIO_CODES.include?(raw_code) ? raw_code : "clock_service_refused"
        failed_scenario(code)
      end

      def exercise_real_phone_clock!(link, at:)
        service = Timekeeping::PhoneClock.new(
          context: link,
          actor: link.user,
          link: link,
          now: rehearsal_clock_at
        )
        action_key = "p403-phone-#{company.id}-#{SecureRandom.hex(6)}"

        first = service.clock_in!(action_key: action_key)
        replay = service.clock_in!(action_key: action_key)

        conflict_status = 0
        ActiveRecord::Base.transaction(requires_new: true) do
          service.clock_out!(action_key: action_key)
        rescue Timekeeping::PhoneClock::ConflictError => error
          conflict_status = Rack::Utils.status_code(error.status)
          raise ActiveRecord::Rollback
        end

        # Close the shift cleanly so the same worker can also exercise kiosk.
        service.clock_out!(action_key: "#{action_key}-out")

        recorded_work_date = TimekeepingPunch.where(company_id: company.id, client_action_key: action_key).pick(:work_date)
        passed = first.status_code == 201 && !first.replayed &&
          ActivationEvidencePacket::SUCCESSFUL_REPLAY_STATUSES.include?(replay.status_code) &&
          replay.replayed == true && conflict_status == 409 &&
          recorded_work_date.present? && recorded_work_date >= native_effective_on

        {
          "passed" => passed,
          "status_code" => first.status_code,
          "capture_channel" => "phone",
          "employee_id" => link.employee_id,
          "work_date" => (recorded_work_date || PayrollBusinessClock.date_for(at)).iso8601,
          "duplicate_replay_status" => replay.status_code,
          "duplicate_replayed" => replay.replayed == true,
          "conflicting_payload_status" => conflict_status
        }
      end

      def exercise_real_kiosk!(open_switch:, device:, credential:, at:)
        raw_device_token = "p403-rehearsal-dev-#{SecureRandom.hex(24)}"
        raw_session_token = "p403-rehearsal-ses-#{SecureRandom.hex(24)}"
        action_key = "p403-kiosk-#{company.id}-#{SecureRandom.hex(6)}"

        # Bind savepoint-local raw tokens onto the existing paired device so
        # Timekeeping::Kiosk#clock_in! runs its full production lock & auth path.
        device.update_columns(
          device_token_digest: Timekeeping::KioskPinVerifier.digest_token(raw_device_token),
          updated_at: at
        )
        TimekeepingKioskSession.where(company_id: company.id, kiosk_device_id: device.id, status: "active")
          .update_all(status: "ended", session_token_digest: nil, ended_at: at, ended_reason: "rehearsal_swap")

        TimekeepingKioskSession.create!(
          company: company,
          kiosk_device: device,
          site_id: device.site_id,
          clock_subject: credential.clock_subject,
          employee_id: credential.employee_id,
          module_switch: open_switch,
          status: "active",
          session_token_digest: Timekeeping::KioskPinVerifier.digest_token(raw_session_token),
          started_at: at - 5.seconds,
          expires_at: at + 2.minutes
        )

        kiosk = Timekeeping::Kiosk.new(now: rehearsal_clock_at)
        first = kiosk.clock_in!(
          company_id: company.id,
          device_id: device.id,
          device_token: raw_device_token,
          session_token: raw_session_token,
          action_key: action_key
        )
        replay = kiosk.clock_in!(
          company_id: company.id,
          device_id: device.id,
          device_token: raw_device_token,
          session_token: raw_session_token,
          action_key: action_key
        )

        conflict_status = 0
        ActiveRecord::Base.transaction(requires_new: true) do
          kiosk.clock_out!(
            company_id: company.id,
            device_id: device.id,
            device_token: raw_device_token,
            session_token: raw_session_token,
            action_key: action_key
          )
        rescue Timekeeping::Kiosk::ConflictError => error
          conflict_status = Rack::Utils.status_code(error.status)
          raise ActiveRecord::Rollback
        end

        recorded_work_date = TimekeepingPunch.where(company_id: company.id, client_action_key: action_key).pick(:work_date)
        passed = first.status_code == 201 && !first.replayed &&
          ActivationEvidencePacket::SUCCESSFUL_REPLAY_STATUSES.include?(replay.status_code) &&
          replay.replayed == true && conflict_status == 409 &&
          recorded_work_date.present? && recorded_work_date >= native_effective_on

        {
          "passed" => passed,
          "status_code" => first.status_code,
          "capture_channel" => "kiosk",
          "kiosk_device_id" => device.id,
          "site_id" => device.site_id,
          "employee_id" => credential.employee_id,
          "work_date" => (recorded_work_date || PayrollBusinessClock.date_for(at)).iso8601,
          "duplicate_replay_status" => replay.status_code,
          "duplicate_replayed" => replay.replayed == true,
          "conflicting_payload_status" => conflict_status
        }
      end

      # Exercises genuine p3.16 Timekeeping::PeriodOwnershipFence.require_external_writable!
      # Fails closed as blocked_pending_p3_16_fence when p3.16 is absent or not active.
      def rehearse_retired_external_path(live_fence, fence_live_active:)
        unless fence_live_active && live_fence_service_available?
          return blocked_pending_fence_scenario
        end

        before_events = company_aire_payroll_events_scope.count
        before_imports = TimeTrackingImport.where(company_id: company.id).count

        native_period = PayPeriod.new(
          company_id: company.id,
          start_date: native_effective_on,
          end_date: native_effective_on + 14.days,
          pay_date: native_effective_on + 24.days
        )
        spanning_period = PayPeriod.new(
          company_id: company.id,
          start_date: native_effective_on - 1.day,
          end_date: native_effective_on,
          pay_date: native_effective_on + 10.days
        )
        legacy_period = PayPeriod.new(
          company_id: company.id,
          start_date: native_effective_on - 15.days,
          end_date: native_effective_on - 1.day,
          pay_date: native_effective_on + 9.days
        )

        native_refused, native_status = assert_external_period_refused(native_period)
        spanning_refused, spanning_status = assert_external_period_refused(spanning_period)
        legacy_allowed = external_period_allowed?(legacy_period)
        zero_writes = company_aire_payroll_events_scope.count == before_events &&
          TimeTrackingImport.where(company_id: company.id).count == before_imports

        passed = native_refused && spanning_refused && legacy_allowed && zero_writes
        {
          "passed" => passed,
          "status" => passed ? "passed" : "failed",
          "code" => passed ? "ok" : "retired_external_path_not_fenced",
          "expected_refusal_code" => OWNERSHIP_REFUSAL_CODE,
          "new_period_write_refused" => native_refused,
          "new_period_write_status" => native_status,
          "spanning_write_refused" => spanning_refused,
          "spanning_write_status" => spanning_status,
          "legacy_period_allowed" => legacy_allowed,
          "zero_external_writes" => zero_writes
        }
      end

      def assert_external_period_refused(pay_period)
        ::Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: pay_period)
        [ false, 200 ]
      rescue ::Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative => error
        status = Rack::Utils.status_code(error.status)
        [ error.code == OWNERSHIP_REFUSAL_CODE && status == 409, status ]
      end

      def external_period_allowed?(pay_period)
        ::Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: pay_period)
        true
      rescue ::Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative
        false
      end

      # Exercises genuine p3.16 fence refusal for >= native_effective_on AND
      # genuine AirePayrollEvents::Receiver#call for delayed < native_effective_on
      # events (create -> duplicate idempotent replay -> conflicting payload 409).
      def rehearse_delayed_external_events(live_fence, fence_live_active:)
        native_start = native_effective_on
        native_end = native_effective_on + 14.days
        legacy_end = native_effective_on - 1.day
        legacy_start = legacy_end - 14.days

        native_outcome = TenantScope.with_company(company.id) do
          if fence_live_active && live_fence_service_available?
            before_event_count = company_aire_payroll_events_scope.count
            before_item_count = PayrollItem.where(company_id: company.id).count
            native_period = PayPeriod.new(
              company_id: company.id,
              start_date: native_start,
              end_date: native_end,
              pay_date: native_end + 10.days
            )
            refused, status_code = assert_external_period_refused(native_period)
            zero_mutation = company_aire_payroll_events_scope.count == before_event_count &&
              PayrollItem.where(company_id: company.id).count == before_item_count
            ok = refused && zero_mutation
            {
              "passed" => ok,
              "status" => ok ? "passed" : "failed",
              "start_date" => native_start.iso8601,
              "end_date" => native_end.iso8601,
              "rejected_fail_closed" => refused,
              "status_code" => status_code,
              "refusal_code" => refused ? OWNERSHIP_REFUSAL_CODE : "not_refused",
              "zero_payroll_mutation" => zero_mutation
            }
          else
            {
              "passed" => false,
              "status" => "blocked_pending_p3_16_fence",
              "start_date" => native_start.iso8601,
              "end_date" => native_end.iso8601,
              "rejected_fail_closed" => false,
              "status_code" => 0,
              "refusal_code" => "blocked_pending_p3_16_fence",
              "zero_payroll_mutation" => true
            }
          end
        end

        legacy_outcome, source_id = rehearse_real_aire_receiver_legacy_event(
          legacy_start: legacy_start,
          legacy_end: legacy_end
        )

        passed = native_outcome["passed"] == true && legacy_outcome["passed"] == true
        status = if passed
          "passed"
        elsif native_outcome["status"] == "blocked_pending_p3_16_fence"
          "blocked_pending_p3_16_fence"
        elsif legacy_outcome["status"] == "blocked_no_active_aire_source"
          "blocked_no_active_aire_source"
        else
          "failed"
        end

        result = {
          "passed" => passed,
          "status" => status,
          "code" => passed ? "ok" : status,
          "native_period_delayed_event" => native_outcome,
          "legacy_period_delayed_event" => legacy_outcome
        }
        [ result, source_id ]
      end

      def rehearse_real_aire_receiver_legacy_event(legacy_start:, legacy_end:)
        source = TenantScope.with_company(company.id) do
          next nil if company.demo?

          TimeTrackingSource.active.find_by(company_id: company.id, source_type: "aire_services")
        end

        unless source && source.supports?(:payroll_calendar_v2) && source.supports?(:finalized_batch_v2) && source.shared_secret.present?
          return [
            {
              "passed" => false,
              "status" => "blocked_no_active_aire_source",
              "code" => "no_active_aire_source",
              "receiver_exercised" => false
            },
            nil
          ]
        end

        pay_date = legacy_end + 10.days
        cutoff_at = PayrollBusinessClock.zone.local(legacy_end.year, legacy_end.month, legacy_end.day, 17, 0).iso8601
        event_id = deterministic_uuid("p403-delayed-legacy-#{company.id}-#{legacy_start.iso8601}")
        batch_id = "p403-rehearsal-batch-#{company.id}-#{legacy_start.iso8601}"
        batch_checksum = Digest::SHA256.hexdigest("p403-legacy-batch:#{company.id}:#{legacy_start.iso8601}:#{legacy_end.iso8601}")

        calendar_period, publication = TenantScope.with_company(company.id) do
          pay_period = PayPeriod.create!(
            company: company,
            start_date: legacy_start,
            end_date: legacy_end,
            pay_date: pay_date,
            status: "draft"
          )
          cal = AirePayrollCalendarPeriod.create!(
            company: company,
            time_tracking_source: source,
            pay_period: pay_period,
            external_pay_period_id: deterministic_uuid("p403-cal-#{company.id}-#{legacy_start.iso8601}")
          )
          pub_payload = {
            "schema_version" => "1.0",
            "start_date" => legacy_start.iso8601,
            "end_date" => legacy_end.iso8601,
            "pay_date" => pay_date.iso8601,
            "cutoff_at" => cutoff_at,
            "time_zone" => BUSINESS_TIMEZONE
          }
          pub = AirePayrollCalendarPublication.create!(
            aire_payroll_calendar_period: cal,
            schedule_version: 1,
            publication_id: deterministic_uuid("p403-pub-#{company.id}-#{legacy_start.iso8601}"),
            payload: pub_payload,
            payload_checksum: TimeTracking::CanonicalPayload.checksum(pub_payload),
            delivery_status: "delivered",
            delivered_at: rehearsal_time
          )
          [ cal, pub ]
        end

        event_payload = {
          "schema_version" => AirePayrollEvents::Receiver::SCHEMA_VERSION,
          "event_id" => event_id,
          "event_type" => AirePayrollEvent::EVENT_TYPE,
          "source" => source.connector.source_identifier,
          "occurred_at" => rehearsal_time.utc.iso8601,
          "payroll_period" => {
            "external_pay_period_id" => calendar_period.external_pay_period_id,
            "schedule_version" => publication.schedule_version,
            "publication_id" => publication.publication_id,
            "start_date" => legacy_start.iso8601,
            "end_date" => legacy_end.iso8601,
            "pay_date" => pay_date.iso8601,
            "cutoff_at" => cutoff_at,
            "status" => "finalized"
          },
          "payroll_batch" => {
            "id" => batch_id,
            "schema_version" => "2.0",
            "checksum" => batch_checksum,
            "start_date" => legacy_start.iso8601,
            "end_date" => legacy_end.iso8601,
            "cutoff_at" => cutoff_at,
            "summary" => { "employee_count" => 0, "total_hours" => "0.00" },
            "issues" => { "blocking_count" => 0 }
          }
        }

        # Run genuine AirePayrollEvents::Receiver outside TenantScope.with_company
        # so its internal TenantScope.as_system -> with_company handoff executes
        # cleanly inside the outer rolled-back savepoint.
        first = AirePayrollEvents::Receiver.new(
          payload: event_payload,
          shared_secret: source.shared_secret,
          idempotency_key: event_id,
          now: rehearsal_time
        ).call

        replay = AirePayrollEvents::Receiver.new(
          payload: event_payload.deep_dup,
          shared_secret: source.shared_secret,
          idempotency_key: event_id,
          now: rehearsal_time
        ).call

        mutated_payload = event_payload.deep_dup
        mutated_payload["payroll_batch"]["summary"]["total_hours"] = "12.50"
        conflict_status = 0
        ActiveRecord::Base.transaction(requires_new: true) do
          AirePayrollEvents::Receiver.new(
            payload: mutated_payload,
            shared_secret: source.shared_secret,
            idempotency_key: event_id,
            now: rehearsal_time
          ).call
        rescue AirePayrollEvents::Receiver::ConflictError
          conflict_status = 409
          raise ActiveRecord::Rollback
        end

        event_count = TenantScope.with_company(company.id) do
          company_aire_payroll_events_scope.where(event_id: event_id).count
        end

        idempotent_replay = !replay.created && replay.event.id == first.event.id && event_count == 1
        passed = first.created && idempotent_replay && conflict_status == 409

        [
          {
            "passed" => passed,
            "status" => passed ? "passed" : "failed",
            "code" => passed ? "ok" : "legacy_receiver_rehearsal_failed",
            "receiver_exercised" => true,
            "start_date" => legacy_start.iso8601,
            "end_date" => legacy_end.iso8601,
            "first_delivery_created" => first.created == true,
            "duplicate_delivery_replayed_idempotently" => idempotent_replay,
            "conflicting_replay_status" => conflict_status
          },
          source.id
        ]
      end

      # Exercises genuine p3.16 Timekeeping::PeriodOwnershipFence::Transitions
      # for duplicate request replay, conflicting request_id reuse (409), and
      # stale expected_generation (409 stale_fence_generation). Never fabricates
      # a private ledger when p3.16 is absent.
      def rehearse_duplicate_and_stale_requests(live_fence, fence_live_active:)
        unless fence_live_active && live_fence_transitions_available?
          return blocked_pending_fence_scenario
        end

        current_generation = extract_activation_generation(live_fence)
        stale_generation = current_generation - 1
        actor = eligible_transition_actor
        return failed_scenario("no_eligible_fence_transition_actor") unless actor

        transitions = ::Timekeeping::PeriodOwnershipFence::Transitions.new(
          company: company,
          authorize: ->(_locked_company) { actor },
          now: rehearsal_time
        )

        stale_status = 0
        stale_code = "not_refused"
        ActiveRecord::Base.transaction(requires_new: true) do
          transitions.begin_rollback(
            request_id: deterministic_uuid("p403-stale-#{company.id}-#{current_generation}"),
            expected_generation: stale_generation,
            reason: "Rehearsal stale generation fence verification"
          )
        rescue ::Timekeeping::PeriodOwnershipFence::Error => error
          stale_status = Rack::Utils.status_code(error.status)
          raw_stale_code = error.code.to_s
          stale_code = ActivationEvidencePacket::TRANSITION_CONFLICT_CODES.include?(raw_stale_code) ? raw_stale_code : "transition_not_allowed"
          raise ActiveRecord::Rollback
        end

        replay_request_id = deterministic_uuid("p403-replay-#{company.id}-#{current_generation}")
        duplicate_replayed = false
        conflict_status = 0
        conflict_code = "not_refused"

        ActiveRecord::Base.transaction(requires_new: true) do
          first = transitions.begin_rollback(
            request_id: replay_request_id,
            expected_generation: current_generation,
            reason: "Rehearsal duplicate request idempotency check"
          )
          second = transitions.begin_rollback(
            request_id: replay_request_id,
            expected_generation: current_generation,
            reason: "Rehearsal duplicate request idempotency check"
          )
          duplicate_replayed = !first.replayed && second.replayed == true

          begin
            transitions.complete_rollback(
              request_id: replay_request_id,
              expected_generation: current_generation,
              reason: "Rehearsal conflicting reuse of same request_id"
            )
          rescue ::Timekeeping::PeriodOwnershipFence::Error => error
            conflict_status = Rack::Utils.status_code(error.status)
            raw_conflict_code = error.code.to_s
            conflict_code = ActivationEvidencePacket::TRANSITION_CONFLICT_CODES.include?(raw_conflict_code) ? raw_conflict_code : "transition_not_allowed"
          end

          raise ActiveRecord::Rollback
        end

        passed = stale_status == 409 && stale_code == "stale_fence_generation" &&
          duplicate_replayed && conflict_status == 409 &&
          ActivationEvidencePacket::TRANSITION_CONFLICT_CODES.include?(conflict_code) &&
          conflict_code != "not_refused"

        {
          "passed" => passed,
          "status" => passed ? "passed" : "failed",
          "code" => passed ? "ok" : "duplicate_or_stale_request_fencing_failed",
          "activation_generation" => current_generation,
          "duplicate_replay_replayed" => duplicate_replayed,
          "conflicting_payload_status" => conflict_status,
          "conflicting_payload_code" => conflict_code,
          "stale_generation_status" => stale_status,
          "stale_generation_code" => stale_code
        }
      end

      def eligible_transition_actor
        User.where(organization_id: company.organization_id, role: %w[super_admin org_admin], active: true)
          .order(:id)
          .first
      end

      def rehearse_pending_obligations_invariant(preflight)
        rechecked = evaluate_unique_payment_owners
        check = rechecked.fetch(:check)
        summary = rechecked.fetch(:summary)

        rechecked_by_id = rechecked.fetch(:assigned_entries).index_by { |entry| entry.fetch("obligation_id") }
        preexisting_stable = preflight.payment_owners.all? do |entry|
          rechecked_entry = rechecked_by_id[entry.fetch("obligation_id")]
          rechecked_entry &&
            rechecked_entry.fetch("owner") == entry.fetch("owner") &&
            rechecked_entry.fetch("paying_path_count") == 1
        end

        passed = check["passed"] == true && preexisting_stable
        {
          "passed" => passed,
          "status" => passed ? "passed" : "failed",
          "code" => passed ? "ok" : "pending_obligations_ownership_violation",
          "uniquely_owned_count" => summary["uniquely_owned_count"],
          "unowned_count" => summary["unowned_count"],
          "doubly_owned_count" => summary["doubly_owned_count"],
          "preexisting_owners_preserved" => preexisting_stable
        }
      end

      # Row-level & update-sensitive persistence snapshot: captures exact
      # COUNT(*), MAX(id), and MD5 over every column of every row for the
      # company so inserts, deletes, OR in-place column updates are detected.
      def capture_persistence_snapshot
        connection = ActiveRecord::Base.connection
        WATCHED_TABLES.each_with_object({}) do |model_class, snapshot|
          table = model_class.table_name
          quoted_table = connection.quote_table_name(table)
          scope = company_scoped_relation(model_class)
          row = scope.pick(
            Arel.sql("COUNT(*)"),
            Arel.sql("COALESCE(MAX(#{quoted_table}.id), 0)"),
            Arel.sql("COALESCE(MD5(STRING_AGG(#{quoted_table}::text, '|' ORDER BY #{quoted_table}.id)), 'empty')")
          )
          count, max_id, digest = row || [ 0, 0, "empty" ]
          snapshot[table] = {
            "count" => count.to_i,
            "max_id" => max_id.to_i,
            "row_digest" => digest.to_s
          }
        end
      end

      def company_scoped_relation(model_class)
        if model_class == AirePayrollEvent
          company_aire_payroll_events_scope
        elsif model_class == AirePayrollCalendarPublication
          AirePayrollCalendarPublication.joins(:aire_payroll_calendar_period)
            .where(aire_payroll_calendar_periods: { company_id: company.id })
        elsif model_class.column_names.include?("company_id")
          model_class.where(company_id: company.id)
        else
          model_class.all
        end
      end

      def company_aire_payroll_events_scope
        AirePayrollEvent.joins(:time_tracking_source)
          .where(time_tracking_sources: { company_id: company.id })
      end

      def diff_persistence_snapshots(before_snapshot, after_snapshot)
        before_snapshot.each_with_object({}) do |(table, before_state), diffs|
          after_state = after_snapshot[table]
          next if before_state == after_state

          diffs[table] = { "before" => before_state, "after" => after_state }
        end
      end

      def deterministic_uuid(seed)
        hex = Digest::SHA256.hexdigest(seed)[0, 32]
        "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-a#{hex[17, 3]}-#{hex[20, 12]}"
      end

      def failed_scenario(code)
        {
          "passed" => false,
          "status" => "failed",
          "code" => code
        }
      end

      def blocked_pending_fence_scenario
        {
          "passed" => false,
          "status" => "blocked_pending_p3_16_fence",
          "code" => "blocked_pending_p3_16_fence"
        }
      end
    end
  end
end
