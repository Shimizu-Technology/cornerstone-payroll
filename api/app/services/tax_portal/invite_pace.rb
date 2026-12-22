# frozen_string_literal: true

module TaxPortal
  # Paces bulk portal invite email so a batch of 1,000 stays inside the mail
  # service's rate limit (Resend's default is 2 requests a second per
  # account, shared with every other email this deployment sends). Each send
  # takes a slot in the current second from the shared cache; when the second
  # is full it waits for the next one. A cache that can't count (the test
  # null store, or an outage) lets the send through: InviteBatch also backs
  # off and retries when the mail service answers 429.
  #
  # PER_SECOND leaves the other second-slot for payroll, employee and other
  # Tax email. Rate-limit settings (slice E) may make it configurable.
  module InvitePace
    PER_SECOND = 1
    MAX_WAIT = 10.seconds
    KEY = "tax_portal_invite_pace"

    module_function

    # Blocks until this send may go. sleeper: how to wait (tests pass a fake).
    def wait_for_slot!(sleeper: ->(seconds) { sleep(seconds) }, clock: -> { Time.current })
      deadline = clock.call + MAX_WAIT
      loop do
        now = clock.call
        count = take(now.to_i)
        return true if count.nil? || count <= PER_SECOND
        return false if now >= deadline

        sleeper.call([ (now.to_i + 1) - now.to_f, 0.05 ].max)
      end
    end

    def take(second)
      Rails.cache.increment("#{KEY}:#{second}", 1, expires_in: 1.minute)
    rescue StandardError
      nil
    end
  end
end
