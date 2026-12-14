# frozen_string_literal: true

require "bigdecimal"
require "date"
require "digest"
require "json"
require "time"

module Timekeeping
  module Cutover
    # Canonicalizes, validates, seals, and tamper-checks the zero-PII clock
    # boundary activation evidence packet (Phase 4 slice p4.03 / #894).
    #
    # Canonical JSON matches ExternalWorkforceHistory::Contract:
    # - Object keys are strings sorted by UTF-8 byte order.
    # - No insignificant whitespace; valid UTF-8 strings only.
    # - Floats are refused so decimal amounts stay exact BigDecimal strings.
    # - Any credential/secret or PII key or leaked email/SSN value is refused
    #   fail-closed before sealing and during verification.
    class ActivationEvidencePacket
      CONTRACT = "cornerstone.timekeeping.boundary_activation_evidence"
      CONTRACT_VERSION = 1
      BUSINESS_TIMEZONE = PayrollBusinessClock::TIME_ZONE
      PAYMENT_OWNERS = %w[legacy_last_payroll native_payroll].freeze

      RELEASE_SHA_PATTERN = /\A[0-9a-f]{40}\z/
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      ISO_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
      UTC_TIMESTAMP_PATTERN = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\z/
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

      # Strictly refuse PII-bearing keys at any depth (in addition to
      # ExternalWorkforceHistory::Contract.forbidden_key? for secrets/SSN/bank).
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
          kiosk_pin|worker_pin|raw_pin|worker_code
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

        # Verifies structure, pinned fields, zero-PII invariants, unique payment
        # owners, and the canonical SHA-256 seal. Raises on any tampering or
        # contract violation; returns true when intact.
        def verify!(packet)
          parsed = parse_packet!(packet)
          unless parsed.is_a?(Hash)
            raise InvalidPacketError.new("packet_invalid", "Activation evidence packet must be a JSON object.")
          end

          missing = REQUIRED_PACKET_KEYS - parsed.keys
          extra = parsed.keys - REQUIRED_PACKET_KEYS
          if missing.any? || extra.any?
            raise InvalidPacketError.new(
              "packet_keys_invalid",
              "Activation evidence packet keys do not match contract.",
              details: { missing: missing.sort, extra: extra.sort }
            )
          end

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
          unless body["contract"] == CONTRACT && body["contract_version"] == CONTRACT_VERSION
            raise InvalidPacketError.new("contract_unsupported", "Unsupported activation evidence packet contract.")
          end

          company_id = body["company_id"]
          unless company_id.is_a?(Integer) && company_id.positive?
            raise InvalidPacketError.new("company_id_invalid", "company_id must be a positive integer.")
          end

          unless body["payroll_release_sha"].is_a?(String) && body["payroll_release_sha"].match?(RELEASE_SHA_PATTERN)
            raise InvalidPacketError.new("payroll_release_sha_invalid", "payroll_release_sha must be a 40-character lowercase hex SHA.")
          end

          unless body["external_release_sha"].is_a?(String) && body["external_release_sha"].match?(RELEASE_SHA_PATTERN)
            raise InvalidPacketError.new("external_release_sha_invalid", "external_release_sha must be a 40-character lowercase hex SHA.")
          end

          validate_iso_date!(body["native_effective_on"])

          unless body["business_timezone"] == BUSINESS_TIMEZONE
            raise InvalidPacketError.new("business_timezone_invalid", "business_timezone must be #{BUSINESS_TIMEZONE}.")
          end

          validate_utc_timestamp!(body["recorded_at_utc"])

          unless body["shadow_report_sha256"].is_a?(String) && body["shadow_report_sha256"].match?(SHA256_PATTERN)
            raise InvalidPacketError.new("shadow_report_sha256_invalid", "shadow_report_sha256 must be 64 lowercase hex characters.")
          end

          unless body["live_activation_ready"] == true || body["live_activation_ready"] == false
            raise InvalidPacketError.new("live_activation_ready_invalid", "live_activation_ready must be a boolean.")
          end

          unless body["readiness_checks"].is_a?(Hash) && body["readiness_checks"].any?
            raise InvalidPacketError.new("readiness_checks_invalid", "readiness_checks must be a non-empty object.")
          end

          unless body["rehearsal_proof"].is_a?(Hash) && body["rehearsal_proof"].any?
            raise InvalidPacketError.new("rehearsal_proof_invalid", "rehearsal_proof must be a non-empty object.")
          end

          if body["live_activation_ready"] == true
            all_checks_passed = body["readiness_checks"].values.all? { |check| check.is_a?(Hash) && check["passed"] == true }
            rehearsal_passed = body["rehearsal_proof"]["passed"] == true
            unless all_checks_passed && rehearsal_passed
              raise InvalidPacketError.new(
                "live_activation_ready_inconsistent",
                "live_activation_ready cannot be true when any readiness check or rehearsal proof failed."
              )
            end
          end

          validate_payment_owners!(body["payment_owners"])

          violations = scan_pii_paths(body)
          if violations.any?
            raise PiiViolationError.new(
              "pii_detected",
              "Activation evidence packet must contain zero PII or credentials.",
              details: { paths: violations.first(10) }
            )
          end

          normalize_strict(body, 0)
        end

        def validate_iso_date!(value)
          unless value.is_a?(String) && value.match?(ISO_DATE_PATTERN)
            raise InvalidPacketError.new("native_effective_on_invalid", "native_effective_on must be YYYY-MM-DD.")
          end

          Date.iso8601(value)
        rescue Date::Error
          raise InvalidPacketError.new("native_effective_on_invalid", "native_effective_on must be a valid calendar date.")
        end

        def validate_utc_timestamp!(value)
          unless value.is_a?(String) && value.match?(UTC_TIMESTAMP_PATTERN)
            raise InvalidPacketError.new("recorded_at_utc_invalid", "recorded_at_utc must be an ISO-8601 UTC timestamp.")
          end

          Time.iso8601(value)
        rescue ArgumentError
          raise InvalidPacketError.new("recorded_at_utc_invalid", "recorded_at_utc must be a valid ISO-8601 UTC timestamp.")
        end

        def validate_payment_owners!(owners)
          unless owners.is_a?(Array)
            raise InvalidPacketError.new("payment_owners_invalid", "payment_owners must be an array.")
          end

          seen_ids = Set.new
          owners.each_with_index do |entry, index|
            unless entry.is_a?(Hash) && entry["obligation_id"].is_a?(String) && entry["obligation_id"].present?
              raise InvalidPacketError.new("payment_owners_invalid", "payment_owners[#{index}] must include a non-blank obligation_id.")
            end

            unless PAYMENT_OWNERS.include?(entry["owner"])
              raise InvalidPacketError.new(
                "payment_owner_invalid",
                "payment_owners[#{index}] must record a single valid payment owner."
              )
            end

            if seen_ids.include?(entry["obligation_id"])
              raise InvalidPacketError.new(
                "duplicate_payment_owner_entry",
                "payment_owners contains a duplicate obligation_id."
              )
            end

            seen_ids << entry["obligation_id"]
          end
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

        # Prepares Ruby values (Symbol keys, BigDecimal, Date, Time) for sealing
        # while still refusing raw Float values.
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

        # Strict canonical normalizer matching ExternalWorkforceHistory::Contract.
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
