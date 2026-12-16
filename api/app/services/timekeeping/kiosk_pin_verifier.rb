# frozen_string_literal: true

require "digest"
require "openssl"
require "securerandom"

module Timekeeping
  module KioskPinVerifier
    PIN_PATTERN = /\A\d{4,8}\z/
    PAIRING_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    PAIRING_CODE_LENGTH = 10
    SCRYPT_N = 16_384
    SCRYPT_R = 8
    SCRYPT_P = 1
    SCRYPT_KEY_LENGTH = 32
    VERIFIER_PATTERN = /\Ascrypt\$(\d+)\$(\d+)\$(\d+)\$([0-9a-f]{32})\$([0-9a-f]{64})\z/
    DUMMY_PIN = "000000"
    DUMMY_SALT = ("\0" * 16).b.freeze

    module_function

    def valid_pin_format?(raw_pin)
      raw_pin.is_a?(String) && PIN_PATTERN.match?(raw_pin)
    end

    def hash_pin(raw_pin)
      raise ArgumentError, "PIN must be 4 to 8 digits" unless valid_pin_format?(raw_pin)

      salt = SecureRandom.random_bytes(16)
      derived = OpenSSL::KDF.scrypt(
        raw_pin,
        salt: salt,
        N: SCRYPT_N,
        r: SCRYPT_R,
        p: SCRYPT_P,
        length: SCRYPT_KEY_LENGTH
      )
      "scrypt$#{SCRYPT_N}$#{SCRYPT_R}$#{SCRYPT_P}$#{salt.unpack1('H*')}$#{derived.unpack1('H*')}"
    end

    def verify_pin(raw_pin, stored_verifier)
      return false unless valid_pin_format?(raw_pin) && stored_verifier.is_a?(String)

      match = VERIFIER_PATTERN.match(stored_verifier)
      return false unless match

      n = match[1].to_i
      r = match[2].to_i
      p = match[3].to_i
      salt = [ match[4] ].pack("H*")
      expected_hex = match[5]

      derived = OpenSSL::KDF.scrypt(raw_pin, salt: salt, N: n, r: r, p: p, length: SCRYPT_KEY_LENGTH)
      ActiveSupport::SecurityUtils.secure_compare(derived.unpack1("H*"), expected_hex)
    rescue OpenSSL::KDF::KDFError, ArgumentError
      false
    end

    # A failure that checked no real verifier (unknown number, wrong site,
    # wrong-length PIN) runs one derivation with the same cost parameters, so
    # every sign-in failure takes the same time (spec 6.2, Non-enumeration).
    # Placeholder verifier stored while waiting for the worker to choose their
    # own PIN ("Let them set it"). Satisfies the column length constraint and
    # intentionally does not match VERIFIER_PATTERN, so verify_pin always fails.
    def unusable_pending_verifier
      "pending$#{SecureRandom.hex(32)}"
    end

    def dummy_verify!
      OpenSSL::KDF.scrypt(DUMMY_PIN, salt: DUMMY_SALT, N: SCRYPT_N, r: SCRYPT_R, p: SCRYPT_P, length: SCRYPT_KEY_LENGTH)
      false
    rescue OpenSSL::KDF::KDFError, ArgumentError
      false
    end

    def generate_pairing_code
      chars = Array.new(PAIRING_CODE_LENGTH) { PAIRING_ALPHABET[SecureRandom.random_number(PAIRING_ALPHABET.length)] }.join
      "#{chars[0, 5]}-#{chars[5, 5]}"
    end

    def normalize_pairing_code(raw)
      return nil unless raw.is_a?(String)

      cleaned = raw.upcase.gsub(/[^A-Z0-9]/, "")
      return nil unless cleaned.length == PAIRING_CODE_LENGTH

      cleaned
    end

    def digest_pairing_code(raw)
      normalized = normalize_pairing_code(raw)
      return nil unless normalized

      Digest::SHA256.hexdigest("timekeeping-kiosk-pair:#{normalized}")
    end

    def generate_device_token
      "kiosk_dev_#{SecureRandom.urlsafe_base64(32)}"
    end

    def generate_session_token
      "kiosk_ses_#{SecureRandom.urlsafe_base64(32)}"
    end

    # 32 random bytes, base64url (kiosk spec 8.10); only its digest is kept.
    def generate_commit_grant
      SecureRandom.urlsafe_base64(32)
    end

    def digest_token(raw)
      return nil unless raw.is_a?(String) && raw.strip.present?

      Digest::SHA256.hexdigest(raw.strip)
    end
  end
end
