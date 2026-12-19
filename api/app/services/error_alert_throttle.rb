# frozen_string_literal: true

require "digest"

# Enforces per-fingerprint rate limiting (default: 1 alert/hour) and a daily
# cap across alerts. Uses both an in-process guard (so alerts still throttle
# even during a database/cache outage) and Rails.cache when backed by a real
# store (so multiple processes share limits).
class ErrorAlertThrottle
  DEFAULT_FINGERPRINT_WINDOW_SECONDS = 3600
  DEFAULT_DAILY_CAP = 50
  MAX_IN_MEMORY_FINGERPRINTS = 1_000

  def initialize(
    fingerprint_window_seconds: nil,
    daily_cap: nil,
    cache: nil,
    env: ENV,
    now: -> { Time.current }
  )
    @fingerprint_window_seconds = positive_integer(
      fingerprint_window_seconds || env["ERROR_ALERT_FINGERPRINT_WINDOW_SECONDS"],
      DEFAULT_FINGERPRINT_WINDOW_SECONDS
    )
    @daily_cap = positive_integer(
      daily_cap || env["ERROR_ALERT_DAILY_CAP"],
      DEFAULT_DAILY_CAP
    )
    @cache = cache
    @now = now
    @mutex = Mutex.new
    @memory_fingerprints = {}
    @memory_day = nil
    @memory_daily_count = 0
  end

  def allow?(fingerprint)
    now = @now.call.utc
    day = now.strftime("%Y-%m-%d")

    @mutex.synchronize do
      reset_day_if_needed(day)
      prune_expired_fingerprints(now) if @memory_fingerprints.size >= MAX_IN_MEMORY_FINGERPRINTS

      return false if @memory_daily_count >= @daily_cap

      last_sent = @memory_fingerprints[fingerprint]
      return false if last_sent && (now - last_sent) < @fingerprint_window_seconds
      # At capacity with only live reservations: refuse new fingerprints rather
      # than evicting one that is still inside its window.
      return false if last_sent.nil? && @memory_fingerprints.size >= MAX_IN_MEMORY_FINGERPRINTS

      return false unless allow_in_shared_cache?(fingerprint, day)

      @memory_fingerprints[fingerprint] = now
      @memory_daily_count += 1
      true
    end
  end

  def reset!
    @mutex.synchronize do
      @memory_fingerprints.clear
      @memory_day = nil
      @memory_daily_count = 0
    end
  end

  private

  def reset_day_if_needed(day)
    return if @memory_day == day

    @memory_day = day
    @memory_daily_count = 0
  end

  def prune_expired_fingerprints(now)
    @memory_fingerprints.delete_if { |_key, sent_at| (now - sent_at) >= @fingerprint_window_seconds }
  end

  def active_cache
    store = @cache || Rails.cache
    return nil if store.nil? || store.is_a?(ActiveSupport::Cache::NullStore)

    store
  end

  def allow_in_shared_cache?(fingerprint, day)
    store = active_cache
    return true unless store

    daily_key = "error_alert:daily:#{day}"
    return false if store.read(daily_key).to_i >= @daily_cap

    fp_key = "error_alert:fp:#{Digest::SHA256.hexdigest(fingerprint.to_s)}"
    reserved = store.write(fp_key, 1, unless_exist: true, expires_in: @fingerprint_window_seconds)
    return false if reserved == false

    # Admission is the atomic increment itself: concurrent processes that both
    # passed the read above can't both land under the cap.
    claim_shared_daily_slot(store, daily_key)
  rescue StandardError
    # Fall back to the in-process guard so a DB/cache outage still sends the
    # first alert and still throttles repeats.
    true
  end

  def claim_shared_daily_slot(store, daily_key)
    if store.respond_to?(:increment)
      incremented = store.increment(daily_key, 1, expires_in: 25.hours)
      return incremented.to_i <= @daily_cap unless incremented.nil?
    end

    # Store without atomic increment: best effort read-then-write.
    current = store.read(daily_key).to_i
    return false if current >= @daily_cap

    store.write(daily_key, current + 1, expires_in: 25.hours)
    true
  end

  def positive_integer(value, fallback)
    parsed = Integer(value.to_s.strip, 10)
    parsed.positive? ? parsed : fallback
  rescue ArgumentError
    fallback
  end
end
