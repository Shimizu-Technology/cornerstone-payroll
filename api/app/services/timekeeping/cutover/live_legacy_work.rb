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
    # Lock order, the same as the fence transitions': Organization, then
    # Company (with_company_lock, opened by every entry point before its own
    # row locks), then the caller's pay period, source, paycheck or run rows,
    # then the fence row FOR SHARE, then the guard's advisory locks. A held
    # Company lock conflicts with the transitions' Company FOR NO KEY UPDATE,
    # so the fence can't move between the guard lookup and the commit. call
    # refuses to run without that lock.
    #
    # The guard writes inside the caller's transaction. Its started row
    # survives a failed attempt only when the caller's transaction commits
    # anyway (LateHoursRunService keeps its run row and error, so a retry
    # resumes with the original evidence). Otherwise it rolls back with the
    # work, and a retry starts from scratch.
    #
    # Keys are digests of record IDs and evidence is a SHA-256 of the
    # caller's request, so a repeat of the same request maps to the same
    # ledger entry and the ledger holds no names or free text.
    module LiveLegacyWork
      class LockOrderError < StandardError; end

      HELD_KEY = :timekeeping_cutover_live_company_locks

      module_function

      # Opens (or joins) a transaction holding Organization then Company,
      # before any other row lock the caller takes. Pick the strongest modes
      # the block will request later, since a nested stronger request would
      # upgrade a held lock: OrganizationLock refuses that for Organization,
      # and two transactions upgrading Company could deadlock. An equal or
      # stronger lock already held in this transaction satisfies the request.
      #
      # Inside the check write lock (CheckWriteLock: Organization FOR KEY
      # SHARE, then Company FOR UPDATE) the company is already held at least
      # as strongly, so it isn't locked again; a stronger Organization mode
      # still fails in OrganizationLock rather than upgrading.
      def with_company_lock(company, organization_mode: "FOR KEY SHARE", company_mode: "FOR SHARE")
        ApplicationRecord.transaction do
          OrganizationLock.acquire!(company.organization_id, mode: organization_mode) if company.organization_id.present?
          Company.lock(company_mode).find(company.id) unless CheckWriteLock.held?(company_id: company.id)
          held = (Thread.current[HELD_KEY] ||= [])
          held.push(company.id)
          begin
            yield
          ensure
            held.pop
          end
        end
      end

      def company_locked?(company)
        Array(Thread.current[HELD_KEY]).include?(company.id)
      end

      # Returns the block's value, or replay.call(outcome) when the guard
      # already completed this key. prior_only: work on a period that does
      # not end before the native start date runs unguarded (native-period
      # checks keep their ordinary void and delivery). Without prior_only a
      # period on or after the boundary is refused. A Refusal is re-raised as
      # error_class with its fixed message.
      def call(company:, period:, action_type:, obligation_key:, key_parts:, evidence_sha256:, outcome:, replay:,
        payment_key_parts: nil, prior_only: false, error_class: ArgumentError)
        raise LockOrderError, "Live late legacy work must hold the company lock first" unless company_locked?(company)

        guard = LegacyContinuityGuard.for_active_cutover(company, lock: "FOR SHARE")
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
