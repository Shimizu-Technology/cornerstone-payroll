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
    # - Strict nested allowlist schema: unknown keys (including arbitrary
    #   `token` fields) and free-text strings are refused in both `build` and
    #   `verify!`.
    # - `live_activation_ready: true` is refused unless every readiness check
    #   passed, the p3.16 fence is installed in `native_active`, rehearsal ran
    #   in `live_p3_16_fence` mode, savepoint rolled back with zero diffs, and
    #   every rehearsal scenario passed.
    class ActivationEvidencePacket
      CONTRACT = "cornerstone.timekeeping.boundary_activation_evidence"
      CONTRACT_VERSION = 1
      BUSINESS_TIMEZONE = PayrollBusinessClock::TIME_ZONE
      PAYMENT_OWNERS = %w[legacy_last_payroll native_payroll].freeze
      FENCE_STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
      FENCE_MODES = %w[live_p3_16_fence blocked_pending_p3_16_fence].freeze
      SCENARIO_STATUSES = %w[passed failed blocked_pending_p3_16_fence blocked_no_active_aire_source].freeze
      OBLIGATION_TYPES = %w[
        pay_period payroll_item_check non_employee_check late_correction_disposition late_hours_run
      ].freeze

      RELEASE_SHA_PATTERN = /\A[0-9a-f]{40}\z/
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      ISO_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
      UTC_TIMESTAMP_PATTERN = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\z/
      SLUG_PATTERN = /\A[a-z][a-z0-9_]{0,63}\z/
      OBLIGATION_ID_PATTERN = /\A[a-z_]+:[1-9]\d{0,18}\z/
      PATH_ID_PATTERN = /\A[a-z0-9_:-]{1,96}\z/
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

        # Verifies structure, strict nested allowlist schema, pinned fields,
        # zero-PII invariants, unique payment owners, live_activation_ready
        # consistency, and canonical SHA-256 seal. Raises on tampering or any
        # contract violation; returns true when intact.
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
          validate_body!(body)

          expected_sha = compute_sha256(body)
          unless ActiveSupport::SecurityUtils.secure_compare(expected_sha, declared_sha)
            raise TamperError.new(
              "packet_tampered",
              "Activation evidence packet checksum mismatch.",
              details: { expected_sha256: expected_sha, declared_sha256: declared_sha }
            )
          end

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

          # Check PII/secret keys and leaked patterns first so PII violations
          # always surface cleanly as PiiViolationError.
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
          validate_iso_date!(body["native_effective_on"], "native_effective_on")

          unless body["business_timezone"] == BUSINESS_TIMEZONE
            raise InvalidPacketError.new("business_timezone_invalid", "business_timezone must be #{BUSINESS_TIMEZONE}.")
          end

          validate_utc_timestamp!(body["recorded_at_utc"])
          require_pattern!(body["shadow_report_sha256"], SHA256_PATTERN, "shadow_report_sha256")
          require_boolean!(body["live_activation_ready"], "live_activation_ready")

          validate_readiness_checks!(body["readiness_checks"])
          validate_rehearsal_proof!(body["rehearsal_proof"])
          validate_payment_owners!(body["payment_owners"])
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
          require_slug!(check["code"], "#{path}.code")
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
          require_slug!(check["code"], "#{path}.code")
          require_non_neg_int!(check["spanning_pay_period_count"], "#{path}.spanning_pay_period_count")
          require_int_array!(check["spanning_pay_period_ids"], "#{path}.spanning_pay_period_ids")
        end

        def validate_open_shifts_check!(check)
          path = "readiness_checks.no_open_native_shifts"
          require_exact_keys!(check, %w[passed code open_shift_count open_shift_ids], path: path)
          require_boolean!(check["passed"], "#{path}.passed")
          require_slug!(check["code"], "#{path}.code")
          require_non_neg_int!(check["open_shift_count"], "#{path}.open_shift_count")
          require_int_array!(check["open_shift_ids"], "#{path}.open_shift_ids")
        end

        def validate_phone_kiosk_check!(check)
          path = "readiness_checks.phone_clock_and_kiosk_readiness"
          require_exact_keys!(
            check,
            %w[
              passed code blockers phone_clock_allowed_for_company phone_clock_switch_open
              phone_clock_module_switch_id employee_portal_enabled eligible_phone_clock_worker_count
              active_site_count usable_kiosk_device_count usable_kiosk_device_ids
              active_kiosk_worker_count kiosk_identification_mode boundary_date_unlocked
              blocking_period_lock_id cutoff_controls_switch_open verified_external_snapshot_ids
              active_external_source_count
            ],
            path: path
          )
          require_boolean!(check["passed"], "#{path}.passed")
          require_slug!(check["code"], "#{path}.code")
          require_slug_array!(check["blockers"], "#{path}.blockers")
          require_boolean!(check["phone_clock_allowed_for_company"], "#{path}.phone_clock_allowed_for_company")
          require_boolean!(check["phone_clock_switch_open"], "#{path}.phone_clock_switch_open")
          require_optional_positive_int!(check["phone_clock_module_switch_id"], "#{path}.phone_clock_module_switch_id")
          require_boolean!(check["employee_portal_enabled"], "#{path}.employee_portal_enabled")
          require_non_neg_int!(check["eligible_phone_clock_worker_count"], "#{path}.eligible_phone_clock_worker_count")
          require_non_neg_int!(check["active_site_count"], "#{path}.active_site_count")
          require_non_neg_int!(check["usable_kiosk_device_count"], "#{path}.usable_kiosk_device_count")
          require_int_array!(check["usable_kiosk_device_ids"], "#{path}.usable_kiosk_device_ids")
          require_non_neg_int!(check["active_kiosk_worker_count"], "#{path}.active_kiosk_worker_count")
          require_slug!(check["kiosk_identification_mode"], "#{path}.kiosk_identification_mode")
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
          require_slug!(check["code"], "#{path}.code")
          require_boolean!(check["fence_installed"], "#{path}.fence_installed")
          require_optional_positive_int!(check["fence_id"], "#{path}.fence_id")
          unless check["fence_state"].nil? || FENCE_STATES.include?(check["fence_state"])
            raise InvalidPacketError.new("fence_state_invalid", "#{path}.fence_state is invalid.")
          end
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
          require_slug!(check["code"], "#{path}.code")
          %w[total_obligations uniquely_owned_count legacy_last_payroll_count native_payroll_count unowned_count doubly_owned_count].each do |field|
            require_non_neg_int!(check[field], "#{path}.#{field}")
          end
          require_obligation_id_array!(check["unowned_obligation_ids"], "#{path}.unowned_obligation_ids")
          require_obligation_id_array!(check["doubly_owned_obligation_ids"], "#{path}.doubly_owned_obligation_ids")
        end

        def validate_rehearsal_proof!(proof)
          unless proof.is_a?(Hash)
            raise InvalidPacketError.new("rehearsal_proof_invalid", "rehearsal_proof must be an object.")
          end

          require_exact_keys!(proof, REQUIRED_REHEARSAL_PROOF_KEYS, path: "rehearsal_proof")
          require_boolean!(proof["passed"], "rehearsal_proof.passed")
          require_boolean!(proof["savepoint_rolled_back"], "rehearsal_proof.savepoint_rolled_back")
          unless FENCE_MODES.include?(proof["fence_mode"])
            raise InvalidPacketError.new("fence_mode_invalid", "rehearsal_proof.fence_mode is unsupported.")
          end

          scenarios = proof["scenarios"]
          unless scenarios.is_a?(Hash)
            raise InvalidPacketError.new("scenarios_invalid", "rehearsal_proof.scenarios must be an object.")
          end
          require_exact_keys!(scenarios, REQUIRED_SCENARIO_KEYS, path: "rehearsal_proof.scenarios")

          validate_phone_kiosk_scenario!(scenarios["phone_and_kiosk_boundary_acceptance"])
          validate_retired_path_scenario!(scenarios["retired_external_path_refusal"])
          validate_delayed_event_scenario!(scenarios["delayed_external_event_recovery"])
          validate_duplicate_stale_scenario!(scenarios["duplicate_and_stale_request_fencing"])
          validate_obligations_scenario!(scenarios["pending_obligations_invariant"])
          validate_zero_side_effects_scenario!(scenarios["zero_persisted_side_effects"])
        end

        def validate_phone_kiosk_scenario!(scenario)
          path = "rehearsal_proof.scenarios.phone_and_kiosk_boundary_acceptance"
          require_allowed_keys!(
            scenario,
            required: %w[passed status code],
            optional: %w[work_date phone kiosk],
            path: path
          )
          validate_scenario_header!(scenario, path)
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
            require_slug!(phone["capture_channel"], "#{path}.phone.capture_channel")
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
            require_slug!(kiosk["capture_channel"], "#{path}.kiosk.capture_channel")
            require_positive_int!(kiosk["kiosk_device_id"], "#{path}.kiosk.kiosk_device_id")
            require_positive_int!(kiosk["site_id"], "#{path}.kiosk.site_id")
            require_positive_int!(kiosk["employee_id"], "#{path}.kiosk.employee_id")
            validate_iso_date!(kiosk["work_date"], "#{path}.kiosk.work_date")
            require_non_neg_int!(kiosk["duplicate_replay_status"], "#{path}.kiosk.duplicate_replay_status")
            require_boolean!(kiosk["duplicate_replayed"], "#{path}.kiosk.duplicate_replayed")
            require_non_neg_int!(kiosk["conflicting_payload_status"], "#{path}.kiosk.conflicting_payload_status")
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
          validate_scenario_header!(scenario, path)
          require_slug!(scenario["expected_refusal_code"], "#{path}.expected_refusal_code") unless scenario["expected_refusal_code"].nil?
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
          validate_scenario_header!(scenario, path)

          if scenario.key?("native_period_delayed_event") && !scenario["native_period_delayed_event"].nil?
            native = scenario["native_period_delayed_event"]
            require_exact_keys!(
              native,
              %w[passed status start_date end_date rejected_fail_closed status_code refusal_code zero_payroll_mutation],
              path: "#{path}.native_period_delayed_event"
            )
            require_boolean!(native["passed"], "#{path}.native_period_delayed_event.passed")
            require_scenario_status!(native["status"], "#{path}.native_period_delayed_event.status")
            validate_iso_date!(native["start_date"], "#{path}.native_period_delayed_event.start_date")
            validate_iso_date!(native["end_date"], "#{path}.native_period_delayed_event.end_date")
            require_boolean!(native["rejected_fail_closed"], "#{path}.native_period_delayed_event.rejected_fail_closed")
            require_non_neg_int!(native["status_code"], "#{path}.native_period_delayed_event.status_code")
            require_slug!(native["refusal_code"], "#{path}.native_period_delayed_event.refusal_code")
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
            validate_scenario_header!(legacy, "#{path}.legacy_period_delayed_event")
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
          validate_scenario_header!(scenario, path)
          require_non_neg_int!(scenario["activation_generation"], "#{path}.activation_generation") if scenario.key?("activation_generation")
          require_boolean!(scenario["duplicate_replay_replayed"], "#{path}.duplicate_replay_replayed") if scenario.key?("duplicate_replay_replayed")
          require_non_neg_int!(scenario["conflicting_payload_status"], "#{path}.conflicting_payload_status") if scenario.key?("conflicting_payload_status")
          require_slug!(scenario["conflicting_payload_code"], "#{path}.conflicting_payload_code") if scenario.key?("conflicting_payload_code")
          require_non_neg_int!(scenario["stale_generation_status"], "#{path}.stale_generation_status") if scenario.key?("stale_generation_status")
          require_slug!(scenario["stale_generation_code"], "#{path}.stale_generation_code") if scenario.key?("stale_generation_code")
        end

        def validate_obligations_scenario!(scenario)
          path = "rehearsal_proof.scenarios.pending_obligations_invariant"
          require_exact_keys!(
            scenario,
            %w[passed status code uniquely_owned_count unowned_count doubly_owned_count preexisting_owners_preserved],
            path: path
          )
          validate_scenario_header!(scenario, path)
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
          validate_scenario_header!(scenario, path)
          %w[watched_table_count table_diff_count outbound_mail_delta enqueued_job_delta].each do |field|
            require_non_neg_int!(scenario[field], "#{path}.#{field}")
          end
          require_boolean!(scenario["transaction_depth_restored"], "#{path}.transaction_depth_restored")

          diffs = scenario["table_diffs"]
          unless diffs.is_a?(Hash)
            raise InvalidPacketError.new("table_diffs_invalid", "#{path}.table_diffs must be an object.")
          end
          diffs.each do |table_name, diff|
            require_slug!(table_name, "#{path}.table_diffs")
            require_exact_keys!(diff, %w[before after], path: "#{path}.table_diffs.#{table_name}")
            %w[before after].each do |side|
              require_exact_keys!(diff[side], %w[count max_id row_digest], path: "#{path}.table_diffs.#{table_name}.#{side}")
              require_non_neg_int!(diff[side]["count"], "#{path}.table_diffs.#{table_name}.#{side}.count")
              require_non_neg_int!(diff[side]["max_id"], "#{path}.table_diffs.#{table_name}.#{side}.max_id")
              require_pattern!(diff[side]["row_digest"], MD5_OR_EMPTY_PATTERN, "#{path}.table_diffs.#{table_name}.#{side}.row_digest")
            end
          end
        end

        def validate_scenario_header!(scenario, path)
          require_boolean!(scenario["passed"], "#{path}.passed")
          require_scenario_status!(scenario["status"], "#{path}.status")
          require_slug!(scenario["code"], "#{path}.code")
        end

        def validate_live_activation_ready_consistency!(body)
          return unless body["live_activation_ready"] == true

          checks = body["readiness_checks"]
          proof = body["rehearsal_proof"]
          scenarios = proof["scenarios"]
          fence_check = checks["period_ownership_fence_ready"]
          side_effects = scenarios["zero_persisted_side_effects"]

          checks_ok = checks.values.all? { |check| check["passed"] == true }
          fence_live = fence_check["fence_installed"] == true &&
            fence_check["fence_state"] == "native_active" &&
            fence_check["activation_generation"].is_a?(Integer) &&
            fence_check["activation_generation"].positive?
          scenarios_ok = scenarios.values.all? { |sc| sc["passed"] == true && sc["status"] == "passed" }
          rollback_ok = proof["savepoint_rolled_back"] == true &&
            side_effects["table_diff_count"] == 0 &&
            side_effects["outbound_mail_delta"] == 0 &&
            side_effects["enqueued_job_delta"] == 0 &&
            side_effects["transaction_depth_restored"] == true

          unless checks_ok && fence_live && proof["fence_mode"] == "live_p3_16_fence" &&
              proof["passed"] == true && scenarios_ok && rollback_ok
            raise InvalidPacketError.new(
              "live_activation_ready_inconsistent",
              "live_activation_ready cannot be true unless all readiness gates, live p3.16 native_active fence, all rehearsal scenarios, and clean savepoint rollback passed."
            )
          end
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
            unless OBLIGATION_TYPES.include?(entry["obligation_type"])
              raise InvalidPacketError.new("payment_owners_invalid", "#{path}.obligation_type is unsupported.")
            end
            require_positive_int!(entry["record_id"], "#{path}.record_id")
            unless PAYMENT_OWNERS.include?(entry["owner"])
              raise InvalidPacketError.new("payment_owner_invalid", "#{path}.owner must record a single valid payment owner.")
            end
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
              unless PAYMENT_OWNERS.include?(paying_path["owner"])
                raise InvalidPacketError.new("payment_owner_invalid", "#{p_path}.owner is invalid.")
              end
              require_slug!(paying_path["path_kind"], "#{p_path}.path_kind")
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

        def require_slug!(value, field)
          return if value.is_a?(String) && value.match?(SLUG_PATTERN)

          raise InvalidPacketError.new("field_invalid", "#{field} must be a closed-vocabulary snake_case code.")
        end

        def require_slug_array!(value, field)
          return if value.is_a?(Array) && value.all? { |item| item.is_a?(String) && item.match?(SLUG_PATTERN) }

          raise InvalidPacketError.new("field_invalid", "#{field} must be an array of snake_case codes.")
        end

        def require_obligation_id_array!(value, field)
          return if value.is_a?(Array) && value.all? { |item| item.is_a?(String) && item.match?(OBLIGATION_ID_PATTERN) }

          raise InvalidPacketError.new("field_invalid", "#{field} must be an array of obligation IDs.")
        end

        def require_scenario_status!(value, field)
          return if SCENARIO_STATUSES.include?(value)

          raise InvalidPacketError.new("field_invalid", "#{field} must be a supported scenario status.")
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

        def validate_utc_timestamp!(value)
          unless value.is_a?(String) && value.match?(UTC_TIMESTAMP_PATTERN)
            raise InvalidPacketError.new("recorded_at_utc_invalid", "recorded_at_utc must be an ISO-8601 UTC timestamp.")
          end

          Time.iso8601(value)
        rescue ArgumentError
          raise InvalidPacketError.new("recorded_at_utc_invalid", "recorded_at_utc must be a valid ISO-8601 UTC timestamp.")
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
