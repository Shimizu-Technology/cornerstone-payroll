# frozen_string_literal: true

module ActivityLogHelpers
  # What the newest entry for an action says changed, as the log screen reads:
  # "Pay rate: 15.00 → 16.00". A side with no value is left out.
  def activity_changes(action, **conditions)
    log = AuditLog.where(action: action, **conditions).order(:id).last or raise "No activity entry for #{action}"
    AuditChangeList.new(log, names: AuditChangeList.preload_names([ log ])).groups.flat_map do |group|
      group.changes.map do |change|
        next "#{change.label} changed" if change.hidden

        "#{change.label}: #{[ change.before, change.after ].compact.join(' → ')}"
      end
    end
  end
end

# Fails any example in which a person, client, employee or shared tablet did
# something in a web request and the activity log kept no IP address for it.
module ActivityLogOriginGuard
  PEOPLE = %w[staff_user client_user employee kiosk].freeze
  LOCK = Mutex.new
  MISSING = []

  class << self
    # One list for the example, whichever thread it makes a request from.
    def missing = LOCK.synchronize { MISSING.dup }
    def clear = LOCK.synchronize { MISSING.clear }

    def watch(log)
      return unless Thread.current[:activity_log_origin_guard_request]
      return unless PEOPLE.include?(log.actor_type) && log.ip_address.blank?

      LOCK.synchronize { MISSING << "#{log.action} (#{log.actor_type})" }
    end
  end

  # Around every request a spec makes, so it knows one is running even when
  # nothing the app does recorded that.
  module Requests
    def process(...)
      was, Thread.current[:activity_log_origin_guard_request] = Thread.current[:activity_log_origin_guard_request], true
      super
    ensure
      Thread.current[:activity_log_origin_guard_request] = was
    end
  end
end

ActionDispatch::Integration::Session.prepend(ActivityLogOriginGuard::Requests)

RSpec.configure do |config|
  config.include ActivityLogHelpers
  config.before(:suite) { AuditLog.after_create { ActivityLogOriginGuard.watch(self) } }
  config.before { ActivityLogOriginGuard.clear }
  config.after do |example|
    missing = ActivityLogOriginGuard.missing
    next if missing.empty? || example.metadata[:activity_without_ip]

    raise RSpec::Expectations::ExpectationNotMetError, "Activity log entries written in a web request without an IP address:\n  #{missing.uniq.join("\n  ")}"
  end
end
