# frozen_string_literal: true

module Timekeeping
  # Budgets for the staff and supervisor endpoints that can tell someone
  # which PINs are in use. Each kind has its own per-user and per-company
  # buckets:
  #
  # - typed: Site kiosks' check and custom PIN, PIN help's custom reset. Each
  #   answer says whether a typed PIN is free.
  # - generate: a generated PIN for one worker (Site kiosks' assign, PIN help's
  #   reset), a manager's PIN in worker number + PIN (it leaves a credential
  #   Give PINs then repairs), and every credential Give PINs repairs (checked
  #   before the run draws) or rotates (counted after). KioskPinLookup.generate!
  #   never draws a PIN in use (waiting AIRE PINs included), so many draws show
  #   which PINs are never handed out: the ones in use.
  # - bulk and bulk_rotate: Give PINs runs, and Give PINs that also replaces
  #   valid PINs. One run can hand out many PINs, so it counts as one run on a
  #   budget of a few a day, and its repairs also count as generate draws.
  #
  # Not counted: "Let them set it" (returns no PIN) and a worker's own PIN in
  # the employee app (5 changes a day, KioskPinHelp).
  #
  # The numbers. Typing a roster's PINs costs about two typed requests a
  # worker (one check once typed, one save) plus a retry when a PIN is taken
  # or too easy: 35 workers is 70 to 90. Generating one worker at a time is
  # one request a worker. A company sets up with one or two Give PINs runs.
  # - typed, normal (PIN-only minimum 6 and every PIN 6 or more digits, or
  #   worker number + PIN): user 30 a minute, 200 an hour, 500 a day; company
  #   60, 400, 1,000.
  # - typed, strict (KioskPinLength#strict, in either mode: a PIN can be
  #   under 6 digits, or an AIRE PIN is waiting): user 15, 100, 150; company 30, 120, 200. 4-digit PINs (10,000)
  #   take a user over two months to sweep.
  # - generate, normal: user 80 an hour, 200 a day; company 160, 400.
  # - generate, strict: user 40 an hour, 60 a day; company 60, 100. One
  #   35-worker roster fits in an hour; seeing which 4-digit PINs are never
  #   drawn takes tens of thousands of draws, so over a year.
  # - bulk: 5 runs an hour and 10 a day (strict 3 and 5), for each user and
  #   for the company. bulk_rotate: 2 an hour and 3 a day.
  #
  # Minutes are fixed windows; hours and days are rolling (the current window
  # plus the previous one, weighted by the share of it still inside). The
  # store is checked and every bucket read first; only an allowed request is
  # counted, so refused retries don't stretch a lockout and a company refusal
  # doesn't spend the user's budget. The counts live in Rails.cache (Solid
  # Cache in production, shared by every process), read with read_multi and
  # counted under an advisory lock as EmployeeLinks::PhoneSignInAttempts
  # does. An allowed request always counts, and a count that fails refuses
  # it, so a store that can't be read or written fails closed, as does a
  # production store that would count per process.
  #
  # A security audit row and an email to the kiosk admins (once per user or
  # company, kind and window) when an hourly or daily budget trips, when one
  # user gets 10 "PIN in use" answers in an hour, and in strict mode when
  # they get 5 in a rolling day or reach 75% of a typed daily budget, so a
  # sweep paced just under the budgets is still seen. Minute refusals are
  # audited once a minute, not emailed.
  class KioskTypedPinLimiter
    LIMITED_ACTION = "timekeeping_kiosk#typed_pin_rate_limited"
    IN_USE_ACTION = "timekeeping_kiosk#typed_pin_in_use_burst"
    NEAR_CAP_ACTION = "timekeeping_kiosk#typed_pin_near_daily_cap"
    MINUTE = 60
    HOUR = 3600
    DAY = 86_400
    PERIODS = { "minute" => MINUTE, "hour" => HOUR, "day" => DAY }.freeze
    ROLLING = %w[hour day].freeze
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
    BULK_NORMAL = {
      "user" => { "hour" => 5, "day" => 10 },
      "company" => { "hour" => 5, "day" => 10 }
    }.freeze
    BULK_STRICT = {
      "user" => { "hour" => 3, "day" => 5 },
      "company" => { "hour" => 3, "day" => 5 }
    }.freeze
    BULK_ROTATE = {
      "user" => { "hour" => 2, "day" => 3 },
      "company" => { "hour" => 2, "day" => 3 }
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
        if kind.start_with?("bulk")
          return window == "hour" ? "Give PINs was run too many times this hour. Try again later." :
            "Give PINs was run too many times today. Try again tomorrow."
        end

        noun = kind == "generate" ? "new PINs" : "PIN checks"
        case window
        when "minute" then "Too many #{noun}. Wait a minute, then try again."
        when "hour" then "Too many #{noun} this hour. Try again later, or use Give PINs."
        else "Too many #{noun} today. Try again tomorrow, or use Give PINs."
        end
      end
    end

    class CountUnavailable < StandardError; end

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

      # Whatever the mode: switching to worker number + PIN must not loosen
      # the budgets while short PINs or AIRE PINs are in play.
      def strict?(company)
        KioskPinLength.state(company.id, minimum: KioskSettings.for(company).pin_length).strict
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
      case kind
      when "generate" then strict? ? GENERATE_STRICT : GENERATE_NORMAL
      when "bulk" then strict? ? BULK_STRICT : BULK_NORMAL
      when "bulk_rotate" then BULK_ROTATE
      else strict? ? STRICT : NORMAL
      end
    end

    # Spends one request of this kind. Returns nil when allowed, a Refusal
    # when a budget is used up, or UNAVAILABLE when it can't be counted.
    def spend!(kind = "typed", amount: 1) = spend_all!([ [ kind, amount ] ])

    # Spends several kinds at once (a Give PINs run, and the PINs it will
    # draw for credentials that already exist): every bucket of every kind
    # is read first, and nothing is counted unless all of them allow it.
    def spend_all!(requests)
      return UNAVAILABLE unless shared_store?

      requests = requests.select { |_kind, amount| amount.positive? }
      return nil if requests.empty?

      refusal = nil
      near_cap = []
      counted = with_counter_lock(requests.map(&:first)) do
        plans = requests.map do |kind, amount|
          budgets = limits(kind)
          [ kind, amount, budgets, estimates_for(kind, budgets) ]
        end
        plans.each do |kind, amount, budgets, estimates|
          budgets.each do |scope, windows|
            windows.each do |window, limit|
              next if refusal || estimates.fetch([ scope, window ]) + amount <= limit

              refusal = Refusal.new(scope: scope, window: window, limit: limit, kind: kind)
            end
          end
        end
        unless refusal
          plans.each do |kind, amount, budgets, estimates|
            budgets.each { |scope, windows| windows.each_key { |window| add!(kind, scope, window, amount) } }
            next unless kind == "typed" && strict?

            near_cap += budgets.filter_map do |scope, windows|
              scope if estimates.fetch([ scope, "day" ]) + amount >= (windows.fetch("day") * NEAR_CAP_SHARE).ceil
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

    # Counts draws already made (Give PINs' repairs) against the hour and
    # day budgets of a kind, without refusing them: they make the next
    # single-worker request wait. False when they couldn't be counted.
    def count!(kind, amount)
      return true unless amount.positive?
      return false unless shared_store?

      with_counter_lock([ kind ]) do
        limits(kind).each do |scope, windows|
          windows.each_key { |window| add!(kind, scope, window, amount) if ROLLING.include?(window) }
        end
        true
      end.present?
    end

    # After an answer that a typed PIN is someone's.
    def note_in_use!
      return unless shared_store?

      estimates = nil
      counted = with_counter_lock([ "in_use" ]) do
        add!("in_use", "user", "hour", 1)
        add!("in_use", "user", "day", 1)
        estimates = estimates_for("in_use", { "user" => { "hour" => nil, "day" => nil } })
        true
      end
      return unless counted

      hour = estimates.fetch([ "user", "hour" ])
      day = estimates.fetch([ "user", "day" ])
      record_in_use!("hour", hour, IN_USE_PER_HOUR) if hour >= IN_USE_PER_HOUR
      record_in_use!("day", day, STRICT_IN_USE_PER_DAY) if strict? && day >= STRICT_IN_USE_PER_DAY
    end

    # The counter a window keeps for one scope; specs seed it.
    def counter_key(kind, scope, window, index = current_index(window))
      owner = scope == "company" ? "company:#{@company.id}" : "user:#{@user.id}:company:#{@company.id}"
      "kiosk_typed_pins:#{kind}:#{owner}:#{window}:#{index}"
    end

    private

    # Every window's estimate from one read: a minute is its fixed window; an
    # hour or day adds the previous window, weighted by the share of it still
    # inside. Nothing is written.
    def estimates_for(kind, budgets)
      wanted = {}
      budgets.each do |scope, windows|
        windows.each_key do |window|
          index = current_index(window)
          wanted[[ scope, window ]] = [ counter_key(kind, scope, window, index),
                                        (counter_key(kind, scope, window, index - 1) if ROLLING.include?(window)) ]
        end
      end
      values = @cache.read_multi(*wanted.values.flatten.compact)
      wanted.to_h do |(scope, window), (current_key, previous_key)|
        current = integer!(values[current_key])
        estimate = if previous_key
          period = PERIODS.fetch(window)
          remaining = 1.0 - (@now.to_i % period).fdiv(period)
          current + (integer!(values[previous_key]) * remaining).floor
        else
          current
        end
        [ [ scope, window ], estimate ]
      end
    end

    def integer!(value)
      return 0 if value.nil?

      Integer(value.to_s, 10, exception: false) || raise(CountUnavailable)
    end

    # Each window's counter lives two periods so the previous one can be read.
    def add!(kind, scope, window, amount)
      count = @cache.increment(counter_key(kind, scope, window), amount, expires_in: (PERIODS.fetch(window) * 2) + 60)
      raise CountUnavailable unless count.is_a?(Integer)

      count
    end

    def current_index(window) = @now.to_i / PERIODS.fetch(window)

    # Minute trips are audited once a minute per scope; hourly and daily
    # ones are audited and emailed once an hour per scope.
    def record_refusal!(refusal)
      filters = { "limit_scope" => refusal.scope, "limit_window" => refusal.window, "kind" => refusal.kind }
      period = refusal.window == "minute" ? MINUTE : HOUR
      return if recent_audit?(LIMITED_ACTION, user_scoped: refusal.scope == "user", period: period, filters: filters)

      metadata = refusal_metadata(refusal)
      metadata[:limit_per_minute] = refusal.limit if refusal.window == "minute"
      audit = AuditLog.record!(user: @user, company_id: @company.id, action: LIMITED_ACTION, record_type: "Company",
        record_id: @company.id, event_category: "security", metadata: metadata)
      return if refusal.window == "minute"

      alert_kind = refusal.kind == "typed" ? refusal.window : "#{refusal.kind}_#{refusal.window}"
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

    # Solid Cache reads a count and writes it back under a row lock, but a new
    # window's count has no row yet, so requests at the same moment could all
    # read "none" (EmployeeLinks::PhoneSignInAttempts). Locks this user's and
    # this company's counters for the kinds, in a fixed order, around the
    # reads and the counts. Returns nil when a count can't be had.
    def with_counter_lock(kinds, &block)
      return block.call unless @cache.is_a?(SolidCache::Store)

      owners = [ "company:#{@company.id}", "user:#{@user.id}:company:#{@company.id}" ]
      ids = kinds.uniq.product(owners)
        .map { |kind, owner| Digest::SHA256.digest("kiosk_typed_pins:#{kind}:#{owner}").unpack1("q>") }
        .uniq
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
