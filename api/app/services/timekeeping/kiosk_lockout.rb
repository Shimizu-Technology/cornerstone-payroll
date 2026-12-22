# frozen_string_literal: true

module Timekeeping
  # Kiosk sign-in lockout (spec 7.2). Every wrong PIN, pause and manager unlock
  # is a row in timekeeping_kiosk_lock_events, so each budget is a COUNT over a
  # truly rolling window taken under the per-company advisory lock. Rows are
  # never changed: an unlock is a new row, and each count starts after the
  # latest unlock that covers it (by id, so a count is exact even when the
  # unlock and the next failure share a timestamp).
  #
  # Lock order: the caller holds the device row (FOR UPDATE) before acquire!;
  # unlock_all and lock_all lock every device in id order first. Worker rows
  # come after.
  class KioskLockout
    MODES = %w[worker_code_and_pin pin_only].freeze
    DEFAULT_MODE = "worker_code_and_pin"
    ADVISORY_LOCK_NAMESPACE = 710_208

    HOUR = 60.minutes
    DAY = 24.hours

    # PIN only: a short wait after the free tries, reset by any sign-in.
    FREE_TRIES = 3
    RETRY_DELAYS = { 4 => 5, 5 => 10 }.freeze
    MAX_RETRY_DELAY = 15

    # Number + PIN: the lock follows the typed number across the company.
    CODE_LOCK_FAILURES = 5
    CODE_WINDOW = 15.minutes
    CODE_LOCK_DURATION = 15.minutes

    DEVICE_HOURLY_FAILURES = 20
    DEVICE_PAUSE = 15.minutes
    DEVICE_DAILY_FAILURES = 60
    # A device's 3rd pause within 24 hours needs a manager.
    DEVICE_AUTOMATIC_PAUSES_PER_DAY = 2

    COMPANY_HOURLY_FAILURES = 40
    COMPANY_PAUSE = 60.minutes
    COMPANY_DAILY_FAILURES = 100
    # The company budget's 2nd trip within 24 hours needs a manager.
    COMPANY_AUTOMATIC_PAUSES_PER_DAY = 1

    # Tighter budgets while PIN only accepts 4 to 8 digit AIRE PINs
    # (KioskLegacyPins.variable_length?): a 4-digit PIN has only 10,000
    # choices, so a guesser gets far fewer tries, and every pause emails the
    # kiosk admins.
    STRICT_DEVICE_HOURLY_FAILURES = 10
    STRICT_DEVICE_DAILY_FAILURES = 30
    STRICT_COMPANY_HOURLY_FAILURES = 20
    STRICT_COMPANY_DAILY_FAILURES = 30

    # A manager-only pause has no end; the paused screen polls status.
    MANAGER_HOLD_RETRY_SECONDS = 10

    attr_reader :company, :device, :identification_mode, :now, :strict
    # The pause alert record_failure! leaves for the caller to send after its
    # transaction commits: at most one per failure.
    attr_reader :pending_alert

    def self.acquire!(company_id)
      ApplicationRecord.connection.execute(
        ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", ADVISORY_LOCK_NAMESPACE, Integer(company_id) ])
      )
    end

    def self.unlock_company!(company:, devices:, actor:, now: Time.current)
      acquire!(company.id)
      event = TimekeepingKioskLockEvent.create!(
        company_id: company.id, kind: "unlock", scope: "company", actor_user_id: actor.id, occurred_at: now
      )
      devices.reject(&:revoked?).each { |device| clear_device_state!(device) }
      event
    end

    # A manager's Lock all (AP-2): one company pause that only Unlock all
    # lifts, naming the manager and the reason. The caller holds every device
    # row (FOR UPDATE, id order) first, the order unlock_company! uses.
    def self.lock_company!(company:, actor:, reason:, now: Time.current)
      acquire!(company.id)
      TimekeepingKioskLockEvent.create!(
        company_id: company.id, kind: "company_pause", scope: "company", trigger: TimekeepingKioskLockEvent::MANAGER_LOCK,
        requires_manager: true, paused_until: nil, actor_user_id: actor.id, reason: reason, occurred_at: now
      )
    end

    # The manager lock in force for the company, if any (after the latest
    # Unlock all).
    def self.manager_lock_in_force(company_id)
      floor = TimekeepingKioskLockEvent.where(company_id: company_id).unlocks.where(scope: "company").maximum(:id) || 0
      TimekeepingKioskLockEvent.where(company_id: company_id).company_pauses
        .where(trigger: TimekeepingKioskLockEvent::MANAGER_LOCK)
        .where("id > ?", floor)
        .order(id: :desc)
        .first
    end

    # The typed-number count matches every key version a recent failure was
    # recorded under, so the unlock writes one row per version.
    def self.unlock_worker_code!(company:, code:, actor:, now: Time.current)
      acquire!(company.id)
      code_digest_pairs(company: company, code: code, now: now).map do |digest, version|
        TimekeepingKioskLockEvent.create!(
          company_id: company.id, kind: "unlock", scope: "worker_code", code_digest: digest,
          code_digest_key_version: version, actor_user_id: actor.id, occurred_at: now
        )
      end
    end

    def self.code_digest_pairs(company:, code:, now:, versions: code_digest_versions(company: company, now: now))
      versions.map do |version|
        [ KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: code, version: version), version ]
      end
    end

    def self.code_digest_versions(company:, now:)
      recent_versions = TimekeepingKioskLockEvent.where(company_id: company.id).failures
        .where("occurred_at > ?", now - CODE_WINDOW - CODE_LOCK_DURATION)
        .where.not(code_digest_key_version: nil)
        .distinct
        .pluck(:code_digest_key_version)
      ([ KioskLookupKey::CURRENT_VERSION ] + recent_versions).uniq.sort
    end

    def self.clear_device_state!(device)
      device.update!(consecutive_pin_failures: 0, pin_retry_not_before: nil, pin_locked_until: nil, pause_requires_manager: false)
    end

    def initialize(company:, device:, identification_mode: DEFAULT_MODE, now: Time.current, strict: false)
      raise ArgumentError, "Unknown kiosk identification mode: #{identification_mode}" unless MODES.include?(identification_mode)

      @company = company
      @device = device
      @identification_mode = identification_mode
      @now = now
      @strict = strict ? true : false
    end

    def device_hourly_limit = strict ? STRICT_DEVICE_HOURLY_FAILURES : DEVICE_HOURLY_FAILURES
    def device_daily_limit = strict ? STRICT_DEVICE_DAILY_FAILURES : DEVICE_DAILY_FAILURES
    def company_hourly_limit = strict ? STRICT_COMPANY_HOURLY_FAILURES : COMPANY_HOURLY_FAILURES
    def company_daily_limit = strict ? STRICT_COMPANY_DAILY_FAILURES : COMPANY_DAILY_FAILURES

    def acquire!
      self.class.acquire!(company.id)
    end

    def pin_only?
      identification_mode == "pin_only"
    end

    # Precedence (spec 7.2): kiosk_paused > pin_attempts_limited > pin_retry_delay.
    # Runs before any credential lookup or scrypt work; the typed-number check
    # needs only the HMAC of the typed number.
    def assert_attempt_allowed!(code: nil)
      pause = active_pause
      raise paused_error(pause) if pause

      locked_until = code_locked_until(code)
      raise code_locked_error(locked_until) if locked_until

      remaining = retry_delay_remaining
      raise retry_delay_error(remaining) if remaining
    end

    # Records one wrong PIN against the device, the company and (number + PIN)
    # the typed number, applies any pause it trips, and returns the error the
    # sign-in answers with.
    def record_failure!(code: nil)
      digest = code_digest_for(code)
      TimekeepingKioskLockEvent.create!(
        company_id: company.id,
        kiosk_device_id: device.id,
        kind: "failure",
        scope: "device",
        code_digest: digest,
        code_digest_key_version: digest && KioskLookupKey::CURRENT_VERSION,
        occurred_at: now
      )
      apply_company_budget!
      apply_device_budget!

      delay = nil
      if pin_only?
        consecutive = device.consecutive_pin_failures + 1
        delay = retry_delay_for(consecutive)
        device.update!(consecutive_pin_failures: consecutive, pin_retry_not_before: delay && now + delay)
      end

      pause = active_pause
      return paused_error(pause) if pause

      locked_until = code_locked_until(code)
      return code_locked_error(locked_until) if locked_until
      return retry_delay_error(delay) if delay

      Kiosk::UnauthorizedError.new("invalid_credentials", "Invalid worker code or PIN.")
    end

    # A sign-in resets the short wait but never the budgets.
    def record_success!
      return if device.consecutive_pin_failures.zero? && device.pin_retry_not_before.nil?

      device.update!(consecutive_pin_failures: 0, pin_retry_not_before: nil)
    end

    def unlock_device!(actor:)
      event = TimekeepingKioskLockEvent.create!(
        company_id: company.id, kiosk_device_id: device.id, kind: "unlock", scope: "device",
        actor_user_id: actor.id, occurred_at: now
      )
      self.class.clear_device_state!(device) unless device.revoked?
      # Later reads on this instance count from the new unlock.
      @device_unlock_floor_id = [ device_unlock_floor_id, event.id ].max
      event
    end

    # The device's own state, the same for everyone at the tablet: it reveals
    # nothing about any PIN or worker number.
    def public_state
      pause = active_pause
      return pause_payload(pause) if pause

      remaining = retry_delay_remaining
      return { "state" => "delay", "retry_after_seconds" => remaining } if remaining

      { "state" => "open" }
    end

    def device_pause_count_24h
      device_pauses.where("occurred_at > ?", now - DAY).count
    end

    def company_state
      pause = latest_company_pause
      pause&.in_force?(now) ? pause_payload(pause) : { "state" => "open" }
    end

    def company_pause_count_24h
      automatic_company_pauses.where("occurred_at > ?", now - DAY).count
    end

    # 5 wrong PINs for one typed number within 15 minutes lock that number for
    # 15 minutes from the 5th, whether or not the number belongs to anyone.
    # Public for the admin worker list; it never reaches the tablet.
    def code_locked_until(code)
      return nil if pin_only? || code.blank?

      @code_digest_versions ||= self.class.code_digest_versions(company: company, now: now)
      digests = self.class.code_digest_pairs(company: company, code: code, now: now, versions: @code_digest_versions).map(&:first)
      floor_id = [
        company_unlock_id,
        events.unlocks.where(scope: "worker_code", code_digest: digests).maximum(:id) || 0
      ].max
      recent = events.failures.where(code_digest: digests).where("id > ?", floor_id)
        .order(occurred_at: :desc, id: :desc)
        .limit(CODE_LOCK_FAILURES)
        .pluck(:occurred_at)
      return nil unless recent.size == CODE_LOCK_FAILURES && recent.last > recent.first - CODE_WINDOW

      locked_until = recent.first + CODE_LOCK_DURATION
      locked_until if locked_until > now
    end

    def code_locked_error(locked_until)
      Kiosk::RateLimitError.new(
        "pin_attempts_limited",
        "Too many incorrect PIN attempts. Try again later.",
        retry_after: [ (locked_until - now).ceil, 1 ].max,
        details: { "locked_until" => locked_until.iso8601(3) }
      )
    end

    private

    def events
      TimekeepingKioskLockEvent.where(company_id: company.id)
    end

    def company_unlock_id
      @company_unlock_id ||= events.unlocks.where(scope: "company").maximum(:id) || 0
    end

    def device_unlock_floor_id
      @device_unlock_floor_id ||= [
        company_unlock_id,
        events.unlocks.where(scope: "device", kiosk_device_id: device.id).maximum(:id) || 0
      ].max
    end

    def device_pauses
      events.device_pauses.where(kiosk_device_id: device.id).where("id > ?", device_unlock_floor_id)
    end

    def company_pauses
      events.company_pauses.where("id > ?", company_unlock_id)
    end

    # The wrong-PIN pauses only: a manager lock never counts toward the
    # automatic-pause budget or restarts the hourly failure count.
    def automatic_company_pauses
      company_pauses.automatic
    end

    def latest_device_pause
      device_pauses.order(id: :desc).first
    end

    def latest_company_pause
      company_pauses.order(id: :desc).first
    end

    def device_failures_since(since)
      events.failures.where(kiosk_device_id: device.id).where("id > ?", device_unlock_floor_id).where("occurred_at > ?", since).count
    end

    def company_failures_since(since, floor_id: company_unlock_id)
      events.failures.where("id > ?", floor_id).where("occurred_at > ?", since).count
    end

    # A company pause covers every device; there is no selective company pause.
    # A manager hold outranks a timed pause; then the later end; then company.
    def active_pause
      [ latest_company_pause, latest_device_pause ].compact.select { |pause| pause.in_force?(now) }.max_by do |pause|
        [ pause.requires_manager? ? 1 : 0, pause.paused_until.to_f, pause.scope == "company" ? 1 : 0 ]
      end
    end

    def apply_company_budget!
      day_count = company_failures_since(now - DAY)
      if day_count >= company_daily_limit
        return write_pause!(kind: "company_pause", trigger: "daily_company", requires_manager: true, failures: day_count, window: DAY)
      end

      # Counted after the latest company pause, so the 2nd trip is the 40th
      # failure after the first pause has ended.
      hour_floor = [ company_unlock_id, automatic_company_pauses.maximum(:id) || 0 ].max
      hour_count = company_failures_since(now - HOUR, floor_id: hour_floor)
      return if hour_count < company_hourly_limit

      if automatic_company_pauses.where("occurred_at > ?", now - DAY).count >= COMPANY_AUTOMATIC_PAUSES_PER_DAY
        write_pause!(kind: "company_pause", trigger: "repeat_pause", requires_manager: true, failures: hour_count, window: HOUR)
      else
        write_pause!(kind: "company_pause", trigger: "hourly_company", requires_manager: false, duration: COMPANY_PAUSE,
          failures: hour_count, window: HOUR)
      end
    end

    def apply_device_budget!
      day_count = device_failures_since(now - DAY)
      if day_count >= device_daily_limit
        return write_pause!(kind: "device_pause", trigger: "daily_device", requires_manager: true, failures: day_count, window: DAY)
      end

      # While the rolling hour still holds 20 or more, each further failure
      # pauses the device again.
      hour_count = device_failures_since(now - HOUR)
      return if hour_count < device_hourly_limit

      if device_pauses.where("occurred_at > ?", now - DAY).count >= DEVICE_AUTOMATIC_PAUSES_PER_DAY
        write_pause!(kind: "device_pause", trigger: "repeat_pause", requires_manager: true, failures: hour_count, window: HOUR)
      else
        write_pause!(kind: "device_pause", trigger: "hourly_device", requires_manager: false, duration: DEVICE_PAUSE,
          failures: hour_count, window: HOUR)
      end
    end

    def write_pause!(kind:, trigger:, requires_manager:, failures:, window:, duration: nil)
      device_scope = kind == "device_pause"
      pause = TimekeepingKioskLockEvent.create!(
        company_id: company.id,
        kiosk_device_id: device_scope ? device.id : nil,
        kind: kind,
        scope: device_scope ? "device" : "company",
        trigger: trigger,
        requires_manager: requires_manager,
        paused_until: requires_manager ? nil : now + duration,
        occurred_at: now
      )
      # pin_locked_until mirrors the latest device pause for the admin list.
      device.update!(pin_locked_until: pause.paused_until, pause_requires_manager: requires_manager) if device_scope

      site = device.site
      Current.set(actor: AuditActor.kiosk(id: device.id, name: device.name)) do
        AuditLog.record!(
          user: nil,
          organization_id: company.organization_id,
          company_id: company.id,
          action: "timekeeping_kiosk#paused",
          record_type: "TimekeepingKioskLockEvent",
          record_id: pause.id,
          event_category: "security",
          metadata: {
            lock_event_id: pause.id,
            kiosk_device_id: device.id,
            site_id: device.site_id,
            scope: pause.scope,
            trigger: trigger,
            requires_manager: requires_manager,
            paused_until: pause.paused_until&.iso8601,
            failures_in_window: failures,
            window_minutes: (window / 60).to_i
          }
        )
      end

      # Each company trip and any manager-only pause emails the kiosk admins.
      # The company budget runs first, so when one failure trips both, the
      # company alert stands for both and the email keeps its specific copy.
      # With strict budgets every pause emails them.
      if !device_scope || requires_manager || strict
        @pending_alert ||= {
          company: company, lock_event: pause, site_name: site&.name, failures: failures, window_minutes: (window / 60).to_i
        }
      end
      pause
    end

    def code_digest_for(code)
      return nil if pin_only? || code.blank?

      @code_digest_for ||= {}
      @code_digest_for[code] ||= KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: code)
    end

    def retry_delay_for(consecutive)
      return nil if consecutive <= FREE_TRIES

      RETRY_DELAYS.fetch(consecutive, MAX_RETRY_DELAY)
    end

    def retry_delay_remaining
      return nil unless pin_only? && device.pin_retry_not_before.present? && device.pin_retry_not_before > now

      [ (device.pin_retry_not_before - now).ceil, 1 ].max
    end

    def retry_after_for(pause)
      return MANAGER_HOLD_RETRY_SECONDS if pause.requires_manager?

      [ (pause.paused_until - now).ceil, 1 ].max
    end

    def pause_payload(pause)
      {
        "state" => "paused",
        "scope" => pause.scope,
        "paused_until" => pause.paused_until&.iso8601(3),
        "retry_after_seconds" => retry_after_for(pause),
        "requires_manager" => pause.requires_manager?,
        "trigger" => pause.trigger
      }
    end

    def paused_error(pause)
      payload = pause_payload(pause)
      Kiosk::RateLimitError.new(
        "kiosk_paused",
        pause.manager_lock? ? "A manager locked this time clock." : "This time clock is paused after too many wrong PINs.",
        retry_after: payload.fetch("retry_after_seconds"),
        details: payload.slice("paused_until", "scope", "requires_manager", "trigger")
      )
    end

    def retry_delay_error(seconds)
      Kiosk::RateLimitError.new(
        "pin_retry_delay",
        "Wait for the timer, then try again. The next person can try when the timer ends.",
        retry_after: seconds
      )
    end
  end
end
