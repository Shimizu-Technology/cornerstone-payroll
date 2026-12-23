# frozen_string_literal: true

require "securerandom"

module Timekeeping
  # System-assigned PIN-only PINs and their lookup digests (spec 6.2). The
  # verifier is salted scrypt, so sign-in finds a PIN by its keyed HMAC
  # digest, computed under every key version an active credential uses.
  module KioskPinLookup
    # Any PIN-only PIN, 4 to 8 digits (KioskPinLength). A company's minimum
    # applies when a PIN is set, not at sign-in, so raising it locks no one out.
    PIN_PATTERN = KioskPinLength::PATTERN
    MAX_DRAWS = 200

    class GenerationFailed < StandardError; end

    module_function

    def compute(pin, company_id:, version: KioskLookupKey::CURRENT_VERSION)
      KioskLookupKey.digest(purpose: "kiosk-pin", company_id: company_id, value: pin, version: version)
    end

    def valid_format?(pin)
      pin.is_a?(String) && PIN_PATTERN.match?(pin)
    end

    # Normally one version; two while managers hand out slips after a key
    # rotation. The current version is always live, for new PINs.
    def live_versions(company_id)
      versions = TimekeepingKioskWorkerCredential.active.where(company_id: company_id)
        .where.not(pin_lookup_key_version: nil)
        .distinct
        .pluck(:pin_lookup_key_version)
      ([ KioskLookupKey::CURRENT_VERSION ] + versions).uniq.sort
    end

    def digests(pin, company_id:, versions:)
      versions.to_h { |version| [ version, compute(pin, company_id: company_id, version: version) ] }
    end

    # Active credentials whose digest matches the PIN under any live version.
    def matching(pin, company_id:, versions: live_versions(company_id))
      with_digests(digests(pin, company_id: company_id, versions: versions), company_id: company_id)
    end

    def with_digests(digests_by_version, company_id:)
      return TimekeepingKioskWorkerCredential.none if digests_by_version.empty?

      digests_by_version.map do |version, digest|
        TimekeepingKioskWorkerCredential.active.where(company_id: company_id, pin_lookup_key_version: version,
          pin_lookup_digest: digest)
      end.reduce(:or)
    end

    # Whether a PIN is already someone's in the company: an active Payroll
    # credential's under a live key version, or an unmoved AIRE PIN
    # (KioskLegacyPins.taken?). except_credential leaves out the worker's own
    # credential and their own AIRE PIN.
    def taken?(pin, company_id:, except_credential: nil, versions: live_versions(company_id))
      scope = matching(pin, company_id: company_id, versions: versions)
      scope = scope.where.not(id: except_credential.id) if except_credential
      scope.exists? || KioskLegacyPins.taken?(pin, company_id: company_id, except_employee_id: except_credential&.employee_id)
    end

    # Draws a PIN of the company's minimum length (never below 4), redrawing
    # simple PINs (KioskPinPolicy.simple?), the worker's own number
    # when known, and any PIN already in use in the company under a live key
    # version, or an unmoved AIRE PIN. Callers hold the company's kiosk advisory lock,
    # so no other assignment can take the same PIN before it is saved.
    def generate!(company_id:, versions: live_versions(company_id), random: SecureRandom, worker_code: nil,
                  length: KioskPinLength.minimum_for(company_id))
      length = length.to_i.clamp(KioskPinLength::MIN, KioskPinLength::FIXED)
      MAX_DRAWS.times do
        pin = format("%0#{length}d", random.random_number(10**length))
        next if KioskPinPolicy.simple?(pin) ||
          (worker_code.present? && pin == worker_code.to_s) ||
          taken?(pin, company_id: company_id, versions: versions)

        return pin
      end
      raise GenerationFailed, "Could not draw an unused kiosk PIN"
    end
  end
end
