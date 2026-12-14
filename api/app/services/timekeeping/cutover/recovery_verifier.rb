# frozen_string_literal: true

module Timekeeping
  module Cutover
    # Rehearses recovery of the AIRE -> native time handoff in both directions
    # (p4.01, #892) without touching anything. The whole run happens inside a
    # savepoint that is always rolled back, with the transaction forced
    # read-only, and the report states how many rows changed (it must be none).
    #
    # The two-sided period ownership fence (p3.16, #889) may not be deployed
    # yet. The state machine is therefore rehearsed on FenceModel, an
    # in-memory mirror of the fence's rules, and the report says so:
    # `rehearsal_mode` is "in_memory_contract" and those checks are simulated.
    # Evidence about the real fence is kept apart under `live_fence`: whether
    # the deployed states still match the mirror and whether the company's
    # recorded fence can really be rolled back (it cannot while native writes
    # are in flight, or when no fence is recorded). A driver backed by the
    # real transitions can be passed as `driver_factory:`; the mode then reads
    # "live_fence_driver" and the same checks apply.
    #
    # Rehearsed:
    #   a) an interrupted activation with zero observed native punches stays
    #      fenced (neither clock writes new periods) and rolls back cleanly
    #   b) an earlier activation retry is refused (stale_fence_generation) and
    #      can never reopen both clocks
    #   c) a clean rollback restores legacy ownership, and one with unhandled
    #      native writes is refused and stays fenced
    #   d) every open payable item keeps one owner, and last-legacy actions stay
    #      permitted, at every step
    class RecoveryVerifier
      REPORT_VERSION = 1
      LEGACY_OWNER = HandoffInventory::LEGACY_OWNER
      NATIVE_OWNER = HandoffInventory::NATIVE_OWNER

      Step = Data.define(:scenario, :step, :outcome, :code, :state, :generation, :external_clock_open, :native_clock_open,
        :owner_regime, :legacy_actions_permitted, :item_ownership_ok)

      # In-memory mirror of TimekeepingPeriodOwnershipFence's state machine.
      # Generation rises on begin_activation and begin_rollback; every request
      # carries the generation its caller last saw and a stale one is refused
      # without changing anything.
      class FenceModel
        STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
        ENFORCING_STATES = %w[activating_native native_active rolling_back_to_legacy].freeze

        Outcome = Data.define(:applied, :code)

        attr_reader :state, :generation, :settled_regime, :observed_native_punches, :unhandled_native_writes

        def initialize(native_effective_on:, state: "legacy_only", generation: 0, settled_regime: nil)
          raise ArgumentError, "unknown fence state #{state}" unless STATES.include?(state)

          @native_effective_on = native_effective_on
          @state = state
          @generation = generation
          @settled_regime = settled_regime || (state == "native_active" ? NATIVE_OWNER : LEGACY_OWNER)
          @observed_native_punches = 0
          @unhandled_native_writes = 0
        end

        def begin_activation(expected_generation:)
          return stale if expected_generation != generation
          return refuse("transition_not_allowed") unless state == "legacy_only"

          @state = "activating_native"
          @generation += 1
          applied
        end

        def complete_activation(expected_generation:, external_fence_verified:)
          return stale if expected_generation != generation
          return refuse("activation_not_in_progress") unless state == "activating_native"
          return refuse("external_fence_unverified") unless external_fence_verified

          @state = "native_active"
          @settled_regime = NATIVE_OWNER
          applied
        end

        def begin_rollback(expected_generation:)
          return stale if expected_generation != generation
          return refuse("transition_not_allowed") unless %w[activating_native native_active].include?(state)

          @state = "rolling_back_to_legacy"
          @generation += 1
          applied
        end

        def complete_rollback(expected_generation:)
          return stale if expected_generation != generation
          return refuse("rollback_not_in_progress") unless state == "rolling_back_to_legacy"
          return refuse("native_in_flight_unaccounted") if unhandled_native_writes.positive?

          @state = "legacy_only"
          @settled_regime = LEGACY_OWNER
          applied
        end

        # Native writes seen while the native clock was open. They must be
        # accounted for before a rollback may complete.
        def record_native_punches(count)
          @observed_native_punches += count
          @unhandled_native_writes += count
        end

        def account_native_writes!
          @unhandled_native_writes = 0
        end

        # Whether each clock may write a period that starts on or after the
        # native effective date. Both close while a handoff step is in flight.
        def external_clock_open?(period_start = @native_effective_on)
          period_start < @native_effective_on || state == "legacy_only"
        end

        def native_clock_open?(period_start = @native_effective_on)
          period_start >= @native_effective_on && state == "native_active"
        end

        def active_clocks_count(period_start = @native_effective_on)
          [ external_clock_open?(period_start), native_clock_open?(period_start) ].count(true)
        end

        # Fences never close a period that ends before the effective date.
        def legacy_action_permitted?(period_start)
          period_start < @native_effective_on || state == "legacy_only"
        end

        # The one regime that owns an item for a period at the given start.
        # Ownership changes only when a handoff completes, never mid-step.
        def owner_regime(period_start)
          period_start < @native_effective_on ? LEGACY_OWNER : settled_regime
        end

        private

        def applied
          Outcome.new(true, nil)
        end

        def refuse(code)
          Outcome.new(false, code)
        end

        def stale
          refuse("stale_fence_generation")
        end
      end

      # Counts the rows a company owns in every table the handoff touches, so a
      # rehearsal can state that nothing persisted.
      module Fingerprint
        module_function

        def capture(company)
          tables(company).transform_values do |relation|
            klass = relation.klass
            updated = klass.column_names.include?("updated_at") ? relation.maximum(:updated_at)&.utc&.iso8601(6) : nil
            [ relation.count, relation.maximum(:id), updated ]
          end
        end

        def tables(company)
          scope = ->(klass) { klass.where(company_id: company.id) }
          relations = {
            "pay_periods" => scope.call(PayPeriod), "payroll_items" => scope.call(PayrollItem),
            "check_events" => scope.call(CheckEvent), "non_employee_checks" => scope.call(NonEmployeeCheck),
            "time_tracking_imports" => scope.call(TimeTrackingImport),
            "time_tracking_sources" => scope.call(TimeTrackingSource),
            "aire_payroll_calendar_periods" => scope.call(AirePayrollCalendarPeriod),
            "aire_payroll_calendar_publications" => AirePayrollCalendarPublication.where(
              aire_payroll_calendar_period_id: AirePayrollCalendarPeriod.where(company_id: company.id).select(:id)
            ),
            "payroll_late_correction_dispositions" => scope.call(PayrollLateCorrectionDisposition),
            "payroll_late_correction_deliveries" => scope.call(PayrollLateCorrectionDelivery),
            "native_time_pay_applications" => scope.call(NativeTimePayApplication),
            "timekeeping_shifts" => scope.call(TimekeepingShift)
          }
          if HandoffInventory::FenceSeam.deployed?
            relations["timekeeping_period_ownership_fences"] = scope.call(::TimekeepingPeriodOwnershipFence)
          end
          relations
        end

        def diff(before, after)
          (before.keys | after.keys).filter_map { |table| table if before[table] != after[table] }.sort
        end
      end

      def initialize(company:, native_effective_on:, rehearsal_only: true, driver_factory: nil)
        unless rehearsal_only == true
          raise ArgumentError, "RecoveryVerifier only runs as a rolled-back rehearsal (rehearsal_only: true)"
        end

        @company = company
        @native_effective_on = coerce_date!(native_effective_on)
        @rehearsal_mode = driver_factory ? "live_fence_driver" : "in_memory_contract"
        @driver_factory = driver_factory || ->(effective_on) { FenceModel.new(native_effective_on: effective_on) }
        @steps = []
        @checks = []
        @live_fence = { "status" => HandoffInventory::FENCE_NOT_YET_DEPLOYED, "verified" => false }
      end

      attr_reader :company, :native_effective_on, :rehearsal_mode

      def call
        before = Fingerprint.capture(company)
        report = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("SET LOCAL transaction_read_only = on")
          report = run
          raise ActiveRecord::Rollback
        end
        changed = Fingerprint.diff(before, Fingerprint.capture(company))
        record("zero_persisted_changes", changed.empty?, changed.empty? ? "No rows changed." : "Changed tables: #{changed.join(', ')}",
          evidence: "persistence")
        finalize(report, changed)
      end

      private

      def run
        @items = ownership_probes
        @legacy_starts = @items.select { |i| i[:owner] == LEGACY_OWNER }.map { |i| i[:period_start] }.uniq
        interrupted_activation
        stale_activation_retry
        rollback_from_native_active
        check_across_steps
        check_live_fence
        { "items" => @items.size }
      end

      # -- scenarios ---------------------------------------------------------

      # (a) Activation begins, never completes, and no native punch is seen.
      def interrupted_activation
        fence = new_driver
        step(fence, "interrupted_activation", "begin_activation") { fence.begin_activation(expected_generation: 0) }
        zero = fence.observed_native_punches.zero?
        fenced = fence.active_clocks_count.zero? && fence.state == "activating_native"
        step(fence, "interrupted_activation", "complete_activation_without_external_fence") do
          fence.complete_activation(expected_generation: 1, external_fence_verified: false)
        end
        still_fenced = fence.active_clocks_count.zero? && fence.state == "activating_native"
        record("interrupted_activation_zero_punches_stays_fenced", zero && fenced && still_fenced,
          "state=#{fence.state} observed_native_punches=#{fence.observed_native_punches} " \
          "active_clocks=#{fence.active_clocks_count}")

        step(fence, "interrupted_activation", "begin_rollback") { fence.begin_rollback(expected_generation: 1) }
        step(fence, "interrupted_activation", "complete_rollback") { fence.complete_rollback(expected_generation: 2) }
        record("interrupted_activation_rolls_back_cleanly",
          fence.state == "legacy_only" && fence.external_clock_open? && !fence.native_clock_open? &&
            fence.owner_regime(@native_effective_on) == LEGACY_OWNER,
          "state=#{fence.state} owner=#{fence.owner_regime(@native_effective_on)}")
      end

      # (b) An earlier activation request replayed after the fence moved on.
      def stale_activation_retry
        fence = new_driver
        step(fence, "stale_activation_retry", "begin_activation") { fence.begin_activation(expected_generation: 0) }
        step(fence, "stale_activation_retry", "begin_rollback") { fence.begin_rollback(expected_generation: 1) }

        mid = [ fence.state, fence.generation ]
        mid_retry = step(fence, "stale_activation_retry", "retry_complete_activation_mid_rollback") do
          fence.complete_activation(expected_generation: 1, external_fence_verified: true)
        end
        mid_unchanged = [ fence.state, fence.generation ] == mid && fence.active_clocks_count.zero?

        step(fence, "stale_activation_retry", "complete_rollback") { fence.complete_rollback(expected_generation: 2) }
        late = [ fence.state, fence.generation ]
        late_complete = step(fence, "stale_activation_retry", "retry_complete_activation_after_rollback") do
          fence.complete_activation(expected_generation: 1, external_fence_verified: true)
        end
        late_begin = step(fence, "stale_activation_retry", "retry_begin_activation_after_rollback") do
          fence.begin_activation(expected_generation: 0)
        end
        late_unchanged = [ fence.state, fence.generation ] == late && fence.native_clock_open? == false

        refused = [ mid_retry, late_complete, late_begin ].all? { |s| s.outcome == "refused" && s.code == "stale_fence_generation" }
        record("stale_activation_retry_rejected_fail_closed", refused && mid_unchanged && late_unchanged,
          "codes=#{[ mid_retry, late_complete, late_begin ].map(&:code).join(',')} state=#{fence.state} generation=#{fence.generation}")

        fresh = step(fence, "stale_activation_retry", "fresh_begin_activation") { fence.begin_activation(expected_generation: fence.generation) }
        record("current_generation_activation_still_allowed", fresh.outcome == "applied" && fence.active_clocks_count.zero?,
          "state=#{fence.state}")
      end

      # (c) Activation completes, native punches arrive, then recovery.
      def rollback_from_native_active
        fence = new_driver
        step(fence, "native_active_rollback", "begin_activation") { fence.begin_activation(expected_generation: 0) }
        step(fence, "native_active_rollback", "complete_activation") do
          fence.complete_activation(expected_generation: 1, external_fence_verified: true)
        end
        fence.record_native_punches(3)
        step(fence, "native_active_rollback", "begin_rollback") { fence.begin_rollback(expected_generation: 1) }
        refused = step(fence, "native_active_rollback", "complete_rollback_with_unhandled_native_writes") do
          fence.complete_rollback(expected_generation: 2)
        end
        record("rollback_refused_while_native_writes_unhandled",
          refused.outcome == "refused" && refused.code == "native_in_flight_unaccounted" &&
            fence.state == "rolling_back_to_legacy" && fence.active_clocks_count.zero?,
          "code=#{refused.code} state=#{fence.state} active_clocks=#{fence.active_clocks_count}")

        fence.account_native_writes!
        step(fence, "native_active_rollback", "complete_rollback") { fence.complete_rollback(expected_generation: 2) }
        record("clean_rollback_restores_legacy_ownership",
          fence.state == "legacy_only" && fence.external_clock_open? && !fence.native_clock_open? &&
            fence.owner_regime(@native_effective_on) == LEGACY_OWNER && fence.unhandled_native_writes.zero?,
          "state=#{fence.state} owner=#{fence.owner_regime(@native_effective_on)}")
      end

      # -- invariants over every recorded step -------------------------------

      def check_across_steps
        worst = @steps.map { |s| [ s.external_clock_open, s.native_clock_open ].count(true) }.max.to_i
        record("never_two_clocks_open", worst <= 1, "max_active_clocks=#{worst}")

        fenced_states = @steps.select { |s| %w[activating_native rolling_back_to_legacy].include?(s.state) }
        record("handoff_steps_close_both_clocks",
          fenced_states.all? { |s| !s.external_clock_open && !s.native_clock_open },
          "fenced_steps=#{fenced_states.size}")

        record("ownership_changes_only_when_a_handoff_completes", ownership_changes_only_at_completion?,
          "steps=#{@steps.size}")

        legacy_failures = @steps.reject(&:legacy_actions_permitted)
        record("last_legacy_actions_remain_permitted", legacy_failures.empty?,
          "legacy_period_starts=#{@legacy_starts.size} steps_closing_them=#{legacy_failures.size}")

        check_single_owner
      end

      # Every open item must have exactly one owner and one paying path, and
      # keep it, as seen through the driver that was actually exercised. An
      # item with no owner or several is a failure, never skipped.
      def check_single_owner
        real = @items.reject { |i| i[:synthetic] }
        unowned = real.select { |i| i[:owner].nil? || i[:paying_path_count] != 1 }
        ownerless = unowned.count { |i| i[:paying_path_count].zero? }
        conflicting = unowned.size - ownerless
        refs = unowned.first(5).map { |i| "#{i[:kind]}##{i[:id]}" }
        bad_steps = @steps.reject(&:item_ownership_ok)
        record("open_items_keep_single_owner", unowned.empty? && bad_steps.empty?,
          "items=#{real.size} ownerless=#{ownerless} conflicting=#{conflicting} steps_losing_ownership=#{bad_steps.size}" \
          "#{refs.any? ? " first=#{refs.join(',')}" : ''}")

        kinds = @items.select { |i| i[:kind].to_s.match?(/check/) }.map { |i| i[:kind] }.uniq
        needed = %w[prepared_payroll_check printed_payroll_check replacement_payroll_check voided_check_awaiting_replacement]
        record("prepared_and_replacement_instruments_keep_owner",
          (needed - kinds).empty? && bad_steps.empty?, "instrument_kinds=#{kinds.size} steps_losing_ownership=#{bad_steps.size}")
      end

      def ownership_changes_only_at_completion?
        @steps.each_cons(2).all? do |before, after|
          next true if before.scenario != after.scenario || before.owner_regime == after.owner_regime

          after.outcome == "applied" && %w[complete_activation complete_rollback].include?(after.step)
        end
      end

      # -- ownership probes --------------------------------------------------

      # Real open items from the company's own inventory, ownerless and
      # conflicting ones included, plus one synthetic item per kind and owner
      # so the checks mean something for a company with none.
      def ownership_probes
        packet = HandoffInventory.new(company: company, native_effective_on: @native_effective_on).call
        real = packet.dig("open_payable_items", "items")
        # Ownership follows the period that pays an item. For a late correction
        # that is its paying target, not the period it came from.
        paying = ->(item) { item["kind"] == "late_correction_disposition" ? item["target_pay_period_id"] : item["pay_period_id"] }
        starts = PayPeriod.where(id: real.filter_map(&paying)).pluck(:id, :start_date).to_h
        probes = real.map do |item|
          owner = item["owner_system"]
          { kind: item["kind"], id: item["id"], owner: owner, paying_path_count: item["paying_path_count"], synthetic: false,
            period_start: starts[paying.call(item)] || (owner == NATIVE_OWNER ? @native_effective_on : @native_effective_on - 1) }
        end
        synthetic = HandoffInventory::PERMITTED_ACTIONS.keys.flat_map do |kind|
          [ { kind: kind, id: 0, owner: LEGACY_OWNER, paying_path_count: 1, synthetic: true, period_start: @native_effective_on - 15 },
            { kind: kind, id: 0, owner: NATIVE_OWNER, paying_path_count: 1, synthetic: true, period_start: @native_effective_on } ]
        end
        probes + synthetic
      end

      # -- live fence evidence -----------------------------------------------

      # Kept apart from the simulated checks. Without a deployed fence there is
      # no live evidence and `live_fence.verified` stays false. With one, a
      # missing record or in-flight native writes mean it is not recoverable.
      def check_live_fence
        return unless HandoffInventory::FenceSeam.deployed?

        real = ::TimekeepingPeriodOwnershipFence
        states = real.const_defined?(:STATES) ? real::STATES : nil
        enforcing = real.const_defined?(:ENFORCING_STATES) ? real::ENFORCING_STATES : nil
        parity = states == FenceModel::STATES && enforcing == FenceModel::ENFORCING_STATES
        record("fence_state_machine_parity", parity,
          "deployed fence states #{states == FenceModel::STATES ? 'match' : 'differ from'} the rehearsal model", evidence: "live_fence")

        recorded = HandoffInventory::FenceSeam.recorded_for(company)
        if recorded.nil?
          record("live_fence_recoverable", false, "no recorded fence for this company", evidence: "live_fence")
          @live_fence = { "status" => "deployed_no_recorded_fence", "verified" => false }
          return
        end

        # Count native writes from the earlier of the two dates, so a recorded
        # date earlier than the one being inventoried cannot hide any.
        recorded_on = parse_date(recorded["native_effective_on"])
        date_matches = recorded_on == @native_effective_on
        in_flight = HandoffInventory.native_in_flight(company: company,
          native_effective_on: [ recorded_on, @native_effective_on ].compact.min)
        record("live_fence_effective_date_matches", date_matches,
          "recorded_native_effective_on #{date_matches ? 'matches' : 'differs from'} the date being rehearsed", evidence: "live_fence")
        recoverable = recorded_recoverable?(recorded) && in_flight["unhandled"].zero?
        record("live_fence_recoverable", recoverable,
          "recorded_state=#{recorded['state']} unhandled_native_writes=#{in_flight['unhandled']}", evidence: "live_fence")
        @live_fence = { "status" => "deployed_recorded", "verified" => parity && recoverable && date_matches,
                        "recorded_state" => recorded["state"], "recorded_generation" => recorded["activation_generation"],
                        "recorded_date_matches" => date_matches, "unhandled_native_writes" => in_flight["unhandled"] }
      end

      def parse_date(value)
        Date.iso8601(value.to_s)
      rescue Date::Error
        nil
      end

      # Replays only the recorded state and generation into the model and walks
      # it back to legacy_only. Never reads or writes anything else.
      def recorded_recoverable?(recorded)
        return false unless FenceModel::STATES.include?(recorded["state"])

        fence = FenceModel.new(native_effective_on: @native_effective_on, state: recorded["state"],
          generation: recorded["activation_generation"].to_i)
        generation = fence.generation
        if %w[activating_native native_active].include?(fence.state)
          return false unless fence.begin_rollback(expected_generation: generation).applied

          generation = fence.generation
        end
        fence.complete_rollback(expected_generation: generation) if fence.state == "rolling_back_to_legacy"
        fence.state == "legacy_only" && fence.active_clocks_count <= 1
      end

      # -- plumbing ----------------------------------------------------------

      def new_driver
        @driver_factory.call(@native_effective_on)
      end

      def step(fence, scenario, name)
        outcome = yield
        row = Step.new(scenario: scenario, step: name, outcome: outcome.applied ? "applied" : "refused", code: outcome.code,
          state: fence.state, generation: fence.generation, external_clock_open: fence.external_clock_open?,
          native_clock_open: fence.native_clock_open?, owner_regime: fence.owner_regime(@native_effective_on),
          legacy_actions_permitted: @legacy_starts.all? { |start| fence.legacy_action_permitted?(start) },
          item_ownership_ok: @items.all? { |item| item_ownership_ok?(fence, item) })
        @steps << row
        row
      end

      def item_ownership_ok?(fence, item)
        return false unless item[:owner] && item[:paying_path_count] == 1

        regime = fence.owner_regime(item[:period_start])
        regime.in?(HandoffInventory::OWNERS) && (item[:owner] != LEGACY_OWNER || regime == LEGACY_OWNER)
      end

      def record(code, passed, detail, evidence: "in_memory_contract")
        @checks << { "code" => code, "passed" => passed == true, "detail" => detail, "evidence" => evidence }
      end

      def finalize(summary, changed)
        simulated = @checks.select { |c| c["evidence"] == "in_memory_contract" }
        packet = {
          "report_version" => REPORT_VERSION,
          "company_id" => company.id,
          "native_effective_on" => @native_effective_on.iso8601,
          "rehearsal_only" => true,
          "rehearsal_mode" => @rehearsal_mode,
          "fence_seam" => HandoffInventory::FenceSeam.deployed? ? "deployed" : HandoffInventory::FENCE_NOT_YET_DEPLOYED,
          "items_rehearsed" => summary.fetch("items"),
          "steps" => @steps.map { |s| s.to_h.transform_keys(&:to_s) },
          "checks" => @checks.sort_by { |c| c["code"] },
          "contract_passed" => simulated.all? { |c| c["passed"] },
          "live_fence" => @live_fence,
          "persisted_changes" => changed,
          "passed" => @checks.all? { |c| c["passed"] }
        }
        packet.merge("digest" => TimeTracking::CanonicalPayload.checksum(packet))
      end

      def coerce_date!(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        Date.iso8601(value.to_s)
      rescue Date::Error
        raise ArgumentError, "native_effective_on must be a date (YYYY-MM-DD)"
      end
    end
  end
end
