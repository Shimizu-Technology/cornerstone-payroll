# frozen_string_literal: true

module Timekeeping
  # Budgets for the staff and supervisor endpoints that can tell someone
  # which PINs are in use. Two kinds, each with its own per-user and
  # per-company buckets:
  #
  # - typed: Site kiosks' check and custom PIN, PIN help's custom reset. Each
  #   answer says whether a typed PIN is free.
  # - generate: a generated PIN for one worker (Site kiosks' assign, PIN help's
  #   reset). KioskPinLookup.generate! never draws a PIN in use, so many draws
  #   show which PINs are never handed out: the ones in use.
  #
  # Not counted: Give PINs (bulk issue and rotate, the way to set up many
  # workers at once), "Let them set it" (returns no PIN), and a worker's own
  # PIN in the employee app (5 changes a day, KioskPinHelp).
  #
  # The numbers. Typing a roster's PINs costs about two typed requests a
  # worker (one check once typed, one save) plus a retry when a PIN is taken
  # or too easy: 35 workers is 70 to 90. Generating one worker at a time is
  # one request a worker.
  # - typed, normal (PIN-only minimum 6 and every PIN 6 or more digits, or
  #   worker number + PIN): user 30 a minute, 200 an hour, 500 a day; company
  #   60, 400, 1,000.
  # - typed, strict (KioskPinLength#strict: a PIN-only PIN can be under 6
  #   digits): user 15, 100, 150; company 30, 120, 200. 4-digit PINs (10,000)
  #   take a user over two months to sweep.
  # - generate, normal: user 80 an hour, 200 a day; company 160, 400.
  # - generate, strict: user 40 an hour, 60 a day; company 60, 100. One
  #   35-worker roster fits in an hour; seeing which 4-digit PINs are never
  #   drawn takes tens of thousands of draws, so over a year.
  #
  # Hours and days are rolling (the current window plus the previous one,
  # weighted by the share of it still inside). Every bucket is read first, and
  # only an allowed request is counted, so refused retries don't stretch a
  # lockout and a company refusal doesn't spend the user's budget. The counts
  # live in Rails.cache (Solid Cache in production, shared by every process),
  # under an advisory lock as EmployeeLinks::PhoneSignInAttempts does. If they
  # can't be counted, or production would count per process, the request is
  # refused (fail closed). Typed minutes stay on Rack::Attack's fixed buckets.
  #
  # A security audit row and an email to the kiosk admins (once per user or
  # company, kind and window) when an hourly or daily budget trips, when one
  # user gets 10 "PIN in use" answers in an hour, and in strict mode when
  # they get 5 in a rolling day or reach 75% of a typed daily budget, so a
  # sweep paced just under the budgets is still seen.
  class KioskTypedPinLimiter
    LIMITED_ACTION = "timekeeping_kiosk#typed_pin_rate_limited"
    IN_USE_ACTION = "timekeeping_kiosk#typed_pin_in_use_burst"
    NEAR_CAP_ACTION = "timekeeping_kiosk#typed_pin_near_daily_cap"
    MINUTE = 60
    HOUR = 3600
    DAY = 86_400
    PERIODS = { "hour" => HOUR, "day" => DAY }.freeze
    NORMAL = {
      "user" => { "minute" => 30, "hour" => 200, "day" => 500 },
      "company" => { "minute" => 60, "hour" => 400, "day" => 1_000 }
    }.freeze
    STRICT = {
      "user" => { "minute" => 15, "hour" => 100, "day" => 150 },
      "company" => { "minute" => 30, "hour" => 120, "day" => 200 }
    }.freeze
    GENERATE_NORMAL = {
      "user" => { "hour" => 80, "day" => 200 },
      "company" => { "hour" => 160, "day" => 400 }
    }.freeze
    GENERATE_STRICT = {
      "user" => { "hour" => 40, "day" => 60 },
      "company" => { "hour" => 60, "day" => 100 }
    }.freeze
    IN_USE_PER_HOUR = 10
    STRICT_IN_USE_PER_DAY = 5
    NEAR_CAP_SHARE = 0.75
    # Answers that say a typed PIN belongs to someone.
    IN_USE_CODES = %w[pin_in_use pin_unavailable].freeze
    UNAVAILABLE = :unavailable

    Refusal = Struct.new(:scope, :window, :limit, :kind, keyword_init: true) do
      def retry_after
        case window
        when "minute" then MINUTE
        when "hour" then 15 * 60
        else HOUR
        end
      end

      def message
        noun = kind == "generate" ? "new PINs" : "PIN checks"
        case window
        when "minute" then "Too many #{noun}. Wait a minute, then try again."
        when "hour" then "Too many #{noun} this hour. Try again later, or use Give PINs."
        else "Too many #{noun} today. Try again tomorrow, or use Give PINs."
        end
      end
    end

    class << self
      attr_writer :cache

      # Rails.cache unless a spec sets its own (the test cache is a NullStore).
      def cache = @cache || Rails.cache

      # Which budget an assign or reset spends: "typed" for a custom PIN,
      # "generate" for a generated one (the default), nil for "Let them set
      # it" (no PIN comes back) and for a mode the service will refuse.
      def kind_for_mode(mode)
        case mode.to_s.strip
        when "custom" then "typed"
        when "", "generate" then "generate"
        end
      end

      def strict?(company)
        settings = KioskSettings.for(company)
        settings.pin_only? && KioskPinLength.state(company.id, minimum: settings.pin_length).strict
      end
    end

    def initialize(user:, company:, endpoint:, employee_id: nil, now: Time.current, strict: nil, cache: self.class.cache)
      @user = user
      @company = company
      @endpoint = endpoint
      @employee_id = employee_id.to_s
      @now = now
      @strict = strict
      @cache = cache
    end

    def strict? = @strict.nil? ? (@strict = self.class.strict?(@company)) : @strict

    def limits(kind = "typed")
      if kind == "generate"
        strict? ? GENERATE_STRICT : GENERATE_NORMAL
      else
        strict? ? STRICT : NORMAL
      end
    end

    # Spends one request of this kind. Returns nil when allowed, a Refusal
    # when a budget is used up, or UNAVAILABLE when it can't be counted.
    def spend!(kind = "typed")
      if kind == "typed" && (refusal = spend_minute!)
        return refusal
      end
      return UNAVAILABLE unless shared_store?

      budgets = limits(kind)
      refusal = nil
      near_cap = []
      counted = with_counter_lock(kind) do
        estimates = {}
        budgets.each do |scope, windows|
          windows.each do |window, limit|
            next unless PERIODS.key?(window)

            estimate = rolling_count(kind, scope, window)
            raise CountUnavailable if estimate.nil?

            estimates[[ scope, window ]] = estimate
            refusal ||= Refusal.new(scope: scope, window: window, limit: limit, kind: kind) if estimate + 1 > limit
          end
        end
        unless refusal
          budgets.each do |scope, windows|
            windows.each_key do |window|
              next unless PERIODS.key?(window)
              raise CountUnavailable unless add(counter_key(kind, scope, window, current_index(window)), window).is_a?(Integer)
            end
          end
          if kind == "typed" && strict?
            near_cap = budgets.filter_map do |scope, windows|
              scope if estimates[[ scope, "day" ]] + 1 >= (windows.fetch("day") * NEAR_CAP_SHARE).ceil
            end
          end
        end
        true
      end
      return UNAVAILABLE unless counted

      if refusal
        record_refusal!(refusal)
        return refusal
      end
      near_cap.each { |scope| record_near_cap!(scope) }
      nil
    end

    # After an answer that a typed PIN is someone's.
    def note_in_use!
      return unless shared_store?

      hour = day = nil
      counted = with_counter_lock("in_use") do
        raise CountUnavailable unless add(counter_key("in_use", "user", "hour", current_index("hour")), "hour").is_a?(Integer)
        raise CountUnavailable unless add(counter_key("in_use", "user", "day", current_index("day")), "day").is_a?(Integer)

        hour = rolling_count("in_use", "user", "hour")
        day = rolling_count("in_use", "user", "day")
        true
      end
      return unless counted && hour && day

      record_in_use!("hour", hour, IN_USE_PER_HOUR) if hour >= IN_USE_PER_HOUR
      record_in_use!("day", day, STRICT_IN_USE_PER_DAY) if strict? && day >= STRICT_IN_USE_PER_DAY
    end

    # The per-minute bucket names Site kiosks has always used.
    def bucket(scope)
      scope == "user" ? "kiosk-typed-pins/user/#{@user.id}/company/#{@company.id}" : "kiosk-typed-pins/company/#{@company.id}"
    end

    class CountUnavailable < StandardError; end

    private

    # Rack::Attack's fixed minute buckets, as before: the user's first, and
    # the company's only for requests the user's let through.
    def spend_minute!
      %w[user company].each do |scope|
        limit = limits.fetch(scope).fetch("minute")
        count = Rack::Attack.cache.count(bucket(scope), MINUTE)
        next unless count > limit

        refusal = Refusal.new(scope: scope, window: "minute", limit: limit, kind: "typed")
        # Only the first refusal in each minute is recorded, so a script can't flood the log.
        if count == limit + 1
          AuditLog.record!(user: @user, company_id: @company.id, action: LIMITED_ACTION, record_type: "Company",
            record_id: @company.id, event_category: "security",
            metadata: refusal_metadata(refusal).merge(limit_per_minute: limit))
        end
        return refusal
      end
      nil
    end

    # Hourly and daily trips: audited and emailed once an hour per scope.
    def record_refusal!(refusal)
      filters = { "limit_scope" => refusal.scope, "limit_window" => refusal.window, "kind" => refusal.kind }
      return if recent_audit?(LIMITED_ACTION, user_scoped: refusal.scope == "user", period: HOUR, filters: filters)

      audit = AuditLog.record!(user: @user, company_id: @company.id, action: LIMITED_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security", metadata: refusal_metadata(refusal))
      alert_kind = refusal.kind == "generate" ? "generate_#{refusal.window}" : refusal.window
      PortalNotifications.timekeeping_kiosk_pin_probe!(company: @company, audit_log: audit, kind: alert_kind)
    end

    def record_in_use!(window, count, threshold)
      return if recent_audit?(IN_USE_ACTION, user_scoped: true, period: PERIODS.fetch(window), filters: { "window" => window })

      audit = AuditLog.record!(user: @user, company_id: @company.id, action: IN_USE_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security",
        metadata: { window: window, in_use_count: count, threshold: threshold, endpoint: @endpoint, employee_id: @employee_id,
                    strict: strict? })
      PortalNotifications.timekeeping_kiosk_pin_probe!(company: @company, audit_log: audit, kind: window == "hour" ? "in_use" : "in_use_day")
    end

    def record_near_cap!(scope)
      return if recent_audit?(NEAR_CAP_ACTION, user_scoped: scope == "user", period: DAY, filters: { "limit_scope" => scope })

      limit = limits.fetch(scope).fetch("day")
      audit = AuditLog.record!(user: @user, company_id: @company.id, action: NEAR_CAP_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security",
        metadata: { limit_scope: scope, limit_window: "day", limit: limit, share: NEAR_CAP_SHARE, endpoint: @endpoint,
                    employee_id: @employee_id, strict: true })
      PortalNotifications.timekeeping_kiosk_pin_probe!(company: @company, audit_log: audit, kind: "near_cap")
    end

    def refusal_metadata(refusal)
      { limit_scope: refusal.scope, limit_window: refusal.window, limit: refusal.limit, kind: refusal.kind, endpoint: @endpoint,
        employee_id: @employee_id, strict: strict? }
    end

    def recent_audit?(action, user_scoped:, period:, filters: {})
      scope = AuditLog.where(company_id: @company.id, action: action).where("created_at > ?", @now - period)
      scope = scope.where(user_id: @user.id) if user_scoped
      filters.each { |key, value| scope = scope.where("metadata ->> ? = ?", key, value.to_s) }
      scope.exists?
    end

    # The current window's count plus the previous window's, weighted by the
    # share of it still inside the rolling period. Read without counting
    # (adding 0 reads a counter in every store). nil when it can't be read.
    def rolling_count(kind, scope, window)
      period = PERIODS.fetch(window)
      index = current_index(window)
      current = add(counter_key(kind, scope, window, index), window, 0)
      previous = add(counter_key(kind, scope, window, index - 1), window, 0)
      return nil unless current.is_a?(Integer) && previous.is_a?(Integer)

      remaining = 1.0 - (@now.to_i % period).fdiv(period)
      current + (previous * remaining).floor
    end

    def current_index(window) = @now.to_i / PERIODS.fetch(window)

    # Each window's counter lives two periods so the previous one can be read.
    def add(key, window, amount = 1)
      @cache.increment(key, amount, expires_in: (PERIODS.fetch(window) * 2) + 60)
    end

    def counter_key(kind, scope, window, index)
      owner = scope == "company" ? "company:#{@company.id}" : "user:#{@user.id}:company:#{@company.id}"
      "kiosk_typed_pins:#{kind}:#{owner}:#{window}:#{index}"
    end

    # Solid Cache reads a count and writes it back under a row lock, but a new
    # window's count has no row yet, so requests at the same moment could all
    # read "none" (EmployeeLinks::PhoneSignInAttempts). Locks this user's and
    # this company's counters for the kind, in a fixed order, around the
    # read and the count. Returns nil when a count can't be had.
    def with_counter_lock(kind, &block)
      unless @cache.is_a?(SolidCache::Store)
        return block.call
      end

      ids = [ "company:#{@company.id}", "user:#{@user.id}:company:#{@company.id}" ]
        .map { |owner| Digest::SHA256.digest("kiosk_typed_pins:#{kind}:#{owner}").unpack1("q>") }
        .sort
      SolidCache::Entry.with_connection do |connection|
        connection.transaction do
          ids.each { |id| connection.execute("SELECT pg_advisory_xact_lock(#{id})") }
          block.call
        end
      end
    rescue CountUnavailable
      nil
    rescue StandardError => error
      Rails.logger.error("[KioskTypedPinLimiter] Couldn't count a PIN request: #{error.class}")
      nil
    end

    # A per-process store would give each server process its own count.
    def shared_store?
      !(Rails.env.production? && (@cache.is_a?(ActiveSupport::Cache::MemoryStore) || @cache.is_a?(ActiveSupport::Cache::NullStore)))
    end
  end
end
