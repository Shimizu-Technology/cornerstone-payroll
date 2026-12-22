# frozen_string_literal: true

module Timekeeping
  # How long PIN-only PINs are (Leon, Dec 22): each company picks its shortest
  # allowed PIN, 4, 5 or 6 digits (TimekeepingKioskSetting#pin_length, default
  # 6), and a worker's PIN may be longer, up to 8. This is the one place that
  # decides, from the company minimum, the PINs actually in use and any AIRE
  # PIN still waiting to move (KioskLegacyPins):
  #
  # - keypad: auto-submit at 6 only when the minimum is 6, every PIN in use is
  #   exactly 6 and no AIRE PIN is waiting; otherwise the worker presses
  #   Continue, so 1234 and 123456 can both exist.
  # - strict lockout (KioskLockout strict budgets plus an email on every pause)
  #   whenever a PIN can be shorter than 6: a minimum below 6, a PIN in use
  #   shorter than 6, or a waiting AIRE PIN.
  # - rotate count: PINs shorter than the minimum (after staff raise it) and
  #   PINs carried over from AIRE, which workers didn't choose here.
  #
  # Only PIN-only PINs count: active credentials with a lookup digest, of
  # workers who can still sign in. A lookup digest with no pin_digits is a
  # 6-digit PIN from before lengths were recorded.
  module KioskPinLength
    MIN = 4
    MAX = TimekeepingKioskSetting::PIN_MAX
    FIXED = 6
    PATTERN = /\A\d{#{MIN},#{MAX}}\z/
    DIGITS_SQL = "COALESCE(timekeeping_kiosk_worker_credentials.pin_digits, #{FIXED})".freeze

    State = Data.define(:minimum, :shortest, :fixed, :strict, :rotate_count) do
      # What the tablet needs: nil for the fixed 6-digit keypad, else the range.
      def keypad_range
        fixed ? nil : { "pin_min" => shortest, "pin_max" => MAX }
      end
    end

    module_function

    # The company's shortest allowed PIN-only PIN.
    def minimum_for(company_id)
      TimekeepingKioskSetting.where(company_id: company_id).pick(:pin_length) || TimekeepingKioskSetting::DEFAULT_PIN_LENGTH
    end

    def valid?(pin, minimum: MIN)
      pin.is_a?(String) && PATTERN.match?(pin) && pin.length >= [ minimum.to_i, MIN ].max
    end

    def pin_only_scope(company_id, now: Time.current)
      today = PayrollBusinessClock.date_for(now)
      TimekeepingKioskWorkerCredential.active
        .where(company_id: company_id)
        .where.not(pin_lookup_digest: nil)
        .joins(:employee)
        .where(employees: { status: "active" })
        .where("employees.termination_date IS NULL OR employees.termination_date > ?", today)
    end

    def state(company_id, minimum: minimum_for(company_id), now: Time.current, env: ENV)
      scope = pin_only_scope(company_id, now: now)
      lengths = scope.distinct.pluck(Arel.sql(DIGITS_SQL))
      # Only rows a worker could still sign in with (KioskLegacyPins.usable_scope).
      legacy = KioskLegacyPins.usable?(company_id, now: now, env: env)
      shortest = ([ minimum ] + lengths + (legacy ? [ KioskLegacyPins::PIN_MIN ] : [])).min
      State.new(
        minimum: minimum,
        shortest: shortest,
        fixed: minimum == FIXED && lengths.all?(FIXED) && !legacy,
        strict: shortest < FIXED,
        rotate_count: scope.where("#{DIGITS_SQL} < ?", minimum).or(scope.where(legacy_pin_carried_over: true)).count
      )
    end
  end
end
