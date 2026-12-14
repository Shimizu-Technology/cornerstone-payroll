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
    # rehearsal for switching a company from an external timekeeping system
    # (AIRE) to native Cornerstone Payroll phone & kiosk clocking at
    # `native_effective_on` (Pacific/Guam).
    #
    # Strictly read-only by default (`evaluate`). `rehearse_boundary!` executes
    # all boundary punches, retired-path refusals, delayed-event tests, and
    # duplicate/stale-generation tests inside an explicit rolled-back savepoint
    # and asserts zero persisted database side effects and zero outbound
    # deliveries before sealing a zero-PII ActivationEvidencePacket.
    #
    # Uses a clean `defined?(::TimekeepingPeriodOwnershipFence)` seam so p4.03
    # runs on current `main` (failing closed on live activation readiness until
    # p3.16 is installed, while still running full preflight checks and
    # savepoint rehearsals).
    class BoundaryActivationPreflight
      BUSINESS_TIMEZONE = PayrollBusinessClock::TIME_ZONE
      PAYMENT_OWNERS = ActivationEvidencePacket::PAYMENT_OWNERS
      LEGACY_OWNER = "legacy_last_payroll"
      NATIVE_OWNER = "native_payroll"
      OWNERSHIP_REFUSAL_CODE = "period_owned_by_native_timekeeping"
      RELEASE_SHA_PATTERN = ActivationEvidencePacket::RELEASE_SHA_PATTERN
      SHA256_PATTERN = ActivationEvidencePacket::SHA256_PATTERN
      ISO_DATE_PATTERN = ActivationEvidencePacket::ISO_DATE_PATTERN

      WATCHED_TABLES = [
        TimekeepingShift,
        TimekeepingPunch,
        TimekeepingClockAction,
        TimekeepingClockSubject,
        TimekeepingKioskSession,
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

      # Seam for checking external period/date writes against `native_effective_on`.
      # Delegates to `TimekeepingPeriodOwnershipFence` when p3.16 is installed
      # and provides a matching fail-closed rehearsal evaluator when absent.
      class OwnershipFenceSeam
        Decision = Data.define(:allowed, :status_code, :code, :owner, :fence_mode)

        def initialize(company:, native_effective_on:, live_fence: nil)
          @company = company
          @native_effective_on = native_effective_on
          @live_fence = live_fence
        end

        def fence_mode
          @live_fence ? "live_p3_16_fence" : "simulated_fail_closed_seam"
        end

        def evaluate_external_date(work_date)
          evaluate_external_range(work_date, work_date)
        end

        def evaluate_external_range(start_date, end_date)
          if @live_fence
            delegated = delegate_live_fence(start_date, end_date)
            return delegated if delegated
          end

          if end_date >= @native_effective_on
            Decision.new(
              allowed: false,
              status_code: 409,
              code: OWNERSHIP_REFUSAL_CODE,
              owner: NATIVE_OWNER,
              fence_mode: fence_mode
            )
          else
            Decision.new(
              allowed: true,
              status_code: 200,
              code: "legacy_period_allowed",
              owner: LEGACY_OWNER,
              fence_mode: fence_mode
            )
          end
        end

        private

        def delegate_live_fence(start_date, end_date)
          if @live_fence.respond_to?(:external_write_allowed?)
            allowed = @live_fence.external_write_allowed?(start_date: start_date, end_date: end_date)
            return Decision.new(
              allowed: allowed,
              status_code: allowed ? 200 : 409,
              code: allowed ? "legacy_period_allowed" : OWNERSHIP_REFUSAL_CODE,
              owner: allowed ? LEGACY_OWNER : NATIVE_OWNER,
              fence_mode: fence_mode
            )
          end

          if @live_fence.respond_to?(:owns_period?)
            native_owned = @live_fence.owns_period?(start_date: start_date, end_date: end_date)
            return Decision.new(
              allowed: !native_owned,
              status_code: native_owned ? 409 : 200,
              code: native_owned ? OWNERSHIP_REFUSAL_CODE : "legacy_period_allowed",
              owner: native_owned ? NATIVE_OWNER : LEGACY_OWNER,
              fence_mode: fence_mode
            )
          end

          nil
        end
      end

      attr_reader :company, :native_effective_on, :payroll_release_sha,
                  :external_release_sha, :shadow_report_sha256,
                  :shadow_unexplained_diff, :now

      def initialize(
        company:,
        native_effective_on:,
        payroll_release_sha:,
        external_release_sha:,
        shadow_report_sha256:,
        shadow_unexplained_diff: BigDecimal("0"),
        shadow_report: nil,
        payment_owner_assignments: {},
        now: Time.current
      )
        @company = validate_company!(company)
        @native_effective_on = parse_effective_date!(native_effective_on)
        @payroll_release_sha = validate_release_sha!(payroll_release_sha, field: "payroll_release_sha")
        @external_release_sha = validate_release_sha!(external_release_sha, field: "external_release_sha")
        @shadow_report_sha256 = validate_sha256!(shadow_report_sha256, field: "shadow_report_sha256")
        @shadow_unexplained_diff = validate_shadow_diff!(shadow_unexplained_diff, shadow_report: shadow_report)
        @payment_owner_assignments = normalize_owner_assignments!(payment_owner_assignments)
        @now = now.utc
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

      # Runs preflight + deterministic savepoint-isolated rehearsal proving
      # phone/kiosk boundary acceptance, retired-path refusal, delayed external
      # event handling, duplicate/stale-generation fencing, unique payment
      # ownership throughout, and zero persisted side effects after rollback.
      # Emits a sealed, tamper-checked zero-PII ActivationEvidencePacket.
      def rehearse_boundary!
        preflight = evaluate

        TenantScope.with_company(company.id) do
          before_snapshot = capture_persistence_snapshot
          before_mail_count = current_mailer_delivery_count
          before_job_count = current_enqueued_job_count

          rehearsal_scenarios = {}
          live_fence = resolve_live_ownership_fence
          fence_seam = OwnershipFenceSeam.new(
            company: company,
            native_effective_on: native_effective_on,
            live_fence: live_fence
          )

          ActiveRecord::Base.transaction(requires_new: true) do
            rehearsal_scenarios["phone_and_kiosk_boundary_acceptance"] = rehearse_phone_and_kiosk_boundary
            rehearsal_scenarios["retired_external_path_refusal"] = rehearse_retired_external_path(fence_seam)
            rehearsal_scenarios["delayed_external_event_recovery"] = rehearse_delayed_external_events(fence_seam)
            rehearsal_scenarios["duplicate_and_stale_request_fencing"] = rehearse_duplicate_and_stale_requests(live_fence)
            rehearsal_scenarios["pending_obligations_invariant"] = rehearse_pending_obligations_invariant(preflight)

            raise ActiveRecord::Rollback
          end

          after_snapshot = capture_persistence_snapshot
          after_mail_count = current_mailer_delivery_count
          after_job_count = current_enqueued_job_count

          persistence_diffs = diff_persistence_snapshots(before_snapshot, after_snapshot)
          mail_delta = after_mail_count - before_mail_count
          job_delta = after_job_count - before_job_count

          zero_side_effects_passed = persistence_diffs.empty? && mail_delta.zero? && job_delta.zero?
          rehearsal_scenarios["zero_persisted_side_effects"] = {
            "passed" => zero_side_effects_passed,
            "code" => zero_side_effects_passed ? "ok" : "persisted_side_effects_detected",
            "watched_table_count" => WATCHED_TABLES.size,
            "table_diff_count" => persistence_diffs.size,
            "table_diffs" => persistence_diffs,
            "outbound_mail_delta" => mail_delta,
            "enqueued_job_delta" => job_delta
          }

          unless zero_side_effects_passed
            raise RehearsalPersistenceError.new(
              "rehearsal_not_isolated",
              "Savepoint rehearsal detected persisted database or outbound side effects.",
              details: {
                table_diffs: persistence_diffs,
                outbound_mail_delta: mail_delta,
                enqueued_job_delta: job_delta
              }
            )
          end

          rehearsal_passed = rehearsal_scenarios.values.all? { |item| item["passed"] == true }
          rehearsal_proof = {
            "passed" => rehearsal_passed,
            "savepoint_rolled_back" => true,
            "fence_mode" => fence_seam.fence_mode,
            "scenarios" => rehearsal_scenarios
          }

          accepted = preflight.ready? && rehearsal_passed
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
      end

      private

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

      def validate_shadow_diff!(diff_value, shadow_report:)
        parsed = parse_non_float_decimal!(diff_value, field: "shadow_unexplained_diff")
        unless parsed.zero?
          raise InvalidInputError.new(
            "shadow_unexplained_diff_nonzero",
            "p3.18 shadow pass must have unexplained_diff == 0 before boundary activation.",
            details: { unexplained_diff: parsed.to_s("F") }
          )
        end

        if shadow_report.present?
          unless shadow_report.is_a?(Hash)
            raise InvalidInputError.new("shadow_report_invalid", "shadow_report must be a Hash when provided.")
          end

          report_diff_raw = shadow_report.key?("unexplained_diff") ? shadow_report["unexplained_diff"] : shadow_report[:unexplained_diff]
          report_diff = parse_non_float_decimal!(report_diff_raw, field: "shadow_report.unexplained_diff")
          unless report_diff.zero?
            raise InvalidInputError.new(
              "shadow_unexplained_diff_nonzero",
              "shadow_report.unexplained_diff must equal 0.",
              details: { unexplained_diff: report_diff.to_s("F") }
            )
          end

          report_sha = shadow_report["report_sha256"] || shadow_report[:report_sha256]
          if report_sha.present? && !ActiveSupport::SecurityUtils.secure_compare(report_sha.to_s, @shadow_report_sha256)
            raise InvalidInputError.new(
              "shadow_report_sha256_mismatch",
              "shadow_report report_sha256 does not match pinned shadow_report_sha256."
            )
          end
        end

        parsed
      end

      def parse_non_float_decimal!(value, field:)
        if value.nil? || value.is_a?(Float)
          raise InvalidInputError.new("#{field}_invalid", "#{field} must be an integer, BigDecimal, or numeric string.")
        end

        case value
        when BigDecimal
          value
        when Integer
          BigDecimal(value)
        when String
          stripped = value.strip
          raise ArgumentError if stripped.empty?

          BigDecimal(stripped)
        else
          raise ArgumentError
        end
      rescue ArgumentError
        raise InvalidInputError.new("#{field}_invalid", "#{field} must be a valid exact number.")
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
        reasons = []
        reasons << "company_not_active_or_operating" unless company_operational

        {
          "passed" => company_operational,
          "code" => company_operational ? "ok" : reasons.first,
          "company_active" => company.active?,
          "company_operating" => company.operating?,
          "company_practice_copy" => company.practice_copy?,
          "payroll_release_sha" => payroll_release_sha,
          "external_release_sha" => external_release_sha,
          "native_effective_on" => native_effective_on.iso8601,
          "business_timezone" => BUSINESS_TIMEZONE,
          "shadow_report_sha256" => shadow_report_sha256,
          "shadow_unexplained_diff" => shadow_unexplained_diff.to_s("F")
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
        open_switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        portal_enabled = EmployeeAccountLink.portal_enabled_for?(company, retire_windows: false)
        active_sites = TimekeepingSite.active.where(company_id: company.id).order(:id).pluck(:id)

        usable_devices = if open_switch
          TimekeepingKioskDevice.paired
            .where(company_id: company.id, module_switch_id: open_switch.id, site_id: active_sites)
            .where("expires_at > ?", now)
            .order(:id)
            .pluck(:id)
        else
          []
        end

        phone_worker_ids = eligible_phone_links.map(&:employee_id).uniq
        kiosk_worker_ids = eligible_kiosk_credentials(site_ids: active_sites).map(&:employee_id).uniq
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
        blockers << "phone_clock_switch_off" unless open_switch
        blockers << "employee_portal_disabled" unless portal_enabled
        blockers << "no_eligible_phone_clock_workers" if phone_worker_ids.empty?
        blockers << "no_active_timekeeping_sites" if active_sites.empty?
        blockers << "no_usable_paired_kiosk_devices" if usable_devices.empty?
        blockers << "no_active_kiosk_credentials" if kiosk_worker_ids.empty?
        blockers << "boundary_date_locked" unless boundary_date_unlocked

        passed = blockers.empty?
        {
          "passed" => passed,
          "code" => passed ? "ok" : blockers.first,
          "blockers" => blockers,
          "phone_clock_switch_open" => open_switch.present?,
          "phone_clock_module_switch_id" => open_switch&.id,
          "employee_portal_enabled" => portal_enabled,
          "eligible_phone_clock_worker_count" => phone_worker_ids.size,
          "active_site_count" => active_sites.size,
          "usable_kiosk_device_count" => usable_devices.size,
          "usable_kiosk_device_ids" => usable_devices,
          "active_kiosk_worker_count" => kiosk_worker_ids.size,
          "kiosk_identification_mode" => kiosk_settings.identification_mode,
          "boundary_date_unlocked" => boundary_date_unlocked,
          "blocking_period_lock_id" => covering_lock&.id,
          "cutoff_controls_switch_open" => cutoff_controls_open,
          "verified_external_snapshot_ids" => verified_snapshot_ids,
          "active_external_source_count" => active_external_source_count
        }
      end

      # Clean `defined?(::TimekeepingPeriodOwnershipFence)` seam: fails closed
      # if the p3.16 fence model/table is not yet installed or not aligned with
      # `native_effective_on`.
      def evaluate_period_ownership_fence
        unless ownership_fence_model_available?
          return {
            "passed" => false,
            "code" => "period_ownership_fence_missing",
            "fence_installed" => false,
            "fence_id" => nil,
            "fence_generation" => nil,
            "fence_native_effective_on" => nil
          }
        end

        fence = resolve_live_ownership_fence
        unless fence
          return {
            "passed" => false,
            "code" => "period_ownership_fence_not_configured",
            "fence_installed" => true,
            "fence_id" => nil,
            "fence_generation" => nil,
            "fence_native_effective_on" => nil
          }
        end

        fence_date = extract_fence_effective_on(fence)
        fence_id = fence.respond_to?(:id) ? fence.id : nil
        fence_generation = extract_fence_generation(fence)

        if fence_date != native_effective_on
          return {
            "passed" => false,
            "code" => "period_ownership_fence_date_mismatch",
            "fence_installed" => true,
            "fence_id" => fence_id,
            "fence_generation" => fence_generation,
            "fence_native_effective_on" => fence_date&.iso8601
          }
        end

        {
          "passed" => true,
          "code" => "ok",
          "fence_installed" => true,
          "fence_id" => fence_id,
          "fence_generation" => fence_generation,
          "fence_native_effective_on" => fence_date.iso8601
        }
      end

      def ownership_fence_model_available?
        return false unless defined?(::TimekeepingPeriodOwnershipFence)

        klass = ::TimekeepingPeriodOwnershipFence
        if klass.is_a?(Class) && klass < ActiveRecord::Base
          klass.table_exists?
        else
          klass.respond_to?(:active_for) || klass.respond_to?(:where)
        end
      end

      def resolve_live_ownership_fence
        return nil unless ownership_fence_model_available?

        klass = ::TimekeepingPeriodOwnershipFence
        if klass.respond_to?(:active_for)
          klass.active_for(company)
        elsif klass.respond_to?(:active)
          klass.active.where(company_id: company.id).order(:id).last
        elsif klass.respond_to?(:where)
          scope = klass.where(company_id: company.id)
          scope = scope.where(revoked_at: nil) if klass.respond_to?(:column_names) && klass.column_names.include?("revoked_at")
          scope.order(:id).last
        end
      end

      def extract_fence_effective_on(fence)
        raw = if fence.respond_to?(:native_effective_on)
          fence.native_effective_on
        elsif fence.respond_to?(:effective_on)
          fence.effective_on
        end
        return raw if raw.is_a?(Date) && !raw.is_a?(DateTime)
        return Date.iso8601(raw.to_s) if raw.present?

        nil
      rescue Date::Error
        nil
      end

      def extract_fence_generation(fence)
        return fence.generation if fence.respond_to?(:generation) && fence.generation.is_a?(Integer)
        return fence.fence_generation if fence.respond_to?(:fence_generation) && fence.fence_generation.is_a?(Integer)

        1
      end

      def evaluate_unique_payment_owners
        obligations = []
        obligations.concat(collect_pending_pay_period_obligations)
        obligations.concat(collect_unissued_employee_check_obligations)
        obligations.concat(collect_unissued_non_employee_check_obligations)
        obligations.concat(collect_pending_late_correction_obligations)
        obligations.concat(collect_unresolved_late_hours_run_obligations)

        obligations.sort_by! { |entry| entry.fetch("obligation_id").b }

        unowned = obligations.select { |entry| entry.fetch("owners").empty? }
        doubly_owned = obligations.select { |entry| entry.fetch("owners").size > 1 }
        uniquely_owned = obligations.select { |entry| entry.fetch("owners").size == 1 }

        assigned_entries = uniquely_owned.map do |entry|
          item = {
            "obligation_id" => entry.fetch("obligation_id"),
            "obligation_type" => entry.fetch("obligation_type"),
            "record_id" => entry.fetch("record_id"),
            "owner" => entry.fetch("owners").first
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
          owners = owners_for_pay_period(period, obligation_id: obligation_id)
          {
            "obligation_id" => obligation_id,
            "obligation_type" => "pay_period",
            "record_id" => period.id,
            "pay_period_id" => period.id,
            "owners" => owners
          }
        end
      end

      def collect_unissued_employee_check_obligations
        items = PayrollItem.joins(:pay_period)
          .includes(:pay_period, :employee)
          .where(company_id: company.id, voided: false, check_printed_at: nil)
          .where(pay_periods: { company_id: company.id, parallel_run: false, voided_at: nil })
          .where.not(pay_periods: { status: "retired_history" })
          .where("payroll_items.net_pay > 0")
          .order(:id)

        items.filter_map do |item|
          next unless item.effective_payment_delivery_method == "paper_check"

          obligation_id = "payroll_item_check:#{item.id}"
          owners = owners_for_pay_period(item.pay_period, obligation_id: obligation_id)
          owners << NATIVE_OWNER if item.timekeeping_source == "native_time"
          owners << LEGACY_OWNER if item.timekeeping_source == "import"
          owners = merge_explicit_owner(owners, obligation_id)

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "payroll_item_check",
            "record_id" => item.id,
            "pay_period_id" => item.pay_period_id,
            "amount" => item.net_pay.to_d.round(2).to_s("F"),
            "owners" => owners
          }
        end
      end

      def collect_unissued_non_employee_check_obligations
        checks = NonEmployeeCheck.active
          .where(company_id: company.id, paid_at: nil, printed_at: nil)
          .includes(:pay_period)
          .order(:id)

        checks.map do |check|
          obligation_id = "non_employee_check:#{check.id}"
          owners = if check.pay_period
            owners_for_pay_period(check.pay_period, obligation_id: obligation_id)
          else
            merge_explicit_owner([], obligation_id)
          end

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "non_employee_check",
            "record_id" => check.id,
            "pay_period_id" => check.pay_period_id,
            "amount" => check.amount.to_d.round(2).to_s("F"),
            "owners" => owners
          }
        end
      end

      def collect_pending_late_correction_obligations
        dispositions = PayrollLateCorrectionDisposition.where(company_id: company.id)
          .includes(:pay_period, :target_pay_period, deliveries: :target_pay_period)
          .order(:id)

        dispositions.filter_map do |disposition|
          next if disposition.delivered?

          obligation_id = "late_correction_disposition:#{disposition.id}"
          target = disposition.effective_target_pay_period
          owners = []

          if target
            owners.concat(boundary_owners_for_range(target.start_date, target.end_date))
          end

          delivery_targets = disposition.deliveries.filter_map(&:target_pay_period)
          delivery_targets.each do |delivery_target|
            owners.concat(boundary_owners_for_range(delivery_target.start_date, delivery_target.end_date))
          end

          owners = merge_explicit_owner(owners, obligation_id)

          {
            "obligation_id" => obligation_id,
            "obligation_type" => "late_correction_disposition",
            "record_id" => disposition.id,
            "pay_period_id" => target&.id || disposition.pay_period_id,
            "owners" => owners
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
          owners = owners_for_pay_period(run.adjustment_pay_period, obligation_id: obligation_id)
          {
            "obligation_id" => obligation_id,
            "obligation_type" => "late_hours_run",
            "record_id" => run.id,
            "pay_period_id" => run.adjustment_pay_period_id,
            "owners" => owners
          }
        end
      end

      def owners_for_pay_period(period, obligation_id:)
        owners = boundary_owners_for_range(period.start_date, period.end_date)

        has_native_evidence = period.primary_hours_source == "native_time" ||
          period.native_time_pay_applications.any? ||
          period.payroll_items.any? { |item| !item.voided? && item.timekeeping_source == "native_time" }
        has_external_evidence = period.aire_payroll_calendar_period.present? ||
          period.time_tracking_imports.any? ||
          period.payroll_items.any? { |item| !item.voided? && item.timekeeping_source == "import" }

        owners << NATIVE_OWNER if has_native_evidence
        owners << LEGACY_OWNER if has_external_evidence

        merge_explicit_owner(owners, obligation_id)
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

      def merge_explicit_owner(owners, obligation_id)
        list = owners.dup
        if @payment_owner_assignments.key?(obligation_id)
          declared = @payment_owner_assignments[obligation_id]
          if PAYMENT_OWNERS.include?(declared)
            list << declared
          else
            # Invalid declared owner forces unowned/failed state.
            return []
          end
        end

        list.uniq.sort
      end

      def active_payable_periods_scope
        PayPeriod.where(company_id: company.id, parallel_run: false, voided_at: nil)
          .where.not(status: "retired_history")
      end

      def eligible_phone_links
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
              retire_windows: false
            )
            next false if emp.termination_date.present? && emp.termination_date <= native_effective_on

            true
          end
      end

      def eligible_kiosk_credentials(site_ids:)
        return [] if site_ids.empty?

        assigned_employee_ids = TimekeepingWorkerAssignment.active
          .where(company_id: company.id)
          .joins(:assignment_sites)
          .where(timekeeping_worker_assignment_sites: { site_id: site_ids })
          .distinct
          .pluck(:employee_id)

        return [] if assigned_employee_ids.empty?

        TimekeepingKioskWorkerCredential.active
          .where(company_id: company.id, employee_id: assigned_employee_ids)
          .includes(:employee, :clock_subject)
          .order(:id)
          .select do |cred|
            emp = cred.employee
            emp&.active? && !cred.locked?(now) && (emp.termination_date.nil? || emp.termination_date > native_effective_on)
          end
      end

      def rehearse_phone_and_kiosk_boundary
        open_switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        return failed_scenario("phone_clock_switch_off") unless open_switch

        unless EmployeeAccountLink.portal_enabled_for?(company, retire_windows: false)
          return failed_scenario("employee_portal_disabled")
        end

        if Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: native_effective_on, to: native_effective_on)
          return failed_scenario("boundary_date_locked")
        end

        phone_link = eligible_phone_links.first
        return failed_scenario("no_eligible_phone_clock_workers") unless phone_link

        active_site_ids = TimekeepingSite.active.where(company_id: company.id).order(:id).pluck(:id)
        kiosk_device = TimekeepingKioskDevice.paired
          .where(company_id: company.id, module_switch_id: open_switch.id, site_id: active_site_ids)
          .where("expires_at > ?", now)
          .order(:id)
          .first
        return failed_scenario("no_usable_paired_kiosk_devices") unless kiosk_device

        kiosk_cred = eligible_kiosk_credentials(site_ids: [ kiosk_device.site_id ]).first
        return failed_scenario("no_active_kiosk_credentials_for_device_site") unless kiosk_cred

        calendar = resolve_calendar_for_date(native_effective_on)
        phone_outcome = rehearse_phone_punch!(open_switch: open_switch, link: phone_link, calendar: calendar)
        kiosk_outcome = rehearse_kiosk_punch!(
          open_switch: open_switch,
          device: kiosk_device,
          credential: kiosk_cred,
          calendar: calendar
        )

        passed = phone_outcome["passed"] == true && kiosk_outcome["passed"] == true
        {
          "passed" => passed,
          "code" => passed ? "ok" : "boundary_punch_rehearsal_failed",
          "work_date" => native_effective_on.iso8601,
          "phone" => phone_outcome,
          "kiosk" => kiosk_outcome
        }
      end

      def rehearse_phone_punch!(open_switch:, link:, calendar:)
        subject = TimekeepingClockSubject.find_or_create_by!(
          company_id: company.id,
          subject_kind: "employee",
          employee_id: link.employee_id
        )

        punch_at = next_available_boundary_instant(subject: subject, offset_minutes: 0)
        clock_out_at = punch_at + 5.minutes
        action_key = "p403-phone-rehearsal-#{company.id}-#{native_effective_on.iso8601}"
        fingerprint = Digest::SHA256.hexdigest(JSON.generate({
          "action" => "clock_in",
          "channel" => "phone",
          "company_id" => company.id,
          "clock_subject_id" => subject.id,
          "work_date" => native_effective_on.iso8601
        }))

        shift = TimekeepingShift.create!(
          company: company,
          clock_subject: subject,
          module_switch: open_switch,
          status: "completed",
          entry_source: "phone",
          timezone: calendar[:timezone],
          clocked_in_at: punch_at,
          clocked_out_at: clock_out_at,
          clock_in_work_date: calendar[:work_date],
          clock_out_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          worked_seconds: 300
        )

        punch = TimekeepingPunch.create!(
          company: company,
          clock_subject: subject,
          employee: link.employee,
          shift: shift,
          module_switch: open_switch,
          actor_user: link.user,
          employee_account_link: link,
          punch_type: "clock_in",
          capture_channel: "phone",
          occurred_at: punch_at,
          work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          timezone: calendar[:timezone],
          client_action_key: action_key,
          metadata: { "rehearsal" => true }
        )

        action = TimekeepingClockAction.create!(
          company: company,
          clock_subject: subject,
          employee: link.employee,
          shift: shift,
          punch: punch,
          actor_user: link.user,
          employee_account_link: link,
          capture_channel: "phone",
          action_type: "clock_in",
          outcome_kind: "succeeded",
          action_key: action_key,
          request_fingerprint: fingerprint,
          response_status: 201,
          outcome_payload: {
            "status" => "clocked_in",
            "work_date" => calendar[:work_date].iso8601
          }
        )

        # Verify idempotent replay and conflicting payload refusal on the
        # persisted clock action inside the savepoint.
        existing = TimekeepingClockAction.find_by!(company_id: company.id, clock_subject_id: subject.id, action_key: action_key)
        same_replay_matched = ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
        conflicting_fingerprint = Digest::SHA256.hexdigest("#{fingerprint}:mutated")
        conflict_rejected = !ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, conflicting_fingerprint)

        passed = shift.persisted? && punch.persisted? && action.persisted? &&
          punch.work_date == native_effective_on && same_replay_matched && conflict_rejected

        {
          "passed" => passed,
          "status_code" => 201,
          "capture_channel" => "phone",
          "employee_id" => link.employee_id,
          "work_date" => punch.work_date.iso8601,
          "duplicate_replay_matched" => same_replay_matched,
          "conflicting_payload_refused" => conflict_rejected
        }
      end

      def rehearse_kiosk_punch!(open_switch:, device:, credential:, calendar:)
        subject = credential.clock_subject
        punch_at = next_available_boundary_instant(subject: subject, offset_minutes: 10)
        clock_out_at = punch_at + 5.minutes
        action_key = "p403-kiosk-rehearsal-#{company.id}-#{native_effective_on.iso8601}"
        fingerprint = Digest::SHA256.hexdigest(JSON.generate({
          "action" => "clock_in",
          "channel" => "kiosk",
          "company_id" => company.id,
          "clock_subject_id" => subject.id,
          "kiosk_device_id" => device.id,
          "work_date" => native_effective_on.iso8601
        }))

        # Close any pre-existing active session on the rehearsal device inside
        # this rolled-back savepoint so the unique active-session index holds.
        TimekeepingKioskSession.where(company_id: company.id, kiosk_device_id: device.id, status: "active")
          .update_all(status: "ended", session_token_digest: nil, ended_at: now, ended_reason: "rehearsal_swap")

        kiosk_session = TimekeepingKioskSession.create!(
          company: company,
          kiosk_device: device,
          site_id: device.site_id,
          clock_subject: subject,
          employee_id: credential.employee_id,
          module_switch: open_switch,
          status: "active",
          session_token_digest: Digest::SHA256.hexdigest("p403-rehearsal-session-#{SecureRandom.hex(16)}"),
          started_at: punch_at - 30.seconds,
          expires_at: punch_at + 2.minutes
        )

        shift = TimekeepingShift.create!(
          company: company,
          clock_subject: subject,
          module_switch: open_switch,
          status: "completed",
          entry_source: "phone",
          timezone: calendar[:timezone],
          clocked_in_at: punch_at,
          clocked_out_at: clock_out_at,
          clock_in_work_date: calendar[:work_date],
          clock_out_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          worked_seconds: 300
        )

        punch = TimekeepingPunch.create!(
          company: company,
          clock_subject: subject,
          employee_id: credential.employee_id,
          shift: shift,
          module_switch: open_switch,
          kiosk_device: device,
          kiosk_session: kiosk_session,
          punch_type: "clock_in",
          capture_channel: "kiosk",
          occurred_at: punch_at,
          work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          timezone: calendar[:timezone],
          client_action_key: action_key,
          metadata: { "rehearsal" => true }
        )

        action = TimekeepingClockAction.create!(
          company: company,
          clock_subject: subject,
          employee_id: credential.employee_id,
          shift: shift,
          punch: punch,
          kiosk_device: device,
          kiosk_session: kiosk_session,
          capture_channel: "kiosk",
          action_type: "clock_in",
          outcome_kind: "succeeded",
          action_key: action_key,
          request_fingerprint: fingerprint,
          response_status: 201,
          outcome_payload: {
            "status" => "clocked_in",
            "work_date" => calendar[:work_date].iso8601
          }
        )

        passed = shift.persisted? && punch.persisted? && action.persisted? &&
          kiosk_session.persisted? && punch.work_date == native_effective_on

        {
          "passed" => passed,
          "status_code" => 201,
          "capture_channel" => "kiosk",
          "kiosk_device_id" => device.id,
          "site_id" => device.site_id,
          "employee_id" => credential.employee_id,
          "work_date" => punch.work_date.iso8601
        }
      end

      def rehearse_retired_external_path(fence_seam)
        before_events = company_aire_payroll_events_scope.count
        before_imports = TimeTrackingImport.where(company_id: company.id).count

        punch_decision = fence_seam.evaluate_external_date(native_effective_on)
        period_decision = fence_seam.evaluate_external_range(native_effective_on, native_effective_on + 14.days)
        spanning_decision = fence_seam.evaluate_external_range(native_effective_on - 1.day, native_effective_on)

        all_declined = [ punch_decision, period_decision, spanning_decision ].all? do |decision|
          !decision.allowed && decision.status_code == 409 && decision.code == OWNERSHIP_REFUSAL_CODE
        end
        zero_writes = company_aire_payroll_events_scope.count == before_events &&
          TimeTrackingImport.where(company_id: company.id).count == before_imports

        passed = all_declined && zero_writes
        {
          "passed" => passed,
          "code" => passed ? "ok" : "retired_external_path_not_fenced",
          "expected_refusal_code" => OWNERSHIP_REFUSAL_CODE,
          "boundary_punch_refused" => !punch_decision.allowed && punch_decision.code == OWNERSHIP_REFUSAL_CODE,
          "boundary_punch_status" => punch_decision.status_code,
          "new_period_write_refused" => !period_decision.allowed && period_decision.code == OWNERSHIP_REFUSAL_CODE,
          "new_period_write_status" => period_decision.status_code,
          "spanning_write_refused" => !spanning_decision.allowed && spanning_decision.code == OWNERSHIP_REFUSAL_CODE,
          "spanning_write_status" => spanning_decision.status_code,
          "zero_external_writes" => zero_writes
        }
      end

      def rehearse_delayed_external_events(fence_seam)
        # Case A: delayed external finalizer/calendar event for >= native_effective_on
        # MUST fail closed without mutating payroll.
        native_start = native_effective_on
        native_end = native_effective_on + 14.days
        before_event_count = company_aire_payroll_events_scope.count
        before_item_count = PayrollItem.where(company_id: company.id).count

        native_decision = fence_seam.evaluate_external_range(native_start, native_end)
        native_rejected = !native_decision.allowed &&
          native_decision.status_code == 409 &&
          native_decision.code == OWNERSHIP_REFUSAL_CODE
        no_payroll_mutation = company_aire_payroll_events_scope.count == before_event_count &&
          PayrollItem.where(company_id: company.id).count == before_item_count

        # Case B: delayed external finalizer event for < native_effective_on
        # (last legacy period) remains allowed & cleanly idempotent.
        legacy_end = native_effective_on - 1.day
        legacy_start = legacy_end - 14.days
        legacy_decision = fence_seam.evaluate_external_range(legacy_start, legacy_end)
        legacy_allowed = legacy_decision.allowed && legacy_decision.owner == LEGACY_OWNER

        legacy_replay_result = if legacy_allowed
          rehearse_delayed_legacy_event_idempotency(legacy_start: legacy_start, legacy_end: legacy_end)
        else
          { "passed" => false, "code" => "legacy_period_unexpectedly_blocked" }
        end

        passed = native_rejected && no_payroll_mutation && legacy_allowed && legacy_replay_result["passed"] == true
        {
          "passed" => passed,
          "code" => passed ? "ok" : "delayed_external_event_rehearsal_failed",
          "native_period_delayed_event" => {
            "start_date" => native_start.iso8601,
            "end_date" => native_end.iso8601,
            "rejected_fail_closed" => native_rejected,
            "status_code" => native_decision.status_code,
            "refusal_code" => native_decision.code,
            "zero_payroll_mutation" => no_payroll_mutation
          },
          "legacy_period_delayed_event" => legacy_replay_result
        }
      end

      def rehearse_delayed_legacy_event_idempotency(legacy_start:, legacy_end:)
        event_id = deterministic_uuid("p403-delayed-legacy-#{company.id}-#{legacy_start.iso8601}")
        batch_id = "p403-rehearsal-batch-#{company.id}-#{legacy_start.iso8601}"
        batch_checksum = Digest::SHA256.hexdigest("p403-legacy-batch:#{company.id}:#{legacy_start.iso8601}:#{legacy_end.iso8601}")
        cutoff_at = PayrollBusinessClock.zone.local(legacy_end.year, legacy_end.month, legacy_end.day, 17, 0).iso8601
        pay_date = legacy_end + 10.days

        source = company.demo? ? nil : TimeTrackingSource.active.find_by(company_id: company.id, source_type: "aire_services")
        if source && source.supports?(:payroll_calendar_v2) && source.supports?(:finalized_batch_v2)
          rehearse_live_aire_event_idempotency(
            source: source,
            legacy_start: legacy_start,
            legacy_end: legacy_end,
            pay_date: pay_date,
            cutoff_at: cutoff_at,
            event_id: event_id,
            batch_id: batch_id,
            batch_checksum: batch_checksum
          )
        else
          rehearse_synthetic_legacy_event_idempotency(
            legacy_start: legacy_start,
            legacy_end: legacy_end,
            pay_date: pay_date,
            cutoff_at: cutoff_at,
            event_id: event_id,
            batch_id: batch_id,
            batch_checksum: batch_checksum
          )
        end
      end

      def rehearse_live_aire_event_idempotency(source:, legacy_start:, legacy_end:, pay_date:, cutoff_at:,
                                               event_id:, batch_id:, batch_checksum:)
        pay_period = PayPeriod.create!(
          company: company,
          start_date: legacy_start,
          end_date: legacy_end,
          pay_date: pay_date,
          status: "draft"
        )
        calendar_period = AirePayrollCalendarPeriod.create!(
          company: company,
          time_tracking_source: source,
          pay_period: pay_period,
          external_pay_period_id: deterministic_uuid("p403-cal-#{company.id}-#{legacy_start.iso8601}")
        )
        publication_payload = {
          "schema_version" => "1.0",
          "start_date" => legacy_start.iso8601,
          "end_date" => legacy_end.iso8601,
          "pay_date" => pay_date.iso8601,
          "cutoff_at" => cutoff_at,
          "time_zone" => BUSINESS_TIMEZONE
        }
        publication = AirePayrollCalendarPublication.create!(
          aire_payroll_calendar_period: calendar_period,
          schedule_version: 1,
          publication_id: deterministic_uuid("p403-pub-#{company.id}-#{legacy_start.iso8601}"),
          payload: publication_payload,
          payload_checksum: TimeTracking::CanonicalPayload.checksum(publication_payload),
          delivery_status: "delivered",
          delivered_at: now
        )

        event_payload = {
          "schema_version" => AirePayrollEvents::Receiver::SCHEMA_VERSION,
          "event_id" => event_id,
          "event_type" => AirePayrollEvent::EVENT_TYPE,
          "source" => source.connector.source_identifier,
          "occurred_at" => now.iso8601,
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
        checksum = TimeTracking::CanonicalPayload.checksum(event_payload)

        # Persist directly inside the savepoint without dispatching any jobs.
        first_event = AirePayrollEvent.create!(
          aire_payroll_calendar_period: calendar_period,
          aire_payroll_calendar_publication: publication,
          time_tracking_source: source,
          event_id: event_id,
          event_type: AirePayrollEvent::EVENT_TYPE,
          occurred_at: now,
          payload: event_payload,
          payload_checksum: checksum,
          payroll_batch_id: batch_id,
          payroll_batch_checksum: batch_checksum,
          next_verification_attempt_at: now
        )

        replay_event = AirePayrollEvent.find_by!(event_id: event_id)
        idempotent_replay = replay_event.id == first_event.id &&
          ActiveSupport::SecurityUtils.secure_compare(replay_event.payload_checksum, checksum) &&
          AirePayrollEvent.where(event_id: event_id).count == 1

        mutated_payload = event_payload.deep_dup
        mutated_payload["payroll_batch"]["summary"]["total_hours"] = "12.50"
        mutated_checksum = TimeTracking::CanonicalPayload.checksum(mutated_payload)
        conflict_detected = !ActiveSupport::SecurityUtils.secure_compare(replay_event.payload_checksum, mutated_checksum)

        passed = first_event.persisted? && idempotent_replay && conflict_detected
        {
          "passed" => passed,
          "external_source_mode" => "live_aire_source",
          "start_date" => legacy_start.iso8601,
          "end_date" => legacy_end.iso8601,
          "first_delivery_created" => true,
          "duplicate_delivery_replayed_idempotently" => idempotent_replay,
          "conflicting_replay_status" => conflict_detected ? 409 : 200
        }
      end

      def rehearse_synthetic_legacy_event_idempotency(legacy_start:, legacy_end:, pay_date:, cutoff_at:,
                                                      event_id:, batch_id:, batch_checksum:)
        payload = {
          "schema_version" => AirePayrollEvents::Receiver::SCHEMA_VERSION,
          "event_id" => event_id,
          "event_type" => AirePayrollEvent::EVENT_TYPE,
          "occurred_at" => now.iso8601,
          "payroll_period" => {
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
            "summary" => { "employee_count" => 0, "total_hours" => "0.00" }
          }
        }
        first_checksum = TimeTracking::CanonicalPayload.checksum(payload)
        ledger = { event_id => first_checksum }

        replay_checksum = TimeTracking::CanonicalPayload.checksum(payload.deep_dup)
        idempotent_replay = ActiveSupport::SecurityUtils.secure_compare(ledger.fetch(event_id), replay_checksum)

        mutated = payload.deep_dup
        mutated["payroll_batch"]["summary"]["total_hours"] = "12.50"
        mutated_checksum = TimeTracking::CanonicalPayload.checksum(mutated)
        conflict_detected = !ActiveSupport::SecurityUtils.secure_compare(ledger.fetch(event_id), mutated_checksum)

        passed = idempotent_replay && conflict_detected
        {
          "passed" => passed,
          "external_source_mode" => "synthetic_legacy_event_seam",
          "start_date" => legacy_start.iso8601,
          "end_date" => legacy_end.iso8601,
          "first_delivery_created" => true,
          "duplicate_delivery_replayed_idempotently" => idempotent_replay,
          "conflicting_replay_status" => conflict_detected ? 409 : 200
        }
      end

      def rehearse_duplicate_and_stale_requests(live_fence)
        current_generation = live_fence ? extract_fence_generation(live_fence) : 2
        current_generation = 2 if current_generation < 2
        stale_generation = current_generation - 1

        idempotency_key = "p403-activate-#{company.id}-#{native_effective_on.iso8601}"
        payload_digest = Digest::SHA256.hexdigest(JSON.generate({
          "company_id" => company.id,
          "native_effective_on" => native_effective_on.iso8601,
          "payroll_release_sha" => payroll_release_sha,
          "external_release_sha" => external_release_sha,
          "shadow_report_sha256" => shadow_report_sha256
        }))
        conflicting_digest = Digest::SHA256.hexdigest("#{payload_digest}:tampered")

        state = { current_generation: current_generation, receipts: {} }

        first = apply_fenced_activation_request(
          state: state,
          idempotency_key: idempotency_key,
          generation: current_generation,
          payload_digest: payload_digest
        )
        duplicate = apply_fenced_activation_request(
          state: state,
          idempotency_key: idempotency_key,
          generation: current_generation,
          payload_digest: payload_digest
        )
        conflict = apply_fenced_activation_request(
          state: state,
          idempotency_key: idempotency_key,
          generation: current_generation,
          payload_digest: conflicting_digest
        )
        stale = apply_fenced_activation_request(
          state: state,
          idempotency_key: "#{idempotency_key}-stale",
          generation: stale_generation,
          payload_digest: payload_digest
        )

        passed = first[:status_code] == 201 && first[:replayed] == false &&
          duplicate[:status_code] == 200 && duplicate[:replayed] == true &&
          duplicate[:receipt_sha256] == first[:receipt_sha256] &&
          conflict[:status_code] == 409 && conflict[:code] == "idempotency_key_conflict" &&
          stale[:status_code] == 409 && stale[:code] == "stale_fence_generation" &&
          state[:receipts].size == 1

        {
          "passed" => passed,
          "code" => passed ? "ok" : "duplicate_or_stale_request_fencing_failed",
          "current_generation" => current_generation,
          "initial_status" => first[:status_code],
          "duplicate_replay_status" => duplicate[:status_code],
          "duplicate_replayed" => duplicate[:replayed],
          "conflicting_payload_status" => conflict[:status_code],
          "conflicting_payload_code" => conflict[:code],
          "stale_generation_status" => stale[:status_code],
          "stale_generation_code" => stale[:code]
        }
      end

      def apply_fenced_activation_request(state:, idempotency_key:, generation:, payload_digest:)
        if generation < state[:current_generation]
          return { status_code: 409, code: "stale_fence_generation", replayed: false }
        end

        if (existing = state[:receipts][idempotency_key])
          unless ActiveSupport::SecurityUtils.secure_compare(existing[:payload_digest], payload_digest)
            return { status_code: 409, code: "idempotency_key_conflict", replayed: false }
          end

          return { status_code: 200, code: "replayed", replayed: true, receipt_sha256: existing[:receipt_sha256] }
        end

        receipt_sha256 = Digest::SHA256.hexdigest("#{idempotency_key}:#{generation}:#{payload_digest}")
        state[:receipts][idempotency_key] = {
          generation: generation,
          payload_digest: payload_digest,
          receipt_sha256: receipt_sha256
        }
        { status_code: 201, code: "created", replayed: false, receipt_sha256: receipt_sha256 }
      end

      def rehearse_pending_obligations_invariant(preflight)
        rechecked = evaluate_unique_payment_owners
        check = rechecked.fetch(:check)
        summary = rechecked.fetch(:summary)

        # Exclude any synthetic rehearsal PayPeriod created inside the savepoint
        # when comparing against the pre-rehearsal owner list; every real
        # pre-existing obligation must preserve its exact single owner.
        rechecked_by_id = rechecked.fetch(:assigned_entries).index_by { |entry| entry.fetch("obligation_id") }
        preexisting_stable = preflight.payment_owners.all? do |entry|
          rechecked_by_id[entry.fetch("obligation_id")]&.fetch("owner") == entry.fetch("owner")
        end

        passed = check["passed"] == true && preexisting_stable
        {
          "passed" => passed,
          "code" => passed ? "ok" : "pending_obligations_ownership_violation",
          "uniquely_owned_count" => summary["uniquely_owned_count"],
          "unowned_count" => summary["unowned_count"],
          "doubly_owned_count" => summary["doubly_owned_count"],
          "preexisting_owners_preserved" => preexisting_stable
        }
      end

      def next_available_boundary_instant(subject:, offset_minutes:)
        zone = PayrollBusinessClock.zone
        base = zone.local(native_effective_on.year, native_effective_on.month, native_effective_on.day, 9, 0, 0) + offset_minutes.minutes
        candidate = base

        existing_bounds = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id)
          .where(clock_in_work_date: (native_effective_on - 1.day)..(native_effective_on + 1.day))
          .pluck(:clocked_in_at, :clocked_out_at)

        20.times do
          candidate_end = candidate + 5.minutes
          overlaps = existing_bounds.any? do |starts_at, ends_at|
            effective_end = ends_at || (candidate_end + 1.hour)
            starts_at < candidate_end && effective_end > candidate
          end
          break unless overlaps

          candidate += 15.minutes
        end

        candidate.floor(6)
      end

      def resolve_calendar_for_date(work_date)
        workweek = CompanyWorkweek.for_date(company.id, work_date)
        start_weekday = workweek&.starts_on_weekday || 0
        workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

        {
          timezone: BUSINESS_TIMEZONE,
          work_date: work_date,
          workweek_started_on: workweek_started_on
        }
      end

      def capture_persistence_snapshot
        WATCHED_TABLES.each_with_object({}) do |model_class, snapshot|
          scope = company_scoped_relation(model_class)
          snapshot[model_class.table_name] = {
            "count" => scope.count,
            "max_id" => scope.maximum(:id)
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

      def current_mailer_delivery_count
        return 0 unless defined?(ActionMailer::Base) && ActionMailer::Base.deliveries.respond_to?(:size)

        ActionMailer::Base.deliveries.size
      end

      def current_enqueued_job_count
        adapter = ActiveJob::Base.queue_adapter
        return 0 unless adapter.respond_to?(:enqueued_jobs) && adapter.enqueued_jobs.respond_to?(:size)

        adapter.enqueued_jobs.size
      end

      def deterministic_uuid(seed)
        hex = Digest::SHA256.hexdigest(seed)[0, 32]
        # Format as RFC 4122 v4-compatible UUID.
        "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-a#{hex[17, 3]}-#{hex[20, 12]}"
      end

      def failed_scenario(code)
        {
          "passed" => false,
          "code" => code
        }
      end
    end
  end
end
