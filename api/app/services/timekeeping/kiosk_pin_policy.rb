# frozen_string_literal: true

require "securerandom"

module Timekeeping
  # Which PINs a worker may choose, and the random PIN a staff reset hands out
  # (#877). Worker number + PIN mode never checks a chosen PIN against other
  # workers: "that PIN is taken" would tell the chooser someone's real PIN
  # (kiosk spec 6.2). PIN-only uniqueness is the system-assigned lookup digest
  # that PR B2 owns, and self-chosen PINs are refused in that mode; staff and
  # supervisors hand out system PINs there instead.
  #
  # Simple PINs (123456, 111111) are allowed when a person chooses one; the
  # wrong-PIN lockout limits guessing. Generated PINs still skip them.
  module KioskPinPolicy
    RESET_PIN_LENGTH = 6
    # The most-guessed short PINs that are neither one digit repeated nor a
    # straight run. Generated PINs avoid them.
    COMMON_PINS = %w[1212 1122 1313 2000 2580 0852 1004 6969 5683 121212 112233].to_set.freeze

    module_function

    # Raises Kiosk::ValidationError; no message echoes the PIN.
    def validate_chosen_pin!(pin, confirmation:)
      unless KioskPinVerifier.valid_pin_format?(pin)
        raise Kiosk::ValidationError.new("invalid_pin", "Your PIN must be 4 to 8 digits.")
      end
      unless confirmation.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(pin, confirmation)
        raise Kiosk::ValidationError.new("pin_confirmation_mismatch", "The two PINs don't match.")
      end

      pin
    end

    # Checked under the credential lock, where the worker number is current.
    def assert_not_worker_number!(pin, worker_code)
      return unless worker_code.present? && ActiveSupport::SecurityUtils.secure_compare(pin, worker_code.to_s)

      raise Kiosk::ValidationError.new("pin_matches_worker_number", "Your PIN can't be the same as your worker number.")
    end

    # One digit repeated, a straight run up or down (wrapping 9 to 0), or a
    # very common PIN. Only the generators use it.
    def simple?(pin)
      digits = pin.chars.map(&:to_i)
      return true if digits.uniq.size == 1
      return true if digits.each_cons(2).all? { |a, b| b == (a + 1) % 10 }
      return true if digits.each_cons(2).all? { |a, b| b == (a - 1) % 10 }

      COMMON_PINS.include?(pin)
    end

    # 6 random digits, redrawn while simple or equal to the worker's number,
    # which a PIN may never be.
    def generate_reset_pin(worker_code: nil)
      loop do
        pin = format("%0#{RESET_PIN_LENGTH}d", SecureRandom.random_number(10**RESET_PIN_LENGTH))
        next if simple?(pin) || (worker_code.present? && pin == worker_code.to_s)

        return pin
      end
    end
  end
end
