# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  module Cutover
    # Routes live late legacy work through LegacyContinuityGuard (p4.02,
    # #893) while the company's period ownership fence is native_active.
    # Without that fence the block runs exactly as before and nothing is read
    # beyond the fence row.
    #
    # Callers take their own row locks first (company, pay period, source,
    # paycheck, run), then call this, so the guard's advisory locks always
    # come last. The guard writes inside the caller's transaction: its
    # started row survives a failed attempt only when the caller's
    # transaction itself commits (LateHoursRunService keeps its run row and
    # error), and otherwise rolls back with the work it guarded.
    #
    # Keys are digests of record IDs and evidence is a SHA-256 of the
    # caller's request, so a repeat of the same request maps to the same
    # ledger entry and the ledger holds no names or free text.
    module LiveLegacyWork
      module_function

      # Returns the block's value, or replay.call(outcome) when the guard
      # already completed this key. prior_only: work on a period that does
      # not end before the native start date runs unguarded (native-period
      # checks keep their ordinary void and delivery). Without prior_only a
      # period on or after the boundary is refused. A Refusal is re-raised as
      # error_class with its fixed message.
      def call(company:, period:, action_type:, obligation_key:, key_parts:, evidence_sha256:, outcome:, replay:,
        payment_key_parts: nil, prior_only: false, error_class: ArgumentError)
        guard = LegacyContinuityGuard.for_active_cutover(company)
        return yield unless guard
        return yield if prior_only && period.end_date >= guard.native_effective_on

        request = guard.build_request(action_type: action_type, target_obligation_key: obligation_key,
          period_start: period.start_date, period_end: period.end_date, idempotency_key: key(action_type, key_parts),
          evidence_sha256: evidence_sha256,
          target_payment_idempotency_key: (payment_key(payment_key_parts) if payment_key_parts))
        value = nil
        result = guard.process!(request) do
          value = yield
          outcome.call(value)
        end
        result.status == :replayed ? replay.call(result.outcome) : value
      rescue LegacyContinuityGuard::Refusal => refusal
        raise error_class, refusal.message
      end

      # The idempotency key for one kind of work, e.g. "correction-<digest>".
      def key(action_type, parts)
        "#{action_type}-#{digest([ 'live-legacy-work', action_type, *parts ])[0, 48]}"
      end

      # The key a correction payment runs under, named again by the
      # cancellation that retires it.
      def payment_key(parts)
        key("correction", parts)
      end

      def digest(value)
        Digest::SHA256.hexdigest(JSON.generate(value.as_json))
      end
    end
  end
end
