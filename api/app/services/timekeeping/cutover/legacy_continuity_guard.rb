# frozen_string_literal: true

require "bigdecimal"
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
    # Live work reaches it through LiveLegacyWork, and only while the company's
    # period ownership fence is native_active (for_active_cutover). A company
    # without that fence never builds a guard. evaluate never writes, and
    # process! writes only its own append-only ledger rows (audit_logs, no
    # migration).
    #
    # Each refusal is fail-closed with a stable code:
    # - prior_period_scope_required: only a period that ended before
    #   native_effective_on, never one on or across the boundary, and only an
    #   obligation that exists in this company and covers exactly that period.
    # - evidence_conflict: an idempotency key is bound to its first request;
    #   a repeat with anything different is refused, never merged.
    # - legacy_clock_reopen_forbidden: the work must leave clock ownership
    #   (clock switches, native pay authorizations, the legacy source, the
    #   period cutoffs, AIRE cutoff overrides and the period ownership fence)
    #   exactly as it found it.
    # - duplicate_payment_blocked / payment_retired: one live correction
    #   payment per obligation. A completed cancellation names the one
    #   payment key it retires, and a retired key can never run again, not
    #   even to finish an interrupted run.
    #
    # An identical repeat returns the original outcome without running the
    # work again. A retry after an interrupted run finds the saved start row,
    # keeps its evidence and runs the work once to completion, provided its
    # payment is still the live one.
    #
    # The ledger holds digests, IDs, closed codes and counts only: the
    # idempotency keys are stored as SHA-256 digests, the obligation is a
    # record ID in this company, and the outcome is limited to allowlisted
    # structured fields.
    class LegacyContinuityGuard
      CONTRACT = "timekeeping_cutover_legacy_continuity.v1"
      ACTION_TYPES = %w[correction cancellation receipt].freeze
      OBLIGATION_KINDS = %w[payroll_item late_correction late_hours_run].freeze
      REHEARSAL_KIND = "rehearsal"
      CLOCK_SWITCH_KEYS = [ Timekeeping::PhoneClock::SWITCH_KEY, "timekeeping.cutoff_controls" ].freeze

      # Every fence column a handshake step can change, so a same-state change
      # (a new nonce, proof checksum or lock_version) moves the fingerprint.
      FENCE_FINGERPRINT_COLUMNS = %i[
        id state native_effective_on activation_generation fence_nonce external_source_key time_tracking_source_id
        external_fenced_at external_fence_checksum external_in_flight_accounted_at native_fenced_at
        native_in_flight_accounted_at activated_at rolled_back_at lock_version
      ].freeze

      LEDGER_RECORD_TYPE = "LegacyContinuityLedger"
      STARTED_ACTION = "timekeeping_cutover#legacy_work_started"
      COMPLETED_ACTION = "timekeeping_cutover#legacy_work_completed"
      ACTOR_NAME = "Cutover continuity guard"
      ADVISORY_LOCK_NAMESPACE = 710_893

      KEY_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._:-]{7,127}\z/
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      OBLIGATION_PATTERN = /\A([a-z_]{3,32}):([A-Za-z0-9][A-Za-z0-9._-]{0,63})\z/
      RECORD_ID_PATTERN = /\A[1-9]\d{0,18}\z/

      # The only things an outcome may hold: closed codes, record IDs,
      # SHA-256 digests, counts and money totals. No free text, no names.
      # Field names and code values are closed lists, not patterns: a name
      # that is not listed, or a code value that is not listed, is refused.
      OUTCOME_STATUSES = %w[applied cancelled received superseded pending].freeze
      OUTCOME_ID_FIELDS = %w[payment_id payroll_item_id pay_period_id check_id correction_id cancellation_id receipt_id].freeze
      OUTCOME_DIGEST_FIELDS = %w[source_sha256 receipt_sha256 payload_sha256].freeze
      OUTCOME_COUNT_FIELDS = %w[applied_count line_count].freeze
      OUTCOME_TOTAL_FIELDS = %w[paid_total gross_total net_total].freeze
      OUTCOME_CODES = { "result_code" => %w[paid_in_full partial_payment cancelled_in_full receipt_recorded no_change] }.freeze
      # Only a cancellation that actually completed retires its payment.
      CONFIRMED_CANCELLATION_STATUS = "cancelled"
      OUTCOME_TOTAL_PATTERN = /\A-?\d{1,12}(?:\.\d{1,4})?\z/
      OUTCOME_MAX_KEYS = 16

      MESSAGES = {
        "invalid_request" => "The late legacy work request is not valid.",
        "prior_period_scope_required" => "Late legacy work is allowed only for a period that ended before the native start date.",
        "evidence_conflict" => "That idempotency key was already used with different evidence.",
        "legacy_clock_reopen_forbidden" => "Late legacy work cannot change clock ownership or reopen the legacy clock.",
        "duplicate_payment_blocked" => "This obligation already has a live payment. Cancel it before paying again.",
        "payment_retired" => "That payment was cancelled or replaced and cannot run again.",
        "obligation_not_found" => "The target obligation was not found for this company.",
        "obligation_period_mismatch" => "The period does not match the target obligation's period.",
        "rehearsal_requires_isolated_environment" => "Rehearsals write and roll back, so they run only in an isolated rehearsal environment."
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

      Request = Data.define(:action_type, :target_obligation_key, :period_start, :period_end, :idempotency_key, :evidence_sha256,
        :target_payment_idempotency_key) do
        def fingerprint
          Digest::SHA256.hexdigest(JSON.generate([
            action_type, target_obligation_key, period_start.iso8601, period_end.iso8601, evidence_sha256,
            target_payment_idempotency_key && LegacyContinuityGuard.key_digest(target_payment_idempotency_key)
          ]))
        end
      end

      # verdict: :proceed (new), :resume (started earlier, never completed) or
      # :replay (already completed). code is set only when allowed is false.
      Decision = Data.define(:allowed, :verdict, :code)
      # status: :completed, :resumed or :replayed.
      Result = Data.define(:status, :outcome, :evidence_sha256, :started_entry_id, :completed_entry_id)

      # Everything a rehearsal or verification may touch and must leave as it
      # found it, with a fence that refuses every outbound path and a proof
      # that nothing changed or left.
      module Isolation
        WATCHED_TABLES = %w[
          audit_logs worker_statement_links worker_statement_requests payroll_late_correction_dispositions
          payroll_late_correction_deliveries native_time_pay_authorizations company_module_switches
          external_workforce_snapshots external_workforce_snapshot_records time_tracking_correction_dispositions
          time_tracking_sources timekeeping_cutoffs aire_payroll_cutoff_overrides pay_periods payroll_items employee_documents
          employee_account_links timekeeping_kiosk_devices timekeeping_kiosk_sessions
          timekeeping_period_ownership_fences timekeeping_period_ownership_fence_events
        ].freeze
        # Rehearsals roll back, but a sequence still advances and a restored
        # production copy still holds real data, so they run only where
        # nothing real can be reached (RECOVERY_DRILL.md section 4).
        ISOLATED_DEPLOYMENTS = %w[rehearsal staging local].freeze
        THREAD_KEY = :timekeeping_cutover_isolation
        MAIL_FENCE_LOCK = Mutex.new

        class OutboundAttempt < StandardError; end

        # Registered on ActionMailer only while a run is open (counted, so
        # overlapping runs share it) and inert unless a run is active on this
        # thread. It raises before the delivery method runs.
        module MailFence
          def self.delivering_email(_message)
            counters = Thread.current[THREAD_KEY]
            return unless counters

            counters[:mail] += 1
            raise OutboundAttempt, "Outbound mail is forbidden during a continuity rehearsal."
          end
        end

        # Prepended once to ActiveJob::Base (and ActiveJob for bulk enqueues).
        module JobFence
          def enqueue(*)
            counters = Thread.current[THREAD_KEY]
            return super unless counters

            counters[:jobs] += 1
            raise OutboundAttempt, "Enqueuing a job is forbidden during a continuity rehearsal."
          end
        end

        module BulkJobFence
          def perform_all_later(*jobs)
            counters = Thread.current[THREAD_KEY]
            return super unless counters

            counters[:jobs] += jobs.flatten.size
            raise OutboundAttempt, "Enqueuing a job is forbidden during a continuity rehearsal."
          end
        end

        # Prepended once to PortalNotifications::Transport.
        module TransportFence
          def deliver(*, **)
            counters = Thread.current[THREAD_KEY]
            return super unless counters

            counters[:transport] += 1
            raise OutboundAttempt, "Outbound delivery is forbidden during a continuity rehearsal."
          end
        end

        module_function

        # nil when rehearsals may run here, else why not. A production build
        # qualifies only as an isolated rehearsal or staging deployment.
        def containment_problem(env = ENV)
          return unless Rails.env.production?

          deployment = env["DEPLOYMENT_ENV"].to_s
          return "isolated_environment_required" unless ISOLATED_DEPLOYMENTS.include?(deployment)

          if deployment == "rehearsal"
            require Rails.root.join("lib/rehearsal_deployment")
            RehearsalDeployment.validate!(env: env)
          end
          nil
        rescue StandardError
          "isolated_environment_invalid"
        end

        def active?
          Thread.current[THREAD_KEY].present?
        end

        # Runs the block inside a savepoint that is always rolled back, with
        # mail, job and portal-transport sends refused before dispatch and
        # SQL parameter logging off. Compares per-table row counts and
        # highest IDs for the company before and after. Returns
        # [block result, proof]. Refuses outright outside an isolated
        # environment.
        def run(company)
          raise Refusal.new("rehearsal_requires_isolated_environment") if containment_problem

          install_fences!
          counters = { mail: 0, jobs: 0, transport: 0 }
          previous = Thread.current[THREAD_KEY]
          before = snapshot(company)
          result = nil
          Thread.current[THREAD_KEY] = counters
          register_mail_fence!
          begin
            silence_sql do
              ActiveRecord::Base.transaction(requires_new: true) do
                result = yield
                raise ActiveRecord::Rollback
              end
            end
          ensure
            unregister_mail_fence!
            Thread.current[THREAD_KEY] = previous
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

        # Bind values (a worker's name in a denied-link audit write, say)
        # stay out of the SQL log for the length of the block.
        def silence_sql(&block)
          logger = ActiveRecord::Base.logger
          return yield unless logger.respond_to?(:silence)

          logger.silence(Logger::FATAL, &block)
        end

        def snapshot(company)
          TenantScope.with_company(company.id) do
            WATCHED_TABLES.index_with do |table|
              rows = Arel::Table.new(table)
              query = rows.project(Arel.star.count, rows[:id].maximum).where(rows[:company_id].eq(company.id))
              ActiveRecord::Base.connection.select_rows(query).first.map(&:to_i)
            end
          end
        end

        def install_fences!
          fence(ActiveJob::Base, JobFence)
          fence(ActiveJob.singleton_class, BulkJobFence)
          fence(PortalNotifications::Transport.singleton_class, TransportFence)
        end

        def fence(target, mod)
          target.prepend(mod) unless target.ancestors.include?(mod)
        end

        def register_mail_fence!
          MAIL_FENCE_LOCK.synchronize do
            ActionMailer::Base.register_interceptor(MailFence) if mail_fence_runs.zero?
            @mail_fence_runs = mail_fence_runs + 1
          end
        end

        def unregister_mail_fence!
          MAIL_FENCE_LOCK.synchronize do
            @mail_fence_runs = [ mail_fence_runs - 1, 0 ].max
            ActionMailer::Base.unregister_interceptor(MailFence) if mail_fence_runs.zero?
          end
        end

        def mail_fence_runs
          @mail_fence_runs || 0
        end

        def mail_fence_registered?
          Mail.class_variable_get(:@@delivery_interceptors).include?(MailFence)
        end
      end

      def self.key_digest(key)
        Digest::SHA256.hexdigest("cutover-continuity-key:#{key}")
      end

      # The guard for live late legacy work, or nil. Only a native_active
      # period ownership fence (p3.16, #889) has a native start date the
      # legacy side must stay behind; a company with no fence, or a fence in
      # any other state, gets nil and its work runs exactly as before. Live
      # callers read it FOR SHARE under the company lock LiveLegacyWork
      # requires, so no fence transition can start or finish between this
      # read and their commit.
      def self.for_active_cutover(company, lock: nil)
        scope = TimekeepingPeriodOwnershipFence.where(company_id: company.id)
        fence = (lock ? scope.lock(lock) : scope).first
        return unless fence&.state == "native_active" && fence.native_effective_on.present?

        new(company: company, native_effective_on: fence.native_effective_on)
      end

      # A digest of everything that says who owns the clock: the clock
      # switches, native pay authorizations, the legacy time source, the
      # period cutoffs, AIRE's lock-time overrides and the period ownership
      # fence. Equal before and after means nothing was reopened.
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
            .pluck(:id, :cutoff_source, :override_cutoff_at, :notice_version),
          "aire_cutoff_overrides" => AirePayrollCutoffOverride.where(company_id: company_id).order(:id)
            .pluck(:id, :pay_period_id, :action, :cutoff_at, :previous_cutoff_at, :policy_cutoff_at),
          "period_ownership_fences" => TimekeepingPeriodOwnershipFence.where(company_id: company_id).order(:id)
            .pluck(*FENCE_FINGERPRINT_COLUMNS)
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

      def build_request(action_type:, target_obligation_key:, period_start:, period_end:, idempotency_key:, evidence_sha256:,
        target_payment_idempotency_key: nil)
        action = action_type.to_s
        key = target_obligation_key.to_s
        payment_key = target_payment_idempotency_key&.to_s
        payment_key_ok = action == "cancellation" ? KEY_PATTERN.match?(payment_key.to_s) : payment_key.nil?
        valid = ACTION_TYPES.include?(action) && obligation_key_valid?(key) && KEY_PATTERN.match?(idempotency_key.to_s) &&
          SHA256_PATTERN.match?(evidence_sha256.to_s) && payment_key_ok
        raise Refusal.new("invalid_request") unless valid

        start = parse_date!(period_start)
        finish = parse_date!(period_end)
        raise Refusal.new("invalid_request") if finish < start

        Request.new(action_type: action, target_obligation_key: key, period_start: start, period_end: finish,
          idempotency_key: idempotency_key.to_s, evidence_sha256: evidence_sha256.to_s, target_payment_idempotency_key: payment_key)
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
      # a Hash limited to the closed OUTCOME_* field lists: record IDs,
      # digests, counts, totals, a status and a closed result code. It runs in its own savepoint with the clock fingerprint
      # checked before and after, so a violation undoes it.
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

      # Read-only: whether a correction payment started under this key for
      # the obligation (a cancellation can only retire a payment that did).
      def payment_started?(target_obligation_key, payment_idempotency_key)
        ledger_scope.where(action: STARTED_ACTION)
          .where("metadata ->> 'target_obligation_key' = ?", target_obligation_key.to_s)
          .where("metadata ->> 'action_type' = 'correction'")
          .where("metadata ->> 'idempotency_key_sha256' = ?", self.class.key_digest(payment_idempotency_key))
          .exists?
      end

      def ledger_summary(idempotency_key)
        entries = key_entries(idempotency_key)
        { started: entries.count { |entry| entry.action == STARTED_ACTION },
          completed: entries.count { |entry| entry.action == COMPLETED_ACTION } }
      end

      # Proves the properties inside a savepoint that is rolled back:
      # correction, cancellation and receipt, an identical repeat, an
      # interrupted retry, a conflicting retry, a duplicate payment, a
      # retired payment resumed after its replacement, the boundary, and a
      # simulated clock reopen. Writes nothing that survives and sends
      # nothing, and refuses to run outside an isolated environment. Returns
      # a report of codes, counts and digests.
      def rehearse
        problem = Isolation.containment_problem
        return not_run_report(problem) if problem

        checks = []
        _, proof = Isolation.run(company) do
          TenantScope.with_company(company.id) { run_rehearsal_checks(checks) }
        end
        checks << { "key" => "rollback_isolation", "passed" => proof.fetch("clean"), "detail" => proof }
        report_for(checks)
      end

      private

      def not_run_report(reason)
        { "contract" => CONTRACT, "company_id" => company.id, "native_effective_on" => native_effective_on.iso8601,
          "checks" => [], "not_run" => true, "reason" => reason, "incomplete" => true, "passed" => false }
      end

      def report_for(checks)
        { "contract" => CONTRACT, "company_id" => company.id, "native_effective_on" => native_effective_on.iso8601,
          "checks" => checks, "incomplete" => false, "passed" => checks.all? { |check| check.fetch("passed") } }
      end

      def obligation_key_valid?(key)
        match = OBLIGATION_PATTERN.match(key)
        return false unless match

        kind, id = match.captures
        return RECORD_ID_PATTERN.match?(id) if OBLIGATION_KINDS.include?(kind)

        # Synthetic obligations exist only while a rehearsal is running.
        kind == REHEARSAL_KIND && Isolation.active?
      end

      def parse_date!(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        Date.iso8601(value.to_s)
      rescue Date::Error
        raise Refusal.new("invalid_request")
      end

      def coerce(request)
        # A prebuilt Request is revalidated like any other input: Data#with
        # can change a field without going through build_request.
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

          if entries.any? { |entry| entry.action == COMPLETED_ACTION }
            return Decision.new(allowed: true, verdict: :replay, code: nil)
          end

          check_payment!(request, obligation)
          return Decision.new(allowed: true, verdict: :resume, code: nil)
        end

        check_payment!(request, obligation)
        Decision.new(allowed: true, verdict: :proceed, code: nil)
      end

      # A correction (new or resumed) may run only while its payment is
      # neither retired nor shadowed by another live one, and the obligation
      # is not already settled.
      def check_payment!(request, obligation)
        return unless request.action_type == "correction"

        state = payment_state(request.target_obligation_key)
        own = self.class.key_digest(request.idempotency_key)
        raise Refusal.new("payment_retired") if state[:retired].include?(own)
        raise Refusal.new("duplicate_payment_blocked") if obligation[:settled] || (state[:live] - [ own ]).any?
      end

      # A known obligation must exist in this company and cover exactly the
      # declared period; the declared dates are never trusted on their own.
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
        when "late_hours_run"
          run = TimeTrackingLateHoursRun.where(company_id: company.id).includes(:origin_pay_period).find_by(id: id)
          raise Refusal.new("obligation_not_found") unless run

          check_period!(request, run.origin_pay_period)
          { settled: run.applied_at.present? }
        when REHEARSAL_KIND
          raise Refusal.new("invalid_request") unless Isolation.active?

          { settled: false }
        else
          raise Refusal.new("invalid_request")
        end
      end

      def check_period!(request, period)
        raise Refusal.new("obligation_period_mismatch") unless period.start_date == request.period_start && period.end_date == request.period_end
        raise Refusal.new("prior_period_scope_required") unless period.end_date < native_effective_on
      end

      # Per obligation, from the append-only ledger: payment keys that are
      # live (started and not retired) and keys that are retired for good.
      # A cancellation that completed with a confirmed "cancelled" outcome
      # retires exactly the key it names; a "pending" one retires nothing.
      def payment_state(obligation_key)
        live = []
        retired = []
        ledger_scope.where("metadata ->> 'target_obligation_key' = ?", obligation_key).oldest_first.each do |entry|
          meta = entry.metadata
          if meta["action_type"] == "correction" && entry.action == STARTED_ACTION
            live |= [ meta["idempotency_key_sha256"] ] unless retired.include?(meta["idempotency_key_sha256"])
          elsif meta["action_type"] == "cancellation" && entry.action == COMPLETED_ACTION &&
              meta.dig("outcome", "status") == CONFIRMED_CANCELLATION_STATUS
            target = meta["target_payment_key_sha256"]
            live -= [ target ]
            retired |= [ target ]
          end
        end
        { live: live, retired: retired }
      end

      def ledger_scope
        AuditLog.where(company_id: company.id, record_type: LEDGER_RECORD_TYPE, action: [ STARTED_ACTION, COMPLETED_ACTION ])
      end

      def key_entries(idempotency_key)
        ledger_scope.where("metadata ->> 'idempotency_key_sha256' = ?", self.class.key_digest(idempotency_key)).oldest_first.to_a
      end

      def replayed(request)
        entries = key_entries(request.idempotency_key)
        started = entries.first
        completed = entries.find { |entry| entry.action == COMPLETED_ACTION }
        Result.new(status: :replayed, outcome: completed.metadata.fetch("outcome"), evidence_sha256: started.metadata.fetch("evidence_sha256"),
          started_entry_id: started.id, completed_entry_id: completed.id)
      end

      # One lock per obligation (so two keys can't both pass the payment
      # check) and one per key (so a repeat waits for the first run), in a
      # fixed order.
      def lock!(request)
        [ request.target_obligation_key, self.class.key_digest(request.idempotency_key) ].each do |name|
          ActiveRecord::Base.connection.execute(
            ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, hashtext(?))", ADVISORY_LOCK_NAMESPACE, "#{company.id}:#{name}" ])
          )
        end
      end

      # Only allowlisted structured fields survive. Anything else is refused
      # rather than stored, so free text can never reach the ledger.
      def normalize_outcome(outcome)
        raise ArgumentError, "The late legacy work must return a Hash outcome" unless outcome.is_a?(Hash)
        raise Refusal.new("invalid_request") if outcome.empty? || outcome.size > OUTCOME_MAX_KEYS

        outcome.each_with_object({}) do |(key, value), clean|
          name = key.to_s
          normalized = outcome_value(name, value)
          raise Refusal.new("invalid_request") if normalized.nil? || clean.key?(name)

          clean[name] = normalized
        end
      end

      def outcome_value(name, value)
        if name == "status" then value if OUTCOME_STATUSES.include?(value)
        elsif OUTCOME_ID_FIELDS.include?(name)
          value.to_i if (value.is_a?(Integer) || value.is_a?(String)) && RECORD_ID_PATTERN.match?(value.to_s)
        elsif OUTCOME_DIGEST_FIELDS.include?(name) then value if value.is_a?(String) && SHA256_PATTERN.match?(value)
        elsif OUTCOME_COUNT_FIELDS.include?(name) then value if value.is_a?(Integer) && value.between?(0, 1_000_000_000)
        elsif OUTCOME_TOTAL_FIELDS.include?(name) then outcome_total(value)
        elsif OUTCOME_CODES.key?(name) then value if OUTCOME_CODES.fetch(name).include?(value)
        end
      end

      def outcome_total(value)
        text = case value
        when BigDecimal then value.to_s("F")
        when Integer then value.to_s
        when String then value
        end
        text if text && OUTCOME_TOTAL_PATTERN.match?(text)
      end

      # Digests, IDs, dates and closed codes only.
      def record_ledger!(action, request, extra)
        AuditLog.record!(
          actor: AuditActor.system_job(ACTOR_NAME), user: nil, organization_id: company.organization_id, company_id: company.id,
          action: action, record_type: LEDGER_RECORD_TYPE, record_id: nil, event_category: "payroll",
          metadata: {
            "idempotency_key_sha256" => self.class.key_digest(request.idempotency_key), "action_type" => request.action_type,
            "target_obligation_key" => request.target_obligation_key, "period_start" => request.period_start.iso8601,
            "period_end" => request.period_end.iso8601, "evidence_sha256" => request.evidence_sha256,
            "request_fingerprint" => request.fingerprint, "native_effective_on" => native_effective_on.iso8601,
            "target_payment_key_sha256" => (self.class.key_digest(request.target_payment_idempotency_key) if request.target_payment_idempotency_key)
          }.compact.merge(extra)
        )
      end

      # --- Rehearsal ---

      def digest(label)
        Digest::SHA256.hexdigest("cutover-continuity-rehearsal:#{company.id}:#{native_effective_on.iso8601}:#{label}")
      end

      def rehearsal_key(label)
        "rehearse-#{digest(label)[0, 24]}"
      end

      def rehearsal_request(action, label, obligation:, evidence: label, period_end: native_effective_on - 1, cancels: nil)
        build_request(action_type: action, target_obligation_key: "#{REHEARSAL_KIND}:#{digest(obligation)[0, 16]}",
          period_start: period_end - 13, period_end: period_end, idempotency_key: rehearsal_key(label),
          evidence_sha256: digest("evidence-#{evidence}"), target_payment_idempotency_key: (rehearsal_key(cancels) if cancels))
      end

      def refusal_code
        yield
        nil
      rescue Refusal => refusal
        refusal.code
      end

      def run_rehearsal_checks(checks)
        clock_before = @clock_probe.call(company)
        runs = Hash.new(0)
        work = ->(label, status = "applied") { ->(_request) { runs[label] += 1; { "status" => status, "applied_count" => runs[label] } } }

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

        # Cancellation (of one named payment) and receipt, then one replacement and a duplicate.
        cancellation = process!(rehearsal_request("cancellation", "cancellation-1", obligation: "o1", cancels: "correction-1"),
          &work.call("cancellation-1", "cancelled"))
        receipt = process!(rehearsal_request("receipt", "receipt-1", obligation: "o1"), &work.call("receipt-1"))
        checks << check("cancellation_and_receipt_prior_period", cancellation.status == :completed && receipt.status == :completed)
        replacement = process!(rehearsal_request("correction", "correction-3", obligation: "o1"), &work.call("correction-3"))
        second = refusal_code { process!(rehearsal_request("correction", "correction-4", obligation: "o1"), &work.call("correction-4")) }
        duplicate = refusal_code { process!(rehearsal_request("correction", "correction-5", obligation: "o2"), &work.call("correction-5")) }
        checks << check("duplicate_payment_refused", replacement.status == :completed && second == "duplicate_payment_blocked" &&
          duplicate == "duplicate_payment_blocked" && runs["correction-4"].zero? && runs["correction-5"].zero?,
          "replacement_after_cancellation" => replacement.status.to_s, "second_live_payment" => second, "second_key_same_obligation" => duplicate)

        # An interrupted payment that was cancelled and replaced can't be resumed.
        stale = rehearsal_request("correction", "correction-6", obligation: "o4")
        begin
          process!(stale) { raise IOError, "simulated interruption" }
        rescue IOError
          nil
        end
        process!(rehearsal_request("cancellation", "cancellation-2", obligation: "o4", cancels: "correction-6"), &work.call("cancellation-2", "cancelled"))
        process!(rehearsal_request("correction", "correction-7", obligation: "o4"), &work.call("correction-7"))
        retired = refusal_code { process!(stale, &work.call("correction-6")) }
        checks << check("retired_payment_not_resumed", retired == "payment_retired" && runs["correction-6"].zero? &&
          ledger_summary(stale.idempotency_key) == { started: 1, completed: 0 }, "code" => retired)

        # Boundary: on, across and after native_effective_on, for every action.
        codes = ACTION_TYPES.flat_map do |action|
          [ native_effective_on, native_effective_on + 6, native_effective_on - 1 ].map do |period_end|
            verdict = evaluate(rehearsal_request(action, "scope-#{action}-#{period_end}", obligation: "scope", period_end: period_end,
              cancels: ("correction-1" if action == "cancellation")))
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
      rescue StandardError => error
        checks << { "key" => "rehearsal_error", "passed" => false, "detail" => { "error_class" => error.class.name } }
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
