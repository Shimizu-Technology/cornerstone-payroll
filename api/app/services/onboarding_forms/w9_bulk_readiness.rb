# frozen_string_literal: true

module OnboardingForms
  # Keeps bulk W-9 sending off while a deploy is still rolling out. Render
  # replaces web and worker processes separately, so for a few minutes code
  # from before W-9 batches can run beside this code. That older code would
  # mishandle W-9 batch rows: its cancel endpoint doesn't record the duty to
  # close a W-9 link, and its recurring sweep can't settle a W-9 row and stops
  # there. So no W-9 batch may start until both kinds of process have run
  # this code for GRACE, by which time the older processes are gone:
  #
  # - web: marked when this code first serves the forms tracker;
  # - worker: marked when this code's cancel-revocation sweep (every 5
  #   minutes) first runs.
  #
  # Each mark records only the first time it was seen, in the shared cache.
  # A later deploy of newer code leaves the marks as they are. If the cache
  # drops a mark, it's written again on the next tracker load or sweep, and
  # bulk W-9 waits GRACE once more; nothing else changes.
  #
  # Only in production, where web and worker are separate processes;
  # W9_BULK_SKEW_GATE=off turns it off there.
  module W9BulkReadiness
    GRACE = 15.minutes
    WEB_KEY = "onboarding_forms:w9_bulk:web_since"
    WORKER_KEY = "onboarding_forms:w9_bulk:worker_since"
    KEEP_FOR = 400.days
    NOT_READY = "Bulk W-9 sending turns on about 15 minutes after an update reaches every server. " \
      "Try again shortly, or send a W-9 from the contractor's page."

    module_function

    def mark_web!
      mark(WEB_KEY)
    end

    def mark_worker!
      mark(WORKER_KEY)
    end

    def active?
      Rails.env.production? && ENV["W9_BULK_SKEW_GATE"].to_s.downcase != "off"
    end

    def ready?(now: Time.current)
      return true unless active?

      [ WEB_KEY, WORKER_KEY ].all? do |key|
        since = Rails.cache.read(key)
        since.is_a?(Integer) && Time.zone.at(since) <= now - GRACE
      end
    rescue StandardError => error
      Rails.logger.warn("[OnboardingForms::W9BulkReadiness] read failed: #{error.class}")
      false
    end

    def not_ready_reason
      ready? ? nil : NOT_READY
    end

    def mark(key)
      return unless active?

      Rails.cache.write(key, Time.current.to_i, unless_exist: true, expires_in: KEEP_FOR)
    rescue StandardError => error
      Rails.logger.warn("[OnboardingForms::W9BulkReadiness] mark failed: #{error.class}")
      nil
    end
  end
end
