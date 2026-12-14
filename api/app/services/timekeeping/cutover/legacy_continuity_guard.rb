# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  module Cutover
    # Late legacy work across the AIRE-to-native cutover (p4.02, #893). After
    # the native clock takes over on native_effective_on, a legacy correction,
    # a legacy payment cancellation or a legacy delivery receipt can still
    # arrive for a period that closed before it. This guard decides whether
    # such work may proceed and keeps its original evidence safe on a retry.
    #
    # It is dark: nothing calls it yet, evaluate never writes, and process!
    # writes only its own append-only ledger rows (audit_logs, no migration).
    #
    # Four properties, each refused fail-closed with a stable code:
    # - prior_period_scope_required: only a period that ended before
    #   native_effective_on, never one on or across the boundary.
    # - evidence_conflict: an idempotency key is bound to its first request;
    #   a repeat with anything different is refused, never merged.
    # - legacy_clock_reopen_forbidden: the work must leave clock ownership
    #   (clock switches, native pay authorizations, the legacy source and the
    #   period cutoffs) exactly as it found it; otherwise it rolls back.
    # - duplicate_payment_blocked: one live correction payment per obligation,
    #   until a completed cancellation retires it.
    #
    # An identical repeat returns the original outcome without running the
    # work again. A retry after an interrupted run finds the saved start row,
    # keeps its evidence and runs the work once to completion.
    class LegacyContinuityGuard
      CONTRACT = "timekeeping_cutover_legacy_continuity.v1"
      ACTION_TYPES = %w[correction cancellation receipt].freeze
      CLOCK_SWITCH_KEYS = [ Timekeeping::PhoneClock::SWITCH_KEY, "timekeeping.cutoff_controls" ].freeze

      LEDGER_RECORD_TYPE = "LegacyContinuityLedger"
      STARTED_ACTION = "timekeeping_cutover#legacy_work_started"
      COMPLETED_ACTION = "timekeeping_cutover#legacy_work_completed"
      ACTOR_NAME = "Cutover continuity guard"
      ADVISORY_LOCK_NAMESPACE = 710_893
      OUTCOME_MAX_BYTES = 4096

      KEY_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._:-]{7,127}\z/
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      OBLIGATION_PATTERN = /\A([a-z][a-z_]{2,31}):([A-Za-z0-9][A-Za-z0-9._-]{0,63})\z/
      RECORD_ID_PATTERN = /\A[1-9]\d{0,18}\z/

      MESSAGES = {
        "invalid_request" => "The late legacy work request is not valid.",
        "prior_period_scope_required" => "Late legacy work is allowed only for a period that ended before the native start date.",
        "evidence_conflict" => "That idempotency key was already used with different evidence.",
        "legacy_clock_reopen_forbidden" => "Late legacy work cannot change clock ownership or reopen the legacy clock.",
        "duplicate_payment_blocked" => "This obligation already has a live payment. Cancel it before paying again.",
        "obligation_not_found" => "The target obligation was not found for this company.",
        "obligation_period_mismatch" => "The period does not match the target obligation's period."
      }.freeze

      # A refusal carries a stable code and a fixed message: never a name,
      # an address or an amount.
      class Refusal < StandardError
        attr_reader :code

        def initialize(code)
          @code = code
          super(MESSAGES.fetch(code))
        end
      end

      Request = Data.define(:action_type, :target_obligation_key, :period_start, :period_end, :idempotency_key, :evidence_sha256) do
        def fingerprint
          Digest::SHA256.hexdigest(JSON.generate([ action_type, target_obligation_key, period_start.iso8601, period_end.iso8601, evidence_sha256 ]))
        end
      end

      # verdict: :proceed (new), :resume (started earlier, never completed) or
      # :replay (already completed). code is set only when allowed is false.
      Decision = Data.define(:allowed, :verdict, :code)
      # status: :completed, :resumed or :replayed.
      Result = Data.define(:status, :outcome, :evidence_sha256, :started_entry_id, :completed_entry_id)

      # Everything a rehearsal or verification may touch and must leave as it
      # found it, plus the proof that nothing went out.
      module Isolation
        WATCHED_TABLES = %w[
          audit_logs worker_statement_links worker_statement_requests payroll_late_correction_dispositions
          payroll_late_correction_deliveries native_time_pay_authorizations company_module_switches
          external_workforce_snapshots external_workforce_snapshot_records time_tracking_correction_dispositions
          time_tracking_sources timekeeping_cutoffs pay_periods payroll_items employee_documents employee_account_links
        ].freeze
        OUTBOUND_EVENTS = /\A(?:deliver\.action_mailer|enqueue\.active_job|enqueue_at\.active_job)\z/
        THREAD_KEY = :timekeeping_cutover_isolation

        class OutboundAttempt < StandardError; end

        # Prepended once to PortalNotifications::Transport; inert unless an
        # isolated run is active on this thread.
        module TransportTripwire
          def deliver(*, **)
            counters = Thread.current[THREAD_KEY]
            return super unless counters

            counters[:transport] += 1
            raise OutboundAttempt, "Outbound delivery is forbidden during a continuity rehearsal."
          end
        end

        module_function

        # Runs the block inside a savepoint that is always rolled back, then
        # compares per-table row counts and highest IDs for the company
        # before and after. Returns [block result, proof].
        def run(company)
          install_tripwire!
          counters = { mail: 0, jobs: 0, transport: 0 }
          previous = Thread.current[THREAD_KEY]
          before = snapshot(company)
          result = nil
          subscriber = ActiveSupport::Notifications.subscribe(OUTBOUND_EVENTS) do |name, *|
            counters[name.include?("action_mailer") ? :mail : :jobs] += 1
          end
          Thread.current[THREAD_KEY] = counters
          begin
            ActiveRecord::Base.transaction(requires_new: true) do
              result = yield
              raise ActiveRecord::Rollback
            end
          ensure
            Thread.current[THREAD_KEY] = previous
            ActiveSupport::Notifications.unsubscribe(subscriber)
          end
          after = snapshot(company)
          changed = WATCHED_TABLES.reject { |table| before.fetch(table) == after.fetch(table) }
          proof = {
            "rolled_back" => true,
            "watched_tables" => WATCHED_TABLES.size,
            "persisted_changes" => changed,
            "outbound" => counters.transform_keys(&:to_s),
            "clean" => changed.empty? && counters.values.all?(&:zero?)
          }
          [ result, proof ]
        end

        def snapshot(company)
          WATCHED_TABLES.index_with do |table|
            rows = Arel::Table.new(table)
            query = rows.project(Arel.star.count, rows[:id].maximum).where(rows[:company_id].eq(company.id))
            ActiveRecord::Base.connection.select_rows(query).first.map(&:to_i)
          end
        end

        def install_tripwire!
          singleton = PortalNotifications::Transport.singleton_class
          singleton.prepend(TransportTripwire) unless singleton.ancestors.include?(TransportTripwire)
        end
      end

      # A digest of everything that says who owns the clock: the clock
      # switches, native pay authorizations, the legacy time source and the
      # period cutoffs. Equal before and after means nothing was reopened.
      def self.clock_fingerprint(company)
        company_id = company.id
        state = {
          "switches" => CompanyModuleSwitch.where(company_id: company_id, key: CLOCK_SWITCH_KEYS).order(:id)
            .pluck(:id, :key, :turned_on_at, :turned_off_at),
          "authorizations" => NativeTimePayAuthorization.where(company_id: company_id).order(:id)
            .pluck(:id, :starts_on, :ends_on, :revoked_at),
          "legacy_sources" => TimeTrackingSource.where(company_id: company_id).order(:id)
            .pluck(:id, :active, :cutoff_enforcement_starts_on),
          "cutoffs" => TimekeepingCutoff.where(company_id: company_id).order(:id)
            .pluck(:id, :cutoff_source, :override_cutoff_at, :notice_version)
        }
        Digest::SHA256.hexdigest(JSON.generate(state.as_json))
      end

      attr_reader :company, :native_effective_on

      # clock_probe is injectable so a rehearsal can prove the reopen refusal
      # without touching real clock state.
      def initialize(company:, native_effective_on:, clock_probe: self.class.method(:clock_fingerprint))
        @company = company
        @native_effective_on = parse_date!(native_effective_on)
        @clock_probe = clock_probe
      end

      def build_request(action_type:, target_obligation_key:, period_start:, period_end:, idempotency_key:, evidence_sha256:)
        action = action_type.to_s
        key = target_obligation_key.to_s
        match = OBLIGATION_PATTERN.match(key)
        valid = ACTION_TYPES.include?(action) && match && KEY_PATTERN.match?(idempotency_key.to_s) &&
          SHA256_PATTERN.match?(evidence_sha256.to_s) && (!known_kind?(match[1]) || RECORD_ID_PATTERN.match?(match[2]))
        raise Refusal.new("invalid_request") unless valid

        start = parse_date!(period_start)
        finish = parse_date!(period_end)
        raise Refusal.new("invalid_request") if finish < start

        Request.new(action_type: action, target_obligation_key: key, period_start: start, period_end: finish,
          idempotency_key: idempotency_key.to_s, evidence_sha256: evidence_sha256.to_s)
      end

      # Read-only. Says whether the request may proceed, be replayed or
      # resumed, or why it is refused.
      def evaluate(request)
        decision!(coerce(request))
      rescue Refusal => refusal
        Decision.new(allowed: false, verdict: nil, code: refusal.code)
      end

      # Runs the block once for a new or interrupted request and returns the
      # saved outcome for a repeat. The block receives the request and returns
      # a small Hash of ids, codes, counts and totals (never names, addresses
      # or account numbers). It runs in its own savepoint with the clock
      # fingerprint checked before and after, so a violation undoes it.
      def process!(request)
        raise ArgumentError, "process! needs the work as a block" unless block_given?

        Current.prevent_view_as_side_effects!
        request = coerce(request)
        decision = ActiveRecord::Base.transaction(requires_new: true) do
          lock!(request)
          found = decision!(request)
          record_ledger!(STARTED_ACTION, request, { "phase" => "started" }) if found.verdict == :proceed
          found
        end
        return replayed(request) if decision.verdict == :replay

        ActiveRecord::Base.transaction(requires_new: true) do
          lock!(request)
          current = decision!(request)
          next replayed(request) if current.verdict == :replay

          before = @clock_probe.call(company)
          outcome = normalize_outcome(yield(request))
          raise Refusal.new("legacy_clock_reopen_forbidden") unless before == @clock_probe.call(company)

          started = key_entries(request.idempotency_key).first
          completed = record_ledger!(COMPLETED_ACTION, request, {
            "phase" => "completed", "outcome" => outcome, "outcome_sha256" => Digest::SHA256.hexdigest(JSON.generate(outcome)),
            "started_entry_id" => started.id, "clock_fingerprint" => before
          })
          Result.new(status: decision.verdict == :resume ? :resumed : :completed, outcome: outcome,
            evidence_sha256: request.evidence_sha256, started_entry_id: started.id, completed_entry_id: completed.id)
        end
      end

      def ledger_summary(idempotency_key)
        entries = key_entries(idempotency_key)
        { started: entries.count { |entry| entry.action == STARTED_ACTION },
          completed: entries.count { |entry| entry.action == COMPLETED_ACTION } }
      end

      # Proves all four properties inside a savepoint that is rolled back:
      # correction, cancellation and receipt, an identical repeat, an
      # interrupted retry, a conflicting retry, a duplicate payment, the
      # boundary, and a simulated clock reopen. Writes nothing that survives
      # and sends nothing. Returns a report of codes, counts and digests.
      def rehearse
        checks = []
        _, proof = Isolation.run(company) do
          checks = run_rehearsal_checks
          nil
        end
        checks << { "key" => "rollback_isolation", "passed" => proof.fetch("clean"), "detail" => proof }
        {
          "contract" => CONTRACT,
          "company_id" => company.id,
          "native_effective_on" => native_effective_on.iso8601,
          "checks" => checks,
          "passed" => checks.all? { |check| check.fetch("passed") }
        }
      end

      private

      def known_kind?(kind)
        %w[payroll_item late_correction].include?(kind)
      end

      def parse_date!(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        Date.iso8601(value.to_s)
      rescue Date::Error
        raise Refusal.new("invalid_request")
      end

      def coerce(request)
        return request if request.is_a?(Request)

        build_request(**request.to_h.symbolize_keys)
      rescue ArgumentError, NoMethodError
        raise Refusal.new("invalid_request")
      end

      def decision!(request)
        raise Refusal.new("prior_period_scope_required") unless request.period_end < native_effective_on

        obligation = obligation_for!(request)
        entries = key_entries(request.idempotency_key)
        if entries.any?
          raise Refusal.new("evidence_conflict") unless entries.first.metadata["request_fingerprint"] == request.fingerprint

          completed = entries.any? { |entry| entry.action == COMPLETED_ACTION }
          return Decision.new(allowed: true, verdict: completed ? :replay : :resume, code: nil)
        end

        if request.action_type == "correction" &&
            (obligation[:settled] || live_correction_keys(request.target_obligation_key).any?)
          raise Refusal.new("duplicate_payment_blocked")
        end

        Decision.new(allowed: true, verdict: :proceed, code: nil)
      end

      # A known obligation must exist in this company and cover exactly the
      # declared period. Anything else is tracked by the ledger alone.
      def obligation_for!(request)
        kind, id = OBLIGATION_PATTERN.match(request.target_obligation_key).captures
        case kind
        when "payroll_item"
          item = PayrollItem.where(company_id: company.id).includes(:pay_period).find_by(id: id)
          raise Refusal.new("obligation_not_found") unless item

          check_period!(request, item.pay_period)
          { settled: false }
        when "late_correction"
          disposition = PayrollLateCorrectionDisposition.where(company_id: company.id).includes(:pay_period).find_by(id: id)
          raise Refusal.new("obligation_not_found") unless disposition

          check_period!(request, disposition.pay_period)
          { settled: disposition.delivered? }
        else
          { settled: false }
        end
      end

      def check_period!(request, period)
        raise Refusal.new("obligation_period_mismatch") unless period.start_date == request.period_start && period.end_date == request.period_end
        raise Refusal.new("prior_period_scope_required") unless period.end_date < native_effective_on
      end

      # Idempotency keys whose correction is still the live payment: started
      # (in flight) or completed, and not yet retired by a completed
      # cancellation.
      def live_correction_keys(obligation_key)
        live = []
        ledger_scope.where("metadata ->> 'target_obligation_key' = ?", obligation_key).oldest_first.each do |entry|
          action = entry.metadata["action_type"]
          if action == "correction" && entry.action == STARTED_ACTION
            live |= [ entry.metadata["idempotency_key"] ]
          elsif action == "cancellation" && entry.action == COMPLETED_ACTION
            live = []
          end
        end
        live
      end

      def ledger_scope
        AuditLog.where(company_id: company.id, record_type: LEDGER_RECORD_TYPE, action: [ STARTED_ACTION, COMPLETED_ACTION ])
      end

      def key_entries(idempotency_key)
        ledger_scope.where("metadata ->> 'idempotency_key' = ?", idempotency_key).oldest_first.to_a
      end

      def replayed(request)
        entries = key_entries(request.idempotency_key)
        started = entries.first
        completed = entries.find { |entry| entry.action == COMPLETED_ACTION }
        Result.new(status: :replayed, outcome: completed.metadata.fetch("outcome"), evidence_sha256: started.metadata.fetch("evidence_sha256"),
          started_entry_id: started.id, completed_entry_id: completed.id)
      end

      # One lock per obligation (so two keys can't both pass the duplicate
      # check) and one per key (so a repeat waits for the first run), in a
      # fixed order.
      def lock!(request)
        [ request.target_obligation_key, request.idempotency_key ].each do |name|
          ActiveRecord::Base.connection.execute(
            ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, hashtext(?))", ADVISORY_LOCK_NAMESPACE, "#{company.id}:#{name}" ])
          )
        end
      end

      def normalize_outcome(outcome)
        raise ArgumentError, "The late legacy work must return a Hash outcome" unless outcome.is_a?(Hash)

        normalized = JSON.parse(JSON.generate(outcome))
        raise Refusal.new("invalid_request") if JSON.generate(normalized).bytesize > OUTCOME_MAX_BYTES

        normalized
      end

      def record_ledger!(action, request, extra)
        AuditLog.record!(
          actor: AuditActor.system_job(ACTOR_NAME), user: nil, organization_id: company.organization_id, company_id: company.id,
          action: action, record_type: LEDGER_RECORD_TYPE, record_id: nil, event_category: "payroll",
          metadata: {
            "idempotency_key" => request.idempotency_key, "action_type" => request.action_type,
            "target_obligation_key" => request.target_obligation_key, "period_start" => request.period_start.iso8601,
            "period_end" => request.period_end.iso8601, "evidence_sha256" => request.evidence_sha256,
            "request_fingerprint" => request.fingerprint, "native_effective_on" => native_effective_on.iso8601
          }.merge(extra)
        )
      end

      # --- Rehearsal ---

      def digest(label)
        Digest::SHA256.hexdigest("cutover-continuity-rehearsal:#{company.id}:#{native_effective_on.iso8601}:#{label}")
      end

      def rehearsal_request(action, label, obligation:, evidence: label, period_end: native_effective_on - 1)
        build_request(action_type: action, target_obligation_key: "rehearsal:#{digest(obligation)[0, 16]}",
          period_start: period_end - 13, period_end: period_end, idempotency_key: "rehearse-#{digest(label)[0, 24]}",
          evidence_sha256: digest("evidence-#{evidence}"))
      end

      def refusal_code
        yield
        nil
      rescue Refusal => refusal
        refusal.code
      end

      def run_rehearsal_checks
        checks = []
        clock_before = @clock_probe.call(company)
        runs = Hash.new(0)
        work = ->(label) { ->(_request) { runs[label] += 1; { "applied" => label, "count" => runs[label] } } }

        # Correction, then an identical repeat that must not run the work again.
        correction = rehearsal_request("correction", "correction-1", obligation: "o1")
        first = process!(correction, &work.call("correction-1"))
        repeat = process!(correction, &work.call("correction-1"))
        checks << check("correction_prior_period", first.status == :completed && runs["correction-1"] == 1 &&
          ledger_summary(correction.idempotency_key) == { started: 1, completed: 1 })
        checks << check("identical_repeat_returns_original", repeat.status == :replayed && runs["correction-1"] == 1 &&
          repeat.outcome == first.outcome && repeat.completed_entry_id == first.completed_entry_id &&
          repeat.evidence_sha256 == correction.evidence_sha256 &&
          ledger_summary(correction.idempotency_key) == { started: 1, completed: 1 })

        # An interrupted run leaves the saved start; the retry completes it once.
        interrupted = rehearsal_request("correction", "correction-2", obligation: "o2")
        crashed = begin
          process!(interrupted) { raise IOError, "simulated interruption" }
          false
        rescue IOError
          true
        end
        saved = ledger_summary(interrupted.idempotency_key)
        started_id = key_entries(interrupted.idempotency_key).first&.id
        resumed = process!(interrupted, &work.call("correction-2"))
        checks << check("interrupted_retry_resumes_original", crashed && saved == { started: 1, completed: 0 } &&
          resumed.status == :resumed && resumed.started_entry_id == started_id && runs["correction-2"] == 1 &&
          ledger_summary(interrupted.idempotency_key) == { started: 1, completed: 1 })

        # The same key with different evidence is refused and changes nothing.
        conflicting = rehearsal_request("correction", "correction-1", obligation: "o1", evidence: "other")
        before = ledger_summary(correction.idempotency_key)
        code = refusal_code { process!(conflicting, &work.call("conflict")) }
        checks << check("conflicting_retry_refused", code == "evidence_conflict" && runs["conflict"].zero? &&
          ledger_summary(correction.idempotency_key) == before, "code" => code)

        # Cancellation and receipt, then one replacement and a duplicate.
        cancellation = process!(rehearsal_request("cancellation", "cancellation-1", obligation: "o1"), &work.call("cancellation-1"))
        receipt = process!(rehearsal_request("receipt", "receipt-1", obligation: "o1"), &work.call("receipt-1"))
        checks << check("cancellation_and_receipt_prior_period", cancellation.status == :completed && receipt.status == :completed)
        replacement = process!(rehearsal_request("correction", "correction-3", obligation: "o1"), &work.call("correction-3"))
        second = refusal_code { process!(rehearsal_request("correction", "correction-4", obligation: "o1"), &work.call("correction-4")) }
        duplicate = refusal_code { process!(rehearsal_request("correction", "correction-5", obligation: "o2"), &work.call("correction-5")) }
        checks << check("duplicate_payment_refused", replacement.status == :completed && second == "duplicate_payment_blocked" &&
          duplicate == "duplicate_payment_blocked" && runs["correction-4"].zero? && runs["correction-5"].zero?,
          "replacement_after_cancellation" => replacement.status.to_s, "second_live_payment" => second, "second_key_same_obligation" => duplicate)

        # Boundary: on, across and after native_effective_on, for every action.
        codes = ACTION_TYPES.flat_map do |action|
          [ native_effective_on, native_effective_on + 6, native_effective_on - 1 ].map do |period_end|
            verdict = evaluate(rehearsal_request(action, "scope-#{action}-#{period_end}", obligation: "scope", period_end: period_end))
            verdict.code || "allowed"
          end
        end
        expected = ACTION_TYPES.flat_map { %w[prior_period_scope_required prior_period_scope_required allowed] }
        checks << check("prior_period_scope_enforced", codes == expected, "codes" => codes.tally)

        # The clock: nothing changed for real, and a simulated change is refused.
        simulated = self.class.new(company: company, native_effective_on: native_effective_on, clock_probe: counter_probe)
        reopen = rehearsal_request("correction", "reopen-1", obligation: "o3")
        reopen_code = refusal_code { simulated.process!(reopen, &work.call("reopen")) }
        checks << check("legacy_clock_not_reopened", clock_before == @clock_probe.call(company) && reopen_code == "legacy_clock_reopen_forbidden" &&
          ledger_summary(reopen.idempotency_key) == { started: 1, completed: 0 }, "simulated_reopen" => reopen_code)
        checks
      end

      def counter_probe
        calls = 0
        ->(_company) { (calls += 1).to_s }
      end

      def check(key, passed, detail = {})
        { "key" => key, "passed" => passed ? true : false }.merge(detail.empty? ? {} : { "detail" => detail })
      end
    end
  end
end
