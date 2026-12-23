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
  # PIN only (Leon, Dec 22): a PIN anyone sets must be from the company's
  # minimum (4, 5 or 6) to 8 digits and not easy to guess (weak?). With no
  # worker number beside it, the PIN alone picks the worker. PINs carried over
  # from AIRE skip the weak check: workers didn't choose them here, and
  # KioskPinLength counts them as ones to rotate. Worker number + PIN is
  # unchanged: 4 to 8 digits, simple ones allowed when a person chooses one,
  # since the worker number and its own lock stand beside the PIN. Generated
  # PINs always skip simple ones.
  module KioskPinPolicy
    WEAK_PIN_MESSAGE = "That PIN is too easy to guess. Don't use one digit repeated (1111), " \
                       "a straight run (1234 or 4321), or a short pattern repeated (1212 or 123123).".freeze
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

    # Refused whenever someone sets a PIN-only PIN: one digit repeated
    # (1111), a straight run up or down, wrapping 9 to 0 (1234, 4321, 8901),
    # or a block of 2 to 4 digits repeated to fill the PIN (1212, 123123,
    # 12341234).
    def weak?(pin)
      digits = pin.chars.map(&:to_i)
      return true if digits.uniq.size == 1
      return true if digits.each_cons(2).all? { |a, b| b == (a + 1) % 10 }
      return true if digits.each_cons(2).all? { |a, b| b == (a - 1) % 10 }

      (2..pin.length / 2).any? { |size| (pin.length % size).zero? && pin == pin[0, size] * (pin.length / size) }
    end

    # weak? or a very common PIN. Only the generators use it.
    def simple?(pin)
      weak?(pin) || COMMON_PINS.include?(pin)
    end

    # The length and weak-PIN check for a PIN-only PIN someone sets, or nil.
    # No message echoes the PIN.
    def pin_only_problem(pin, minimum:)
      minimum = [ minimum.to_i, KioskPinLength::MIN ].max
      unless KioskPinLength.valid?(pin, minimum: minimum)
        return Kiosk::ValidationError.new("invalid_pin", length_message(minimum))
      end
      Kiosk::ValidationError.new("pin_too_simple", WEAK_PIN_MESSAGE) if weak?(pin)
    end

    def assert_pin_only_pin!(pin, minimum:)
      problem = pin_only_problem(pin, minimum: minimum)
      raise problem if problem

      pin
    end

    def length_message(minimum)
      "PIN must be #{minimum} to #{KioskPinLength::MAX} digits."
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
