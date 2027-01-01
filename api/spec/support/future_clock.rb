# frozen_string_literal: true

# The glob in rails_helper requires this file again after spec_helper has.
return if defined?(FutureClock)

require "date"
require "fileutils"
require "json"
require "time"
require "timeout"

# Moves the process clock to a future instant so the nightly time-shift workflow
# (.github/workflows/time-shift.yml) can find specs that only pass on today's date.
#
# Inert unless SPEC_FUTURE_CLOCK_AT names an ISO 8601 instant, for example
# SPEC_FUTURE_CLOCK_AT=2027-01-06T12:00:00Z. The clock keeps ticking from that
# instant. Time.now, Time.current, Date.today, Date.current and DateTime.now all
# move, and ActiveSupport's travel_to still wins inside its block because it
# replaces these same methods and restores them afterwards.
#
# SPEC_FUTURE_CLOCK_OFFSET_SECONDS makes every process use the same running
# offset as PostgreSQL, instead of starting individually at the target instant.
# This helper does not alter Time.new with no arguments or CLOCK_REALTIME.
# A spec's travel_to still changes just its Ruby clock.
#
# SPEC_FUTURE_CLOCK_REPORT (a path prefix) makes each process record the instant it really
# installed as <prefix>-<pid>.json, so the nightly reporter can prove every runner group
# used the instant it was assigned.
#
# SPEC_EXAMPLE_TIMEOUT (seconds) additionally fails any example that runs longer,
# so a loop that waits on a date that never arrives cannot hang the run.
module FutureClock
  ExampleTimeout = Class.new(Timeout::Error)

  class << self
    attr_reader :offset

    def installed?
      !offset.nil?
    end

    def install!(target_iso8601, offset_seconds: nil)
      return if installed?

      target = Time.iso8601(target_iso8601)
      @offset = offset_seconds.nil? ? target.to_r - Time.now.to_r : Integer(offset_seconds, 10)
      shift = @offset

      Time.singleton_class.class_eval do
        alias_method :__future_clock_real_now, :now
        define_method(:now) { |**options| __future_clock_real_now(**options) + shift }
      end
      Date.singleton_class.class_eval do
        define_method(:today) do |start = Date::ITALY|
          now = Time.now
          Date.new(now.year, now.month, now.day, start)
        end
      end
      DateTime.singleton_class.class_eval do
        define_method(:now) { |start = Date::ITALY| Time.now.to_datetime.new_start(start) }
      end

      warn "[future-clock] #{target.utc.iso8601} (offset #{(shift / 86_400).to_f.round(1)} days)"
      write_report(target)
    end

    private

    def write_report(target)
      prefix = ENV["SPEC_FUTURE_CLOCK_REPORT"].to_s.strip
      return if prefix.empty?

      FileUtils.mkdir_p(File.dirname(prefix))
      shard = ENV["SPEC_FUTURE_CLOCK_SHARD"].to_s.strip
      name = shard.empty? ? Process.pid.to_s : "shard-#{shard}"
      File.write("#{prefix}-#{name}.json", JSON.generate(at: target.utc.iso8601))
    end
  end
end

future_clock_at = ENV["SPEC_FUTURE_CLOCK_AT"].to_s.strip
unless future_clock_at.empty?
  FutureClock.install!(future_clock_at, offset_seconds: ENV["SPEC_FUTURE_CLOCK_OFFSET_SECONDS"])
end

example_timeout = ENV["SPEC_EXAMPLE_TIMEOUT"].to_s.strip
unless example_timeout.empty?
  seconds = Float(example_timeout)
  raise ArgumentError, "SPEC_EXAMPLE_TIMEOUT must be positive" unless seconds.positive?

  RSpec.configure do |config|
    config.around do |example|
      Timeout.timeout(seconds, FutureClock::ExampleTimeout, "example exceeded #{seconds}s (SPEC_EXAMPLE_TIMEOUT)") { example.run }
    end
  end
end
