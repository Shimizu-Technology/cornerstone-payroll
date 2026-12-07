# frozen_string_literal: true

require "openssl"

module Timekeeping
  # Keyed lookup digests for kiosk identifiers (spec 6.2), following
  # W4SsnFingerprint. A 6-digit PIN or a short worker number is small enough to
  # brute-force from a plain hash, so the HMAC key lives in credentials, never
  # in the database. One key per version serves both purposes; the domain
  # prefixes keep a typed worker number and a PIN with the same digits apart.
  module KioskLookupKey
    class KeyUnavailable < KeyError; end

    CURRENT_VERSION = 1
    PURPOSES = %w[kiosk-code kiosk-pin].freeze

    module_function

    def credential_name(version)
      :"TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V#{Integer(version)}"
    end

    def digest(purpose:, company_id:, value:, version: CURRENT_VERSION)
      raise ArgumentError, "Unknown kiosk lookup purpose: #{purpose}" unless PURPOSES.include?(purpose)

      OpenSSL::HMAC.hexdigest("SHA256", key(version), "#{purpose}:#{Integer(company_id)}:#{value}")
    end

    # Only the configured credential counts here: production readiness must
    # not pass on the local fallback below.
    def configured?(version, credentials: Rails.application.credentials)
      credentials[credential_name(version)].present?
    end

    # Development and test derive a stable key from secret_key_base so a fresh
    # checkout works without editing credentials. Production requires the
    # credential, which ProductionReadiness checks whenever a kiosk is in use.
    def key(version)
      configured = Rails.application.credentials[credential_name(version)]
      return configured if configured.present?
      return Rails.application.key_generator.generate_key("timekeeping-kiosk-lookup-v#{Integer(version)}", 32) if Rails.env.local?

      raise KeyUnavailable, "Timekeeping kiosk lookup key version #{Integer(version)} is unavailable"
    end

    # Versions sign-in needs right now: the current one as soon as any company
    # turns the kiosk on (before its first device), plus every version a lock
    # event was counted under in the last 24 hours, which an unlock still needs
    # after the switch is paused or every device is revoked, plus every
    # version an active credential's PIN lookup digest uses.
    def required_versions(now: Time.current)
      TenantScope.as_system(reason: "Check kiosk lookup key versions for production readiness") do
        module_enabled = CompanyModuleSwitch.open.where(key: Timekeeping::Kiosk::SWITCH_KEY).exists?
        recent = TimekeepingKioskLockEvent.where(occurred_at: (now - 24.hours)..)
          .where.not(code_digest_key_version: nil)
          .distinct
          .pluck(:code_digest_key_version)
        pins = TimekeepingKioskWorkerCredential.active
          .where.not(pin_lookup_key_version: nil)
          .distinct
          .pluck(:pin_lookup_key_version)
        next [] unless module_enabled || recent.any? || pins.any?

        ([ CURRENT_VERSION ] + recent + pins).uniq.sort
      end
    end
  end
end
