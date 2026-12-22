# frozen_string_literal: true

module Timekeeping
  # Budgets for PINs that staff and supervisors type (Site kiosks' check and
  # custom PIN, PIN help's custom reset). Each answer says whether a PIN is
  # free, so it is a way to look for PINs in use; with 4-digit PINs a sweep is
  # short. Every typed-PIN request spends from the same per-user and
  # per-company buckets: a minute, a rolling hour and a rolling day.
  #
  # The numbers. A manager setting up a roster by typing each PIN spends about
  # two requests a worker (one check once the PIN is typed, one save), plus a
  # retry when a PIN is taken or too easy. Thirty-five workers is about 70 to
  # 90; Give PINs and generated resets cost nothing here.
  # - Normal (PIN-only minimum 6 and every PIN 6 or more digits, or worker
  #   number + PIN): a user 30 a minute, 200 an hour, 500 a day; a company 60,
  #   400 and 1,000. A sweep of a million 6-digit PINs stays years away.
  # - Strict (KioskPinLength#strict: a PIN-only PIN can be under 6 digits): a
  #   user 15 a minute, 100 an hour, 150 a day; a company 30, 120 and 200. One
  #   full roster setup fits in an hour with room for retries; 4-digit PINs
  #   (10,000) take a user over two months to sweep, and one company's
  #   managers together over seven weeks, while the alerts below fire on the
  #   first day.
  #
  # Hours and days are rolling (the current window plus the previous one,
  # weighted by how much of it still falls inside), so pacing across a window
  # edge doesn't double the budget. Minutes stay Rack::Attack's fixed windows.
  #
  # When an hourly or daily budget trips, or one user gets 10 "PIN in use"
  # answers in an hour, a security audit row is written and the kiosk admins
  # are emailed, once per user (or company), window and hour.
  class KioskTypedPinLimiter
    LIMITED_ACTION = "timekeeping_kiosk#typed_pin_rate_limited"
    IN_USE_ACTION = "timekeeping_kiosk#typed_pin_in_use_burst"
    MINUTE = 60
    HOUR = 3600
    DAY = 86_400
    PERIODS = { "minute" => MINUTE, "hour" => HOUR, "day" => DAY }.freeze
    NORMAL = {
      "user" => { "minute" => 30, "hour" => 200, "day" => 500 },
      "company" => { "minute" => 60, "hour" => 400, "day" => 1_000 }
    }.freeze
    STRICT = {
      "user" => { "minute" => 15, "hour" => 100, "day" => 150 },
      "company" => { "minute" => 30, "hour" => 120, "day" => 200 }
    }.freeze
    IN_USE_PER_HOUR = 10
    # Answers that say a typed PIN belongs to someone.
    IN_USE_CODES = %w[pin_in_use pin_unavailable].freeze

    Refusal = Struct.new(:scope, :window, :limit, keyword_init: true) do
      def retry_after = window == "minute" ? MINUTE : (window == "hour" ? 15 * 60 : HOUR)

      def message
        case window
        when "minute" then "Too many PIN checks. Wait a minute, then try again."
        when "hour" then "Too many PIN checks this hour. Try again later, or use Give PINs."
        else "Too many PIN checks today. Try again tomorrow, or use Give PINs."
        end
      end
    end

    def self.strict?(company)
      settings = KioskSettings.for(company)
      settings.pin_only? && KioskPinLength.state(company.id, minimum: settings.pin_length).strict
    end

    def initialize(user:, company:, endpoint:, employee_id: nil, now: Time.current, strict: nil)
      @user = user
      @company = company
      @endpoint = endpoint
      @employee_id = employee_id.to_s
      @now = now
      @strict = strict
    end

    def limits = strict? ? STRICT : NORMAL

    def strict? = @strict.nil? ? (@strict = self.class.strict?(@company)) : @strict

    # Spends one request. Returns a Refusal when a budget is used up, else
    # nil. The company buckets count only requests the user's let through, so
    # one throttled user can't use up the company's share.
    def spend!
      %w[user company].each do |scope|
        PERIODS.each do |window, period|
          count = window == "minute" ? Rack::Attack.cache.count(bucket(scope), MINUTE) : rolling_count(scope, window, period)
          limit = limits.fetch(scope).fetch(window)
          next unless count > limit

          refusal = Refusal.new(scope: scope, window: window, limit: limit)
          record_refusal!(refusal, count)
          return refusal
        end
      end
      nil
    end

    # After an answer that a typed PIN is someone's.
    def note_in_use!
      count = rolling_count("in_use", "hour", HOUR)
      return if count < IN_USE_PER_HOUR
      return if recent_audit?(IN_USE_ACTION, user_scoped: true, period: HOUR)

      audit = AuditLog.record!(user: @user, company_id: @company.id, action: IN_USE_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security",
        metadata: { in_use_count: count, threshold_per_hour: IN_USE_PER_HOUR, endpoint: @endpoint, employee_id: @employee_id,
                    strict: strict? })
      PortalNotifications.timekeeping_kiosk_pin_probe!(company: @company, audit_log: audit, kind: "in_use")
    end

    # The per-minute bucket names Site kiosks has always used.
    def bucket(scope)
      scope == "user" ? "kiosk-typed-pins/user/#{@user.id}/company/#{@company.id}" : "kiosk-typed-pins/company/#{@company.id}"
    end

    private

    def record_refusal!(refusal, count)
      if refusal.window == "minute"
        # Only the first refusal in each minute is recorded, so a script can't flood the log.
        return unless count == refusal.limit + 1

        AuditLog.record!(user: @user, company_id: @company.id, action: LIMITED_ACTION, record_type: "Company",
          record_id: @company.id, event_category: "security",
          metadata: refusal_metadata(refusal).merge(limit_per_minute: refusal.limit))
        return
      end

      # Hourly and daily trips: audited and emailed once per hour for this scope.
      return if recent_audit?(LIMITED_ACTION, user_scoped: refusal.scope == "user", period: HOUR, window: refusal.window)

      audit = AuditLog.record!(user: @user, company_id: @company.id, action: LIMITED_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security", metadata: refusal_metadata(refusal))
      PortalNotifications.timekeeping_kiosk_pin_probe!(company: @company, audit_log: audit, kind: refusal.window)
    end

    def refusal_metadata(refusal)
      { limit_scope: refusal.scope, limit_window: refusal.window, limit: refusal.limit, endpoint: @endpoint,
        employee_id: @employee_id, strict: strict? }
    end

    def recent_audit?(action, user_scoped:, period:, window: nil)
      scope = AuditLog.where(company_id: @company.id, action: action).where("created_at > ?", @now - period)
      scope = scope.where(user_id: @user.id) if user_scoped
      scope = scope.where("metadata ->> 'limit_window' = ?", window) if window
      scope = scope.where("metadata ->> 'limit_scope' = ?", user_scoped ? "user" : "company") if window
      scope.exists?
    end

    # The current window's count plus the previous window's, weighted by the
    # share of it still inside the rolling period. Each window's counter lives
    # two periods so the previous one can still be read. The throttle store
    # (RackAttackStore: Redis with a process-local fallback) only increments,
    # so the previous count is read by adding 0.
    def rolling_count(scope, window, period)
      store = Rack::Attack.cache.store
      epoch = @now.to_i
      current = epoch / period
      owner = scope == "company" ? "company/#{@company.id}" : "user/#{@user.id}/company/#{@company.id}"
      key = ->(index) { "#{Rack::Attack.cache.prefix}:kiosk-typed-pins-#{scope}-#{window}:#{owner}:#{index}" }
      count = store.increment(key.call(current), 1, expires_in: period * 2).to_i
      previous = store.increment(key.call(current - 1), 0, expires_in: period * 2).to_i
      remaining = 1.0 - (epoch % period).fdiv(period)
      [ count, 1 ].max + (previous * remaining).floor
    end
  end
end
