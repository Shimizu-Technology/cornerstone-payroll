# frozen_string_literal: true

require "bigdecimal"
require "date"
require "digest"
require "json"
require "set"
require "time"

module Timekeeping
  module Cutover
    # Canonicalizes, strictly validates, seals, and tamper-checks the zero-PII
    # clock boundary activation evidence packet (Phase 4 slice p4.03 / #894).
    #
    # Canonical JSON matches ExternalWorkforceHistory::Contract:
    # - Object keys are strings sorted by UTF-8 byte order.
    # - No insignificant whitespace; valid UTF-8 strings only.
    # - Floats are refused so decimal amounts stay exact BigDecimal strings.
    # - Strict nested allowlist schema with closed vocabularies for every code,
    #   status, blocker, path kind, and identifier prefix (blocking arbitrary
    #   identifiers such as snake_case worker names like "maria_santos").
    # - Reconciles `payment_owners` against `unique_payment_owners` counts and
    #   reconciles every obligation's owner against its `paying_paths` owner.
    # - Refuses `live_activation_ready: true` unless EVERY readiness check and
    #   EVERY nested rehearsal outcome (phone, kiosk, retired external path,
    #   native/legacy delayed events, duplicate/stale fencing, obligations,
    #   shadow unexplained_diff == 0, live p3.16 native_active fence, and
    #   clean savepoint rollback) passed.
    class ActivationEvidencePacket
      CONTRACT = "cornerstone.timekeeping.boundary_activation_evidence"
      CONTRACT_VERSION = 1
      BUSINESS_TIMEZONE = PayrollBusinessClock::TIME_ZONE
      PAYMENT_OWNERS = %w[legacy_last_payroll native_payroll].freeze
      FENCE_STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
      FENCE_MODES = %w[live_p3_16_fence blocked_pending_p3_16_fence].freeze
      CLOCK_MODES = %w[live_wall_clock simulated_boundary_clock].freeze
      SCENARIO_STATUSES = %w[passed failed blocked_pending_p3_16_fence blocked_no_active_aire_source].freeze
      OBLIGATION_TYPES = %w[
        pay_period payroll_item_check non_employee_check late_correction_disposition late_hours_run
      ].freeze
      CAPTURE_CHANNELS = %w[phone kiosk].freeze
      SUCCESSFUL_REPLAY_STATUSES = [ 200, 201 ].freeze
      KIOSK_IDENTIFICATION_MODES = TimekeepingKioskSetting::IDENTIFICATION_MODES

      PINNING_CODES = %w[ok company_not_active_or_operating].freeze
      BOUNDARY_SPANNING_CODES = %w[ok boundary_spanning_pay_periods_present].freeze
      OPEN_SHIFTS_CODES = %w[ok open_native_shifts_blocking_switch].freeze
      PHONE_KIOSK_BLOCKERS = %w[
        phone_clock_not_enabled_for_company
        phone_clock_switch_off
        employee_portal_disabled
        no_eligible_phone_clock_workers
        no_active_timekeeping_sites
        no_usable_paired_kiosk_devices
        no_active_kiosk_workers
        boundary_date_locked
      ].freeze
      PHONE_KIOSK_CODES = ([ "ok" ] + PHONE_KIOSK_BLOCKERS).freeze
      FENCE_CHECK_CODES = %w[
        ok
        period_ownership_fence_missing
        period_ownership_fence_not_configured
        period_ownership_fence_state_invalid
        period_ownership_fence_generation_missing
        period_ownership_fence_date_mismatch
        period_ownership_fence_not_active
        period_ownership_fence_activation_incomplete
        period_ownership_fence_rolling_back
        period_ownership_fence_generation_invalid
      ].freeze
      PAYMENT_OWNER_CHECK_CODES = %w[ok unowned_obligations_present doubly_owned_obligations_present].freeze
      PHONE_KIOSK_SCENARIO_CODES = %w[
        ok
        phone_clock_not_enabled_for_company
        phone_clock_switch_off
        employee_portal_disabled
        boundary_date_not_yet_reached
        boundary_date_locked
        no_eligible_phone_clock_workers
        no_usable_paired_kiosk_devices
        no_active_kiosk_workers_for_device_site
        phone_clock_rehearsal_failed
        boundary_punch_rehearsal_failed
        clock_service_refused
        already_clocked_in
        overlapping_shift
        period_locked
        clock_unavailable
        kiosk_unauthorized
        kiosk_forbidden
        worker_ineligible
        site_archived
      ].freeze
      RETIRED_PATH_CODES = %w[ok blocked_pending_p3_16_fence retired_external_path_not_fenced].freeze
      EXTERNAL_REFUSAL_CODES = %w[period_owned_by_native_timekeeping blocked_pending_p3_16_fence not_refused].freeze
      DELAYED_EVENT_CODES = %w[ok blocked_pending_p3_16_fence blocked_no_active_aire_source failed].freeze
      LEGACY_EVENT_CODES = %w[ok no_active_aire_source legacy_receiver_rehearsal_failed].freeze
      DUPLICATE_STALE_SCENARIO_CODES = %w[
        ok
        blocked_pending_p3_16_fence
        no_eligible_fence_transition_actor
        duplicate_or_stale_request_fencing_failed
      ].freeze
      TRANSITION_CONFLICT_CODES = %w[
        not_refused
        request_id_reused
        action_key_conflict
        idempotency_key_conflict
        stale_fence_generation
        transition_not_allowed
      ].freeze
      OBLIGATIONS_SCENARIO_CODES = %w[ok pending_obligations_ownership_violation].freeze
      SIDE_EFFECTS_CODES = %w[ok persisted_side_effects_detected].freeze
      PAYING_PATH_KINDS = %w[
        pay_period_boundary
        target_pay_period
        item_timekeeping_source
        corrective_payroll_item
        conflicting_native_source
        conflicting_external_source
        explicit_owner_assignment
        conflicting_explicit_assignment
      ].freeze
      WATCHED_TABLE_NAMES = %w[
        timekeeping_shifts
        timekeeping_punches
        timekeeping_clock_actions
        timekeeping_clock_subjects
        timekeeping_kiosk_devices
        timekeeping_kiosk_sessions
        timekeeping_kiosk_action_intents
        time_tracking_sources
        aire_payroll_events
        aire_payroll_calendar_periods
        aire_payroll_calendar_publications
        pay_periods
        payroll_items
        non_employee_checks
        payroll_late_correction_dispositions
        time_tracking_late_hours_runs
        company_module_switches
        audit_logs
      ].freeze

      RELEASE_SHA_PATTERN = /\A[0-9a-f]{40}\z/
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      ISO_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
      UTC_TIMESTAMP_PATTERN = /\A(\d{4}-\d{2}-\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?Z\z/
      OBLIGATION_ID_PATTERN = /\A(?:pay_period|payroll_item_check|non_employee_check|late_correction_disposition|late_hours_run):[1-9]\d{0,18}\z/
      PATH_ID_PATTERN = /\A(?:pay_period|payroll_item|payroll_item_check|non_employee_check|late_correction_disposition|late_hours_run):[1-9]\d{0,18}\z/
      DECIMAL_STRING_PATTERN = /\A-?\d+(?:\.\d+)?\z/
      MD5_OR_EMPTY_PATTERN = /\A(?:empty|[0-9a-f]{32})\z/
      MAX_DEPTH = ExternalWorkforceHistory::Contract::MAX_DEPTH

      REQUIRED_BODY_KEYS = %w[
        contract
        contract_version
        company_id
        payroll_release_sha
        external_release_sha
        native_effective_on
        business_timezone
        recorded_at_utc
        shadow_report_sha256
        live_activation_ready
        readiness_checks
        rehearsal_proof
        payment_owners
      ].freeze

      REQUIRED_PACKET_KEYS = (REQUIRED_BODY_KEYS + [ "packet_sha256" ]).freeze

      REQUIRED_READINESS_CHECK_KEYS = %w[
        release_and_date_pinning
        no_boundary_spanning_pay_periods
        no_open_native_shifts
        phone_clock_and_kiosk_readiness
        period_ownership_fence_ready
        unique_payment_owners
      ].freeze

      REQUIRED_REHEARSAL_PROOF_KEYS = %w[
        passed
        savepoint_rolled_back
        fence_mode
        scenarios
      ].freeze

      OPTIONAL_REHEARSAL_PROOF_KEYS = %w[
        clock_mode
        simulated_clock_at_utc
      ].freeze

      REQUIRED_SCENARIO_KEYS = %w[
        phone_and_kiosk_boundary_acceptance
        retired_external_path_refusal
        delayed_external_event_recovery
        duplicate_and_stale_request_fencing
        pending_obligations_invariant
        zero_persisted_side_effects
      ].freeze

      # Strictly refuse PII-bearing and credential/token keys at any depth.
      PII_KEY_PATTERN = /
        (?:\A|_)(?:
          first_name|last_name|full_name|employee_name|worker_name|user_name|
          actor_name|company_name|legal_name|payable_to|display_name|
          email|email_address|
          phone_number|mobile_phone|home_phone|work_phone|cell_phone|telephone|mobile_number|
          address|street_address|home_address|mailing_address|
          date_of_birth|birth_date|dob|
          tax_id|ein|tin|itin|
          check_memo|memo|notes|
          kiosk_pin|worker_pin|raw_pin|worker_code|
          token
        )(?:_|\z)
      /x

      EMAIL_VALUE_PATTERN = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/
      SSN_VALUE_PATTERN = /\b\d{3}-\d{2}-\d{4}\b/

      class Error < StandardError
        attr_reader :code, :details

        def initialize(code, message, details: {})
          @code = code
          @details = details
          super(message)
        end
      end

      class InvalidPacketError < Error; end
      class PiiViolationError < Error; end
      class TamperError < Error; end

      class << self
        def build(
          company_id:,
          payroll_release_sha:,
          external_release_sha:,
          native_effective_on:,
          shadow_report_sha256:,
          readiness_checks:,
          rehearsal_proof:,
          payment_owners:,
          live_activation_ready:,
          recorded_at_utc: Time.current,
          business_timezone: BUSINESS_TIMEZONE
        )
          body = {
            "contract" => CONTRACT,
            "contract_version" => CONTRACT_VERSION,
            "company_id" => company_id,
            "payroll_release_sha" => payroll_release_sha,
            "external_release_sha" => external_release_sha,
            "native_effective_on" => format_date(native_effective_on),
            "business_timezone" => business_timezone,
            "recorded_at_utc" => format_utc_timestamp(recorded_at_utc),
            "shadow_report_sha256" => shadow_report_sha256,
            "live_activation_ready" => live_activation_ready,
            "readiness_checks" => stringify_and_prepare(readiness_checks, 0),
            "rehearsal_proof" => stringify_and_prepare(rehearsal_proof, 0),
            "payment_owners" => normalize_payment_owners(payment_owners)
          }

          validate_body!(body)
          canonical_body = canonical_json(body)
          sha256 = sha256_hex(canonical_body)

          sealed = normalize_strict(body.merge("packet_sha256" => sha256), 0)
          verify!(sealed)
          sealed
        end

        alias seal build

        # Verifies structure, strict nested allowlist schema, closed enums,
        # pinned fields, zero-PII invariants, payment ownership reconciliation,
        # nested live_activation_ready consistency, and canonical SHA-256 seal.
        def verify!(packet)
          parsed = parse_packet!(packet)
          unless parsed.is_a?(Hash)
            raise InvalidPacketError.new("packet_invalid", "Activation evidence packet must be a JSON object.")
          end

          require_exact_keys!(parsed, REQUIRED_PACKET_KEYS, path: "$")

          declared_sha = parsed["packet_sha256"]
          unless declared_sha.is_a?(String) && declared_sha.match?(SHA256_PATTERN)
            raise TamperError.new("packet_sha256_invalid", "packet_sha256 must be 64 lowercase hex characters.")
          end

          body = parsed.except("packet_sha256")
          violations = scan_pii_paths(body)
          if violations.any?
            raise PiiViolationError.new(
              "pii_detected",
              "Activation evidence packet must contain zero PII or credentials.",
              details: { paths: violations.first(10) }
            )
          end

          expected_sha = compute_sha256(body)
          unless ActiveSupport::SecurityUtils.secure_compare(expected_sha, declared_sha)
            raise TamperError.new(
              "packet_tampered",
              "Activation evidence packet checksum mismatch.",
              details: { expected_sha256: expected_sha, declared_sha256: declared_sha }
            )
          end

          validate_body!(body)

          true
        end

        def canonical_json(value)
          JSON.generate(normalize_strict(value, 0))
        end

        def compute_sha256(body)
          sha256_hex(canonical_json(body))
        end

        def sha256_hex(string)
          Digest::SHA256.hexdigest(string.b)
        end

        def forbidden_key?(name)
          text = name.to_s
          return true if ExternalWorkforceHistory::Contract.forbidden_key?(text)

          snake = text.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
          snake.match?(PII_KEY_PATTERN)
        end

        def scan_pii_paths(value, path = nil, depth = 0, found = [])
          return found if depth > MAX_DEPTH + 1

          case value
          when Hash
            value.each do |key, item|
              name = key.to_s
              child = path ? "#{path}.#{name}" : name
              found << { path: child, reason: "forbidden_key" } if forbidden_key?(name)
              scan_pii_paths(item, child, depth + 1, found)
            end
          when Array
            value.each_with_index do |item, index|
              scan_pii_paths(item, "#{path}[#{index}]", depth + 1, found)
            end
          when String
            if value.match?(EMAIL_VALUE_PATTERN)
              found << { path: path || "$", reason: "email_value" }
            elsif value.match?(SSN_VALUE_PATTERN)
              found << { path: path || "$", reason: "ssn_value" }
            end
          end

          found
        end

        private

        def parse_packet!(packet)
          return packet if packet.is_a?(Hash)

          if packet.is_a?(String)
            begin
              return JSON.parse(packet)
            rescue JSON::ParserError
              raise InvalidPacketError.new("packet_json_invalid", "Activation evidence packet JSON could not be parsed.")
            end
          end

          raise InvalidPacketError.new("packet_invalid", "Activation evidence packet must be a Hash or JSON string.")
        end

        def validate_body!(body)
          require_exact_keys!(body, REQUIRED_BODY_KEYS, path: "$")

          violations = scan_pii_paths(body)
          if violations.any?
            raise PiiViolationError.new(
              "pii_detected",
              "Activation evidence packet must contain zero PII or credentials.",
              details: { paths: violations.first(10) }
            )
          end

          unless body["contract"] == CONTRACT && body["contract_version"] == CONTRACT_VERSION
            raise InvalidPacketError.new("contract_unsupported", "Unsupported activation evidence packet contract.")
          end

          require_positive_int!(body["company_id"], "company_id")
          require_pattern!(body["payroll_release_sha"], RELEASE_SHA_PATTERN, "payroll_release_sha")
          require_pattern!(body["external_release_sha"], RELEASE_SHA_PATTERN, "external_release_sha")
          effective_on = validate_iso_date!(body["native_effective_on"], "native_effective_on")

          unless body["business_timezone"] == BUSINESS_TIMEZONE
            raise InvalidPacketError.new("business_timezone_invalid", "business_timezone must be #{BUSINESS_TIMEZONE}.")
          end

          validate_utc_timestamp!(body["recorded_at_utc"])
          require_pattern!(body["shadow_report_sha256"], SHA256_PATTERN, "shadow_report_sha256")
          require_boolean!(body["live_activation_ready"], "live_activation_ready")

          validate_readiness_checks!(body["readiness_checks"])
          validate_rehearsal_proof!(body["rehearsal_proof"], effective_on: effective_on)
          validate_payment_owners!(body["payment_owners"])
          reconcile_payment_owners!(body["payment_owners"], body["readiness_checks"]["unique_payment_owners"])
          validate_live_activation_ready_consistency!(body)

          normalize_strict(body, 0)
        end

        def validate_readiness_checks!(checks)
          unless checks.is_a?(Hash)
            raise InvalidPacketError.new("readiness_checks_invalid", "readiness_checks must be an object.")
          end

          require_exact_keys!(checks, REQUIRED_READINESS_CHECK_KEYS, path: "readiness_checks")

          validate_release_and_date_pinning_check!(checks["release_and_date_pinning"])
          validate_boundary_spanning_check!(checks["no_boundary_spanning_pay_periods"])
          validate_open_shifts_check!(checks["no_open_native_shifts"])
          validate_phone_kiosk_check!(checks["phone_clock_and_kiosk_readiness"])
          validate_fence_check!(checks["period_ownership_fence_ready"])
          validate_unique_payment_owners_check!(checks["unique_payment_owners"])
        end

        def validate_release_and_date_pinning_check!(check)
          path = "readiness_checks.release_and_date_pinning"
          require_exact_keys!(
            check,
            %w[
              passed code company_active company_operating company_practice_copy
              payroll_release_sha external_release_sha native_effective_on business_timezone
              shadow_report_sha256 shadow_report_pay_period_id shadow_exact_match_count
              shadow_explained_diff_count shadow_unexplained_diff_count
            ],
            path: path
          )
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], PINNING_CODES, "#{path}.code")
          require_boolean!(check["company_active"], "#{path}.company_active")
          require_boolean!(check["company_operating"], "#{path}.company_operating")
          require_boolean!(check["company_practice_copy"], "#{path}.company_practice_copy")
          require_pattern!(check["payroll_release_sha"], RELEASE_SHA_PATTERN, "#{path}.payroll_release_sha")
          require_pattern!(check["external_release_sha"], RELEASE_SHA_PATTERN, "#{path}.external_release_sha")
          validate_iso_date!(check["native_effective_on"], "#{path}.native_effective_on")
          unless check["business_timezone"] == BUSINESS_TIMEZONE
            raise InvalidPacketError.new("business_timezone_invalid", "#{path}.business_timezone must be #{BUSINESS_TIMEZONE}.")
          end
          require_pattern!(check["shadow_report_sha256"], SHA256_PATTERN, "#{path}.shadow_report_sha256")
          require_positive_int!(check["shadow_report_pay_period_id"], "#{path}.shadow_report_pay_period_id")
          require_non_neg_int!(check["shadow_exact_match_count"], "#{path}.shadow_exact_match_count")
          require_non_neg_int!(check["shadow_explained_diff_count"], "#{path}.shadow_explained_diff_count")
          require_non_neg_int!(check["shadow_unexplained_diff_count"], "#{path}.shadow_unexplained_diff_count")
        end

        def validate_boundary_spanning_check!(check)
          path = "readiness_checks.no_boundary_spanning_pay_periods"
          require_exact_keys!(check, %w[passed code spanning_pay_period_count spanning_pay_period_ids], path: path)
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], BOUNDARY_SPANNING_CODES, "#{path}.code")
          require_non_neg_int!(check["spanning_pay_period_count"], "#{path}.spanning_pay_period_count")
          require_int_array!(check["spanning_pay_period_ids"], "#{path}.spanning_pay_period_ids")
          unless check["spanning_pay_period_ids"].size == check["spanning_pay_period_count"]
            raise InvalidPacketError.new("count_mismatch", "#{path}.spanning_pay_period_count must equal spanning_pay_period_ids length.")
          end
        end

        def validate_open_shifts_check!(check)
          path = "readiness_checks.no_open_native_shifts"
          require_exact_keys!(check, %w[passed code open_shift_count open_shift_ids], path: path)
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], OPEN_SHIFTS_CODES, "#{path}.code")
          require_non_neg_int!(check["open_shift_count"], "#{path}.open_shift_count")
          require_int_array!(check["open_shift_ids"], "#{path}.open_shift_ids")
          unless check["open_shift_ids"].size == check["open_shift_count"]
            raise InvalidPacketError.new("count_mismatch", "#{path}.open_shift_count must equal open_shift_ids length.")
          end
        end

        def validate_phone_kiosk_check!(check)
          path = "readiness_checks.phone_clock_and_kiosk_readiness"
          require_allowed_keys!(
            check,
            required: %w[
              passed code blockers phone_clock_allowed_for_company phone_clock_switch_open
              phone_clock_module_switch_id employee_portal_enabled eligible_phone_clock_worker_count
              active_site_count usable_kiosk_device_count usable_kiosk_device_ids
              active_kiosk_worker_count kiosk_identification_mode boundary_date_unlocked
              blocking_period_lock_id cutoff_controls_switch_open verified_external_snapshot_ids
              active_external_source_count
            ],
            # Packets sealed before old PINs were counted don't have it.
            optional: %w[waiting_legacy_pin_worker_count],
            path: path
          )
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], PHONE_KIOSK_CODES, "#{path}.code")
          require_enum_array!(check["blockers"], PHONE_KIOSK_BLOCKERS, "#{path}.blockers")
          require_boolean!(check["phone_clock_allowed_for_company"], "#{path}.phone_clock_allowed_for_company")
          require_boolean!(check["phone_clock_switch_open"], "#{path}.phone_clock_switch_open")
          require_optional_positive_int!(check["phone_clock_module_switch_id"], "#{path}.phone_clock_module_switch_id")
          require_boolean!(check["employee_portal_enabled"], "#{path}.employee_portal_enabled")
          require_non_neg_int!(check["eligible_phone_clock_worker_count"], "#{path}.eligible_phone_clock_worker_count")
          require_non_neg_int!(check["active_site_count"], "#{path}.active_site_count")
          require_non_neg_int!(check["usable_kiosk_device_count"], "#{path}.usable_kiosk_device_count")
          require_int_array!(check["usable_kiosk_device_ids"], "#{path}.usable_kiosk_device_ids")
          unless check["usable_kiosk_device_ids"].size == check["usable_kiosk_device_count"]
            raise InvalidPacketError.new("count_mismatch", "#{path}.usable_kiosk_device_count must equal usable_kiosk_device_ids length.")
          end
          require_non_neg_int!(check["active_kiosk_worker_count"], "#{path}.active_kiosk_worker_count")
          if check.key?("waiting_legacy_pin_worker_count")
            require_non_neg_int!(check["waiting_legacy_pin_worker_count"], "#{path}.waiting_legacy_pin_worker_count")
          end
          require_enum!(check["kiosk_identification_mode"], KIOSK_IDENTIFICATION_MODES, "#{path}.kiosk_identification_mode")
          require_boolean!(check["boundary_date_unlocked"], "#{path}.boundary_date_unlocked")
          require_optional_positive_int!(check["blocking_period_lock_id"], "#{path}.blocking_period_lock_id")
          require_boolean!(check["cutoff_controls_switch_open"], "#{path}.cutoff_controls_switch_open")
          require_int_array!(check["verified_external_snapshot_ids"], "#{path}.verified_external_snapshot_ids")
          require_non_neg_int!(check["active_external_source_count"], "#{path}.active_external_source_count")
        end

        def validate_fence_check!(check)
          path = "readiness_checks.period_ownership_fence_ready"
          require_exact_keys!(
            check,
            %w[passed code fence_installed fence_id fence_state activation_generation fence_native_effective_on],
            path: path
          )
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], FENCE_CHECK_CODES, "#{path}.code")
          require_boolean!(check["fence_installed"], "#{path}.fence_installed")
          require_optional_positive_int!(check["fence_id"], "#{path}.fence_id")
          require_enum!(check["fence_state"], FENCE_STATES, "#{path}.fence_state") unless check["fence_state"].nil?
          unless check["activation_generation"].nil? || (check["activation_generation"].is_a?(Integer) && check["activation_generation"] >= 0)
            raise InvalidPacketError.new("activation_generation_invalid", "#{path}.activation_generation must be a non-negative integer or null.")
          end
          validate_iso_date!(check["fence_native_effective_on"], "#{path}.fence_native_effective_on") unless check["fence_native_effective_on"].nil?
        end

        def validate_unique_payment_owners_check!(check)
          path = "readiness_checks.unique_payment_owners"
          require_exact_keys!(
            check,
            %w[
              passed code total_obligations uniquely_owned_count legacy_last_payroll_count
              native_payroll_count unowned_count doubly_owned_count
              unowned_obligation_ids doubly_owned_obligation_ids
            ],
            path: path
          )
          require_boolean!(check["passed"], "#{path}.passed")
          require_enum!(check["code"], PAYMENT_OWNER_CHECK_CODES, "#{path}.code")
          %w[total_obligations uniquely_owned_count legacy_last_payroll_count native_payroll_count unowned_count doubly_owned_count].each do |field|
            require_non_neg_int!(check[field], "#{path}.#{field}")
          end
          require_obligation_id_array!(check["unowned_obligation_ids"], "#{path}.unowned_obligation_ids")
          require_obligation_id_array!(check["doubly_owned_obligation_ids"], "#{path}.doubly_owned_obligation_ids")
        end

        def validate_rehearsal_proof!(proof, effective_on:)
          unless proof.is_a?(Hash)
            raise InvalidPacketError.new("rehearsal_proof_invalid", "rehearsal_proof must be an object.")
          end

          require_allowed_keys!(
            proof,
            required: REQUIRED_REHEARSAL_PROOF_KEYS,
            optional: OPTIONAL_REHEARSAL_PROOF_KEYS,
            path: "rehearsal_proof"
          )
          require_boolean!(proof["passed"], "rehearsal_proof.passed")
          require_boolean!(proof["savepoint_rolled_back"], "rehearsal_proof.savepoint_rolled_back")
          require_enum!(proof["fence_mode"], FENCE_MODES, "rehearsal_proof.fence_mode")
          simulated_work_date = validate_rehearsal_clock!(proof, effective_on: effective_on)

          scenarios = proof["scenarios"]
          unless scenarios.is_a?(Hash)
            raise InvalidPacketError.new("scenarios_invalid", "rehearsal_proof.scenarios must be an object.")
          end
          require_exact_keys!(scenarios, REQUIRED_SCENARIO_KEYS, path: "rehearsal_proof.scenarios")

          validate_phone_kiosk_scenario!(
            scenarios["phone_and_kiosk_boundary_acceptance"],
            simulated_work_date: simulated_work_date
          )
          validate_retired_path_scenario!(scenarios["retired_external_path_refusal"])
          validate_delayed_event_scenario!(scenarios["delayed_external_event_recovery"])
          validate_duplicate_stale_scenario!(scenarios["duplicate_and_stale_request_fencing"])
          validate_obligations_scenario!(scenarios["pending_obligations_invariant"])
          validate_zero_side_effects_scenario!(scenarios["zero_persisted_side_effects"])
        end

        def validate_rehearsal_clock!(proof, effective_on:)
          unless proof.key?("clock_mode")
            if proof.key?("simulated_clock_at_utc")
              raise InvalidPacketError.new(
                "rehearsal_clock_inconsistent",
                "rehearsal_proof.simulated_clock_at_utc requires rehearsal_proof.clock_mode."
              )
            end
            return
          end

          clock_mode = proof["clock_mode"]
          require_enum!(clock_mode, CLOCK_MODES, "rehearsal_proof.clock_mode")

          simulated_at = proof["simulated_clock_at_utc"]
          if clock_mode == "simulated_boundary_clock"
            parsed = validate_utc_timestamp!(
              simulated_at,
              field: "rehearsal_proof.simulated_clock_at_utc",
              code: "simulated_clock_at_utc_invalid"
            )
            simulated_date = PayrollBusinessClock.date_for(parsed)
            if simulated_date < effective_on
              raise InvalidPacketError.new(
                "simulated_clock_at_utc_before_effective_date",
                "rehearsal_proof.simulated_clock_at_utc must be on or after native_effective_on in #{BUSINESS_TIMEZONE}."
              )
            end
            simulated_date.iso8601
          elsif proof.key?("simulated_clock_at_utc") && !simulated_at.nil?
            raise InvalidPacketError.new(
              "rehearsal_clock_inconsistent",
              "rehearsal_proof.simulated_clock_at_utc is only allowed when rehearsal_proof.clock_mode is simulated_boundary_clock."
            )
          end
        end

        def validate_phone_kiosk_scenario!(scenario, simulated_work_date: nil)
          path = "rehearsal_proof.scenarios.phone_and_kiosk_boundary_acceptance"
          require_allowed_keys!(
            scenario,
            required: %w[passed status code],
            optional: %w[work_date phone kiosk],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: PHONE_KIOSK_SCENARIO_CODES)
          validate_iso_date!(scenario["work_date"], "#{path}.work_date") unless scenario["work_date"].nil?

          if scenario.key?("phone") && !scenario["phone"].nil?
            phone = scenario["phone"]
            require_exact_keys!(
              phone,
              %w[passed status_code capture_channel employee_id work_date duplicate_replay_status duplicate_replayed conflicting_payload_status],
              path: "#{path}.phone"
            )
            require_boolean!(phone["passed"], "#{path}.phone.passed")
            require_non_neg_int!(phone["status_code"], "#{path}.phone.status_code")
            require_enum!(phone["capture_channel"], [ "phone" ], "#{path}.phone.capture_channel")
            require_positive_int!(phone["employee_id"], "#{path}.phone.employee_id")
            validate_iso_date!(phone["work_date"], "#{path}.phone.work_date")
            require_non_neg_int!(phone["duplicate_replay_status"], "#{path}.phone.duplicate_replay_status")
            require_boolean!(phone["duplicate_replayed"], "#{path}.phone.duplicate_replayed")
            require_non_neg_int!(phone["conflicting_payload_status"], "#{path}.phone.conflicting_payload_status")
          end

          if scenario.key?("kiosk") && !scenario["kiosk"].nil?
            kiosk = scenario["kiosk"]
            require_exact_keys!(
              kiosk,
              %w[passed status_code capture_channel kiosk_device_id site_id employee_id work_date duplicate_replay_status duplicate_replayed conflicting_payload_status],
              path: "#{path}.kiosk"
            )
            require_boolean!(kiosk["passed"], "#{path}.kiosk.passed")
            require_non_neg_int!(kiosk["status_code"], "#{path}.kiosk.status_code")
            require_enum!(kiosk["capture_channel"], [ "kiosk" ], "#{path}.kiosk.capture_channel")
            require_positive_int!(kiosk["kiosk_device_id"], "#{path}.kiosk.kiosk_device_id")
            require_positive_int!(kiosk["site_id"], "#{path}.kiosk.site_id")
            require_positive_int!(kiosk["employee_id"], "#{path}.kiosk.employee_id")
            validate_iso_date!(kiosk["work_date"], "#{path}.kiosk.work_date")
            require_non_neg_int!(kiosk["duplicate_replay_status"], "#{path}.kiosk.duplicate_replay_status")
            require_boolean!(kiosk["duplicate_replayed"], "#{path}.kiosk.duplicate_replayed")
            require_non_neg_int!(kiosk["conflicting_payload_status"], "#{path}.kiosk.conflicting_payload_status")
          end

          return unless simulated_work_date

          phone_work_date = scenario["phone"].is_a?(Hash) ? scenario["phone"]["work_date"] : nil
          kiosk_work_date = scenario["kiosk"].is_a?(Hash) ? scenario["kiosk"]["work_date"] : nil
          if scenario["passed"] == true
            unless scenario["work_date"] == simulated_work_date &&
                phone_work_date == simulated_work_date &&
                kiosk_work_date == simulated_work_date
              raise InvalidPacketError.new(
                "rehearsal_work_date_mismatch",
                "#{path} work_date, phone.work_date, and kiosk.work_date must match rehearsal_proof.simulated_clock_at_utc (#{simulated_work_date}) in #{BUSINESS_TIMEZONE}."
              )
            end
          else
            present_dates = [ scenario["work_date"], phone_work_date, kiosk_work_date ].compact
            if present_dates.any? { |date| date != simulated_work_date }
              raise InvalidPacketError.new(
                "rehearsal_work_date_mismatch",
                "#{path} work_date values must match rehearsal_proof.simulated_clock_at_utc (#{simulated_work_date}) in #{BUSINESS_TIMEZONE}."
              )
            end
          end
        end

        def validate_retired_path_scenario!(scenario)
          path = "rehearsal_proof.scenarios.retired_external_path_refusal"
          require_allowed_keys!(
            scenario,
            required: %w[passed status code],
            optional: %w[
              expected_refusal_code new_period_write_refused new_period_write_status
              spanning_write_refused spanning_write_status legacy_period_allowed zero_external_writes
            ],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: RETIRED_PATH_CODES)
          if scenario.key?("expected_refusal_code")
            require_enum!(scenario["expected_refusal_code"], EXTERNAL_REFUSAL_CODES, "#{path}.expected_refusal_code")
          end
          %w[new_period_write_refused spanning_write_refused legacy_period_allowed zero_external_writes].each do |field|
            require_boolean!(scenario[field], "#{path}.#{field}") if scenario.key?(field)
          end
          %w[new_period_write_status spanning_write_status].each do |field|
            require_non_neg_int!(scenario[field], "#{path}.#{field}") if scenario.key?(field)
          end
        end

        def validate_delayed_event_scenario!(scenario)
          path = "rehearsal_proof.scenarios.delayed_external_event_recovery"
          require_allowed_keys!(
            scenario,
            required: %w[passed status code],
            optional: %w[native_period_delayed_event legacy_period_delayed_event],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: DELAYED_EVENT_CODES)

          if scenario.key?("native_period_delayed_event") && !scenario["native_period_delayed_event"].nil?
            native = scenario["native_period_delayed_event"]
            require_exact_keys!(
              native,
              %w[passed status start_date end_date rejected_fail_closed status_code refusal_code zero_payroll_mutation],
              path: "#{path}.native_period_delayed_event"
            )
            require_boolean!(native["passed"], "#{path}.native_period_delayed_event.passed")
            require_enum!(native["status"], SCENARIO_STATUSES, "#{path}.native_period_delayed_event.status")
            validate_iso_date!(native["start_date"], "#{path}.native_period_delayed_event.start_date")
            validate_iso_date!(native["end_date"], "#{path}.native_period_delayed_event.end_date")
            require_boolean!(native["rejected_fail_closed"], "#{path}.native_period_delayed_event.rejected_fail_closed")
            require_non_neg_int!(native["status_code"], "#{path}.native_period_delayed_event.status_code")
            require_enum!(native["refusal_code"], EXTERNAL_REFUSAL_CODES, "#{path}.native_period_delayed_event.refusal_code")
            require_boolean!(native["zero_payroll_mutation"], "#{path}.native_period_delayed_event.zero_payroll_mutation")
          end

          if scenario.key?("legacy_period_delayed_event") && !scenario["legacy_period_delayed_event"].nil?
            legacy = scenario["legacy_period_delayed_event"]
            require_allowed_keys!(
              legacy,
              required: %w[passed status code],
              optional: %w[
                receiver_exercised start_date end_date first_delivery_created
                duplicate_delivery_replayed_idempotently conflicting_replay_status
              ],
              path: "#{path}.legacy_period_delayed_event"
            )
            validate_scenario_header!(legacy, "#{path}.legacy_period_delayed_event", allowed_codes: LEGACY_EVENT_CODES)
            %w[receiver_exercised first_delivery_created duplicate_delivery_replayed_idempotently].each do |field|
              require_boolean!(legacy[field], "#{path}.legacy_period_delayed_event.#{field}") if legacy.key?(field)
            end
            validate_iso_date!(legacy["start_date"], "#{path}.legacy_period_delayed_event.start_date") if legacy.key?("start_date")
            validate_iso_date!(legacy["end_date"], "#{path}.legacy_period_delayed_event.end_date") if legacy.key?("end_date")
            require_non_neg_int!(legacy["conflicting_replay_status"], "#{path}.legacy_period_delayed_event.conflicting_replay_status") if legacy.key?("conflicting_replay_status")
          end
        end

        def validate_duplicate_stale_scenario!(scenario)
          path = "rehearsal_proof.scenarios.duplicate_and_stale_request_fencing"
          require_allowed_keys!(
            scenario,
            required: %w[passed status code],
            optional: %w[
              activation_generation duplicate_replay_replayed conflicting_payload_status
              conflicting_payload_code stale_generation_status stale_generation_code
            ],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: DUPLICATE_STALE_SCENARIO_CODES)
          require_non_neg_int!(scenario["activation_generation"], "#{path}.activation_generation") if scenario.key?("activation_generation")
          require_boolean!(scenario["duplicate_replay_replayed"], "#{path}.duplicate_replay_replayed") if scenario.key?("duplicate_replay_replayed")
          require_non_neg_int!(scenario["conflicting_payload_status"], "#{path}.conflicting_payload_status") if scenario.key?("conflicting_payload_status")
          if scenario.key?("conflicting_payload_code")
            require_enum!(scenario["conflicting_payload_code"], TRANSITION_CONFLICT_CODES, "#{path}.conflicting_payload_code")
          end
          require_non_neg_int!(scenario["stale_generation_status"], "#{path}.stale_generation_status") if scenario.key?("stale_generation_status")
          if scenario.key?("stale_generation_code")
            require_enum!(scenario["stale_generation_code"], TRANSITION_CONFLICT_CODES, "#{path}.stale_generation_code")
          end
        end

        def validate_obligations_scenario!(scenario)
          path = "rehearsal_proof.scenarios.pending_obligations_invariant"
          require_exact_keys!(
            scenario,
            %w[passed status code uniquely_owned_count unowned_count doubly_owned_count preexisting_owners_preserved],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: OBLIGATIONS_SCENARIO_CODES)
          %w[uniquely_owned_count unowned_count doubly_owned_count].each do |field|
            require_non_neg_int!(scenario[field], "#{path}.#{field}")
          end
          require_boolean!(scenario["preexisting_owners_preserved"], "#{path}.preexisting_owners_preserved")
        end

        def validate_zero_side_effects_scenario!(scenario)
          path = "rehearsal_proof.scenarios.zero_persisted_side_effects"
          require_exact_keys!(
            scenario,
            %w[
              passed status code watched_table_count table_diff_count table_diffs
              outbound_mail_delta enqueued_job_delta transaction_depth_restored
            ],
            path: path
          )
          validate_scenario_header!(scenario, path, allowed_codes: SIDE_EFFECTS_CODES)
          %w[watched_table_count table_diff_count outbound_mail_delta enqueued_job_delta].each do |field|
            require_non_neg_int!(scenario[field], "#{path}.#{field}")
          end
          require_boolean!(scenario["transaction_depth_restored"], "#{path}.transaction_depth_restored")

          diffs = scenario["table_diffs"]
          unless diffs.is_a?(Hash)
            raise InvalidPacketError.new("table_diffs_invalid", "#{path}.table_diffs must be an object.")
          end
          unless diffs.size == scenario["table_diff_count"]
            raise InvalidPacketError.new("count_mismatch", "#{path}.table_diff_count must equal table_diffs length.")
          end
          diffs.each do |table_name, diff|
            require_enum!(table_name, WATCHED_TABLE_NAMES, "#{path}.table_diffs")
            require_exact_keys!(diff, %w[before after], path: "#{path}.table_diffs.#{table_name}")
            %w[before after].each do |side|
              require_exact_keys!(diff[side], %w[count max_id row_digest], path: "#{path}.table_diffs.#{table_name}.#{side}")
              require_non_neg_int!(diff[side]["count"], "#{path}.table_diffs.#{table_name}.#{side}.count")
              require_non_neg_int!(diff[side]["max_id"], "#{path}.table_diffs.#{table_name}.#{side}.max_id")
              require_pattern!(diff[side]["row_digest"], MD5_OR_EMPTY_PATTERN, "#{path}.table_diffs.#{table_name}.#{side}.row_digest")
            end
          end
        end

        def validate_scenario_header!(scenario, path, allowed_codes:)
          require_boolean!(scenario["passed"], "#{path}.passed")
          require_enum!(scenario["status"], SCENARIO_STATUSES, "#{path}.status")
          require_enum!(scenario["code"], allowed_codes, "#{path}.code")
        end

        def validate_payment_owners!(owners)
          unless owners.is_a?(Array)
            raise InvalidPacketError.new("payment_owners_invalid", "payment_owners must be an array.")
          end

          seen_ids = Set.new
          owners.each_with_index do |entry, index|
            path = "payment_owners[#{index}]"
            require_allowed_keys!(
              entry,
              required: %w[obligation_id obligation_type record_id owner paying_path_count paying_paths],
              optional: %w[pay_period_id amount],
              path: path
            )
            require_pattern!(entry["obligation_id"], OBLIGATION_ID_PATTERN, "#{path}.obligation_id")
            require_enum!(entry["obligation_type"], OBLIGATION_TYPES, "#{path}.obligation_type")
            require_positive_int!(entry["record_id"], "#{path}.record_id")
            unless entry["obligation_id"] == "#{entry['obligation_type']}:#{entry['record_id']}"
              raise InvalidPacketError.new("payment_owners_invalid", "#{path}.obligation_id must match obligation_type and record_id.")
            end
            require_enum!(entry["owner"], PAYMENT_OWNERS, "#{path}.owner")
            unless entry["paying_path_count"] == 1
              raise InvalidPacketError.new("payment_owner_invalid", "#{path}.paying_path_count must equal 1.")
            end
            paths = entry["paying_paths"]
            unless paths.is_a?(Array) && paths.size == 1
              raise InvalidPacketError.new("payment_owner_invalid", "#{path}.paying_paths must contain exactly one paying path.")
            end
            paths.each_with_index do |paying_path, path_idx|
              p_path = "#{path}.paying_paths[#{path_idx}]"
              require_exact_keys!(paying_path, %w[owner path_kind path_id], path: p_path)
              require_enum!(paying_path["owner"], PAYMENT_OWNERS, "#{p_path}.owner")
              unless paying_path["owner"] == entry["owner"]
                raise InvalidPacketError.new("payment_owner_contradiction", "#{p_path}.owner contradicts #{path}.owner.")
              end
              require_enum!(paying_path["path_kind"], PAYING_PATH_KINDS, "#{p_path}.path_kind")
              require_pattern!(paying_path["path_id"], PATH_ID_PATTERN, "#{p_path}.path_id")
            end
            require_optional_positive_int!(entry["pay_period_id"], "#{path}.pay_period_id") if entry.key?("pay_period_id")
            require_pattern!(entry["amount"], DECIMAL_STRING_PATTERN, "#{path}.amount") if entry.key?("amount")

            if seen_ids.include?(entry["obligation_id"])
              raise InvalidPacketError.new("duplicate_payment_owner_entry", "payment_owners contains a duplicate obligation_id.")
            end
            seen_ids << entry["obligation_id"]
          end
        end

        def reconcile_payment_owners!(owners, unique_check)
          unless unique_check["unowned_obligation_ids"].size == unique_check["unowned_count"] &&
              unique_check["doubly_owned_obligation_ids"].size == unique_check["doubly_owned_count"]
            raise InvalidPacketError.new("payment_owners_count_mismatch", "unique_payment_owners ID lists do not match declared counts.")
          end

          declared_sum = unique_check["uniquely_owned_count"] + unique_check["unowned_count"] + unique_check["doubly_owned_count"]
          unless declared_sum == unique_check["total_obligations"]
            raise InvalidPacketError.new("payment_owners_count_mismatch", "unique_payment_owners counts do not sum to total_obligations.")
          end

          unless owners.size == unique_check["uniquely_owned_count"]
            raise InvalidPacketError.new("payment_owners_count_mismatch", "payment_owners length does not match uniquely_owned_count.")
          end

          actual_legacy = owners.count { |entry| entry["owner"] == "legacy_last_payroll" }
          actual_native = owners.count { |entry| entry["owner"] == "native_payroll" }
          unless actual_legacy == unique_check["legacy_last_payroll_count"] &&
              actual_native == unique_check["native_payroll_count"]
            raise InvalidPacketError.new("payment_owners_count_mismatch", "payment_owners split does not match declared legacy/native counts.")
          end

          if unique_check["passed"] == true &&
              (unique_check["unowned_count"] != 0 || unique_check["doubly_owned_count"] != 0 || owners.size != unique_check["total_obligations"])
            raise InvalidPacketError.new("payment_owners_count_mismatch", "unique_payment_owners cannot pass with unowned, doubly-owned, or missing payment_owners entries.")
          end
        end

        def validate_live_activation_ready_consistency!(body)
          return unless body["live_activation_ready"] == true

          checks = body["readiness_checks"]
          proof = body["rehearsal_proof"]
          scenarios = proof["scenarios"]
          effective_date = Date.iso8601(body["native_effective_on"])

          pinning = checks["release_and_date_pinning"]
          spanning = checks["no_boundary_spanning_pay_periods"]
          shifts = checks["no_open_native_shifts"]
          clock_ready = checks["phone_clock_and_kiosk_readiness"]
          fence_check = checks["period_ownership_fence_ready"]
          owners_check = checks["unique_payment_owners"]

          pinning_ok = pinning["passed"] == true &&
            pinning["code"] == "ok" &&
            pinning["company_active"] == true &&
            pinning["company_operating"] == true &&
            pinning["company_practice_copy"] == false &&
            pinning["payroll_release_sha"] == body["payroll_release_sha"] &&
            pinning["external_release_sha"] == body["external_release_sha"] &&
            pinning["native_effective_on"] == body["native_effective_on"] &&
            pinning["shadow_report_sha256"] == body["shadow_report_sha256"] &&
            pinning["shadow_unexplained_diff_count"] == 0

          boundary_ok = spanning["passed"] == true && spanning["spanning_pay_period_count"] == 0 &&
            shifts["passed"] == true && shifts["open_shift_count"] == 0

          clock_ready_ok = clock_ready["passed"] == true &&
            clock_ready["blockers"].empty? &&
            clock_ready["phone_clock_allowed_for_company"] == true &&
            clock_ready["phone_clock_switch_open"] == true &&
            clock_ready["employee_portal_enabled"] == true &&
            clock_ready["boundary_date_unlocked"] == true &&
            clock_ready["eligible_phone_clock_worker_count"].positive? &&
            clock_ready["active_site_count"].positive? &&
            clock_ready["usable_kiosk_device_count"].positive? &&
            (clock_ready["active_kiosk_worker_count"].positive? ||
              # An old PIN signs a worker in only where the tablet asks for a PIN alone.
              (clock_ready["kiosk_identification_mode"] == "pin_only" && clock_ready["waiting_legacy_pin_worker_count"].to_i.positive?))

          fence_ok = fence_check["passed"] == true &&
            fence_check["fence_installed"] == true &&
            fence_check["fence_state"] == "native_active" &&
            fence_check["activation_generation"].is_a?(Integer) &&
            fence_check["activation_generation"].positive? &&
            fence_check["fence_native_effective_on"] == body["native_effective_on"]

          owners_ok = owners_check["passed"] == true &&
            owners_check["unowned_count"] == 0 &&
            owners_check["doubly_owned_count"] == 0

          phone_kiosk = scenarios["phone_and_kiosk_boundary_acceptance"]
          phone = phone_kiosk["phone"]
          kiosk = phone_kiosk["kiosk"]
          simulated_date_ok = if proof["clock_mode"] == "simulated_boundary_clock"
            expected_sim_date = PayrollBusinessClock.date_for(Time.iso8601(proof["simulated_clock_at_utc"])).iso8601
            phone_kiosk["work_date"] == expected_sim_date &&
              phone.is_a?(Hash) && phone["work_date"] == expected_sim_date &&
              kiosk.is_a?(Hash) && kiosk["work_date"] == expected_sim_date
          else
            true
          end
          phone_kiosk_ok = phone_kiosk["passed"] == true && phone_kiosk["status"] == "passed" &&
            simulated_date_ok &&
            phone.is_a?(Hash) && phone["passed"] == true && phone["status_code"] == 201 &&
            SUCCESSFUL_REPLAY_STATUSES.include?(phone["duplicate_replay_status"]) &&
            phone["duplicate_replayed"] == true && phone["conflicting_payload_status"] == 409 &&
            Date.iso8601(phone["work_date"]) >= effective_date &&
            kiosk.is_a?(Hash) && kiosk["passed"] == true && kiosk["status_code"] == 201 &&
            SUCCESSFUL_REPLAY_STATUSES.include?(kiosk["duplicate_replay_status"]) &&
            kiosk["duplicate_replayed"] == true && kiosk["conflicting_payload_status"] == 409 &&
            Date.iso8601(kiosk["work_date"]) >= effective_date

          retired = scenarios["retired_external_path_refusal"]
          retired_ok = retired["passed"] == true && retired["status"] == "passed" &&
            retired["expected_refusal_code"] == "period_owned_by_native_timekeeping" &&
            retired["new_period_write_refused"] == true && retired["new_period_write_status"] == 409 &&
            retired["spanning_write_refused"] == true && retired["spanning_write_status"] == 409 &&
            retired["legacy_period_allowed"] == true && retired["zero_external_writes"] == true

          delayed = scenarios["delayed_external_event_recovery"]
          native_ev = delayed["native_period_delayed_event"]
          legacy_ev = delayed["legacy_period_delayed_event"]
          delayed_ok = delayed["passed"] == true && delayed["status"] == "passed" &&
            native_ev.is_a?(Hash) && native_ev["passed"] == true && native_ev["status"] == "passed" &&
            native_ev["rejected_fail_closed"] == true && native_ev["status_code"] == 409 &&
            native_ev["refusal_code"] == "period_owned_by_native_timekeeping" &&
            native_ev["zero_payroll_mutation"] == true &&
            legacy_ev.is_a?(Hash) && legacy_ev["passed"] == true && legacy_ev["status"] == "passed" &&
            legacy_ev["receiver_exercised"] == true && legacy_ev["first_delivery_created"] == true &&
            legacy_ev["duplicate_delivery_replayed_idempotently"] == true &&
            legacy_ev["conflicting_replay_status"] == 409

          dup_stale = scenarios["duplicate_and_stale_request_fencing"]
          dup_stale_ok = dup_stale["passed"] == true && dup_stale["status"] == "passed" &&
            dup_stale["activation_generation"].is_a?(Integer) && dup_stale["activation_generation"].positive? &&
            dup_stale["duplicate_replay_replayed"] == true &&
            dup_stale["conflicting_payload_status"] == 409 &&
            dup_stale["stale_generation_status"] == 409 &&
            dup_stale["stale_generation_code"] == "stale_fence_generation"

          obligations_sc = scenarios["pending_obligations_invariant"]
          obligations_ok = obligations_sc["passed"] == true && obligations_sc["status"] == "passed" &&
            obligations_sc["unowned_count"] == 0 && obligations_sc["doubly_owned_count"] == 0 &&
            obligations_sc["preexisting_owners_preserved"] == true

          side_effects = scenarios["zero_persisted_side_effects"]
          rollback_ok = proof["savepoint_rolled_back"] == true &&
            side_effects["passed"] == true && side_effects["status"] == "passed" &&
            side_effects["table_diff_count"] == 0 && side_effects["table_diffs"].empty? &&
            side_effects["outbound_mail_delta"] == 0 && side_effects["enqueued_job_delta"] == 0 &&
            side_effects["transaction_depth_restored"] == true

          unless pinning_ok && boundary_ok && clock_ready_ok && fence_ok && owners_ok &&
              proof["fence_mode"] == "live_p3_16_fence" && proof["passed"] == true &&
              phone_kiosk_ok && retired_ok && delayed_ok && dup_stale_ok && obligations_ok && rollback_ok
            raise InvalidPacketError.new(
              "live_activation_ready_inconsistent",
              "live_activation_ready cannot be true unless all readiness gates, live p3.16 native_active fence, all nested rehearsal outcomes, shadow unexplained_diff == 0, and clean savepoint rollback passed."
            )
          end
        end

        def require_exact_keys!(hash, allowed, path:)
          unless hash.is_a?(Hash)
            raise InvalidPacketError.new("schema_invalid", "#{path} must be a JSON object.")
          end

          missing = allowed - hash.keys
          extra = hash.keys - allowed
          return if missing.empty? && extra.empty?

          raise InvalidPacketError.new(
            "packet_keys_invalid",
            "#{path} keys do not match strict contract allowlist.",
            details: { path: path, missing: missing.sort, extra: extra.sort }
          )
        end

        def require_allowed_keys!(hash, required:, optional:, path:)
          unless hash.is_a?(Hash)
            raise InvalidPacketError.new("schema_invalid", "#{path} must be a JSON object.")
          end

          missing = required - hash.keys
          extra = hash.keys - (required + optional)
          return if missing.empty? && extra.empty?

          raise InvalidPacketError.new(
            "packet_keys_invalid",
            "#{path} keys do not match strict contract allowlist.",
            details: { path: path, missing: missing.sort, extra: extra.sort }
          )
        end

        def require_boolean!(value, field)
          return if value == true || value == false

          raise InvalidPacketError.new("field_invalid", "#{field} must be a boolean.")
        end

        def require_positive_int!(value, field)
          return if value.is_a?(Integer) && value.positive?

          raise InvalidPacketError.new("field_invalid", "#{field} must be a positive integer.")
        end

        def require_optional_positive_int!(value, field)
          return if value.nil? || (value.is_a?(Integer) && value.positive?)

          raise InvalidPacketError.new("field_invalid", "#{field} must be a positive integer or null.")
        end

        def require_non_neg_int!(value, field)
          return if value.is_a?(Integer) && value >= 0

          raise InvalidPacketError.new("field_invalid", "#{field} must be a non-negative integer.")
        end

        def require_int_array!(value, field)
          return if value.is_a?(Array) && value.all? { |item| item.is_a?(Integer) && item.positive? }

          raise InvalidPacketError.new("field_invalid", "#{field} must be an array of positive integers.")
        end

        def require_enum!(value, allowlist, field)
          return if value.is_a?(String) && allowlist.include?(value)

          raise InvalidPacketError.new("field_enum_invalid", "#{field} must be one of the closed-vocabulary allowlisted values.")
        end

        def require_enum_array!(value, allowlist, field)
          return if value.is_a?(Array) && value.all? { |item| item.is_a?(String) && allowlist.include?(item) }

          raise InvalidPacketError.new("field_enum_invalid", "#{field} must be an array of allowlisted codes.")
        end

        def require_obligation_id_array!(value, field)
          return if value.is_a?(Array) && value.all? { |item| item.is_a?(String) && item.match?(OBLIGATION_ID_PATTERN) }

          raise InvalidPacketError.new("field_invalid", "#{field} must be an array of obligation IDs.")
        end

        def require_pattern!(value, pattern, field)
          return if value.is_a?(String) && value.match?(pattern)

          raise InvalidPacketError.new("#{field}_invalid", "#{field} has an invalid format.")
        end

        def validate_iso_date!(value, field)
          unless value.is_a?(String) && value.match?(ISO_DATE_PATTERN)
            raise InvalidPacketError.new("date_invalid", "#{field} must be YYYY-MM-DD.")
          end

          Date.iso8601(value)
        rescue Date::Error
          raise InvalidPacketError.new("date_invalid", "#{field} must be a valid calendar date.")
        end

        def validate_utc_timestamp!(value, field: "recorded_at_utc", code: "#{field}_invalid")
          match = value.is_a?(String) ? value.match(UTC_TIMESTAMP_PATTERN) : nil
          unless match
            raise InvalidPacketError.new(code, "#{field} must be an ISO-8601 UTC timestamp.")
          end

          date_str, hour_str, minute_str, second_str = match.captures
          Date.iso8601(date_str)
          unless (0..23).cover?(hour_str.to_i) && (0..59).cover?(minute_str.to_i) && (0..59).cover?(second_str.to_i)
            raise InvalidPacketError.new(code, "#{field} contains out-of-range time components.")
          end

          Time.iso8601(value)
        rescue ArgumentError, Date::Error
          raise InvalidPacketError.new(code, "#{field} must be a valid ISO-8601 UTC timestamp.")
        end

        def normalize_payment_owners(owners)
          unless owners.is_a?(Array)
            raise InvalidPacketError.new("payment_owners_invalid", "payment_owners must be an array.")
          end

          prepared = owners.map { |entry| stringify_and_prepare(entry, 0) }
          prepared.sort_by { |entry| entry.is_a?(Hash) ? entry["obligation_id"].to_s.b : "".b }
        end

        def format_date(value)
          return value.iso8601 if value.is_a?(Date)

          value
        end

        def format_utc_timestamp(value)
          return value.utc.iso8601 if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

          value
        end

        def stringify_and_prepare(value, depth)
          if depth > MAX_DEPTH
            raise InvalidPacketError.new("packet_too_deep", "Packet nesting is deeper than #{MAX_DEPTH} levels.")
          end

          case value
          when Hash
            value.each_with_object({}) do |(key, item), result|
              result[key.to_s] = stringify_and_prepare(item, depth + 1)
            end
          when Array
            value.map { |item| stringify_and_prepare(item, depth + 1) }
          when BigDecimal
            value.to_s("F")
          when Date
            value.iso8601
          when Time, ActiveSupport::TimeWithZone
            value.utc.iso8601
          when Float
            raise InvalidPacketError.new("packet_float_refused", "Decimal totals must be BigDecimal or strings, never floats.")
          when String, Integer, true, false, nil
            value
          else
            raise InvalidPacketError.new("packet_value_invalid", "Unsupported value class #{value.class.name} in activation evidence packet.")
          end
        end

        def normalize_strict(value, depth)
          if depth > MAX_DEPTH
            raise InvalidPacketError.new("packet_too_deep", "Packet nesting is deeper than #{MAX_DEPTH} levels.")
          end

          case value
          when Hash
            unless value.keys.all?(String)
              raise InvalidPacketError.new("packet_keys_invalid", "Packet object keys must be strings.")
            end
            value.sort_by { |key, _| key.b }.to_h { |key, item| [ valid_string!(key), normalize_strict(item, depth + 1) ] }
          when Array
            value.map { |item| normalize_strict(item, depth + 1) }
          when String
            valid_string!(value)
          when Integer, true, false, nil
            value
          when Float
            raise InvalidPacketError.new("packet_float_refused", "Decimal totals must be strings, never floats.")
          else
            raise InvalidPacketError.new("packet_value_invalid", "Packet values must be JSON primitives, arrays, or objects.")
          end
        end

        def valid_string!(value)
          string = if value.encoding == Encoding::UTF_8
            value
          elsif value.ascii_only?
            value.dup.force_encoding(Encoding::UTF_8)
          end
          unless string&.valid_encoding?
            raise InvalidPacketError.new("packet_encoding_invalid", "Packet strings must be valid UTF-8.")
          end

          string
        end
      end
    end
  end
end
