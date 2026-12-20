# frozen_string_literal: true

module Timekeeping
  module HandoffRehearsal
    # Persists immutable clock handoff readiness gate evaluations, pins
    # precreated native drafts, and runs the repeatable end-to-end rehearsal
    # drill (p3.17, #890).
    #
    # Every write runs under the Organization -> Company (FOR NO KEY UPDATE) ->
    # switch lock chain (`Timekeeping::Cutoff.with_controls_enabled_company`) with
    # in-lock capability revalidation (`authorize.call(locked_company)`).
    #
    # Rehearsal drills (`run_end_to_end_rehearsal!`) execute inside a nested
    # savepoint that ALWAYS rolls back, so live payroll, fences, calendars, and
    # obligations are never mutated, no emails are sent, and no money moves;
    # only the immutable rehearsal receipt and AuditLog are persisted.
    class Runner
      UUID_FORMAT = TimekeepingHandoffRehearsal::UUID_FORMAT
      Result = Data.define(:rehearsal, :replayed, :phases) do
        def drill_passed
          rehearsal.summary["drill_passed"] == true
        end
      end

      def initialize(company:, authorize:, now: Time.current)
        @company = company
        @authorize = authorize
        @now = now
      end

      # Live read-only readiness preview (writes no rows).
      def readiness(native_effective_on:, shadow_differences: [], lookback_days: ReadinessEvaluator::DEFAULT_LOOKBACK_DAYS)
        effective_on = HandoffRehearsal.parse_effective_on!(native_effective_on)
        HandoffRehearsal.validate_effective_date!(company: @company, effective_on: effective_on)
        ReadinessEvaluator.evaluate(
          company: @company,
          native_effective_on: effective_on,
          shadow_differences: shadow_differences,
          lookback_days: lookback_days,
          now: @now
        )
      end

      # Runs all 6 checks and persists an immutable gate evaluation / clearance
      # receipt tied to the exact native_effective_on, fence generation, and
      # inventory checksum.
      def evaluate!(request_id:, native_effective_on:, reason:, mode: "readiness_check", shadow_differences: [],
                    lookback_days: ReadinessEvaluator::DEFAULT_LOOKBACK_DAYS)
        key = validate_request_id!(request_id)
        clean_reason = validate_reason!(reason)
        effective_on = HandoffRehearsal.parse_effective_on!(native_effective_on)
        rehearsal_mode = mode.to_s
        unless %w[readiness_check rehearsal_dry_run].include?(rehearsal_mode)
          raise Error.new("invalid_mode", "Mode must be readiness_check or rehearsal_dry_run.")
        end

        with_locked_company(key, rehearsal_mode) do |locked_company, actor, fence|
          HandoffRehearsal.validate_effective_date!(company: locked_company, effective_on: effective_on)
          evaluation = ReadinessEvaluator.evaluate(
            company: locked_company,
            native_effective_on: effective_on,
            fence: fence,
            shadow_differences: shadow_differences,
            lookback_days: lookback_days,
            now: @now
          )
          rehearsal = persist_rehearsal!(
            company: locked_company,
            actor: actor,
            fence: fence,
            request_id: key,
            mode: rehearsal_mode,
            rehearsal_only: rehearsal_mode != "readiness_check",
            reason: clean_reason,
            evaluation: evaluation
          )
          Result.new(rehearsal: rehearsal, replayed: false, phases: nil)
        end
      end

      # Verifies precreated Payroll draft PayPeriods covering >= native_effective_on,
      # refuses any draft with an attached external import or boundary overlap,
      # and records an immutable audit receipt proving external writers cannot
      # claim those drafts once fenced.
      def pin_precreated_drafts!(request_id:, native_effective_on:, reason:)
        key = validate_request_id!(request_id)
        clean_reason = validate_reason!(reason)
        effective_on = HandoffRehearsal.parse_effective_on!(native_effective_on)

        with_locked_demo do |locked_company|
          actor = @authorize.call(locked_company)
          HandoffRehearsal.validate_effective_date!(company: locked_company, effective_on: effective_on)

          spanning = Timekeeping::PeriodOwnershipFence::NativeInventory
            .boundary_spanning_period_ids(locked_company.id, effective_on)
          if spanning.any?
            raise Error.new(
              "boundary_overlaps_pay_period",
              "A pay period spans #{effective_on.iso8601}. Resolve boundary overlap before pinning drafts.",
              status: :conflict,
              details: { pay_period_ids: spanning.first(25) }
            )
          end

          drafts = PayPeriod.where(company_id: locked_company.id)
            .where("correction_status IS DISTINCT FROM 'voided'")
            .where("start_date >= ?", effective_on).order(:start_date, :id).to_a

          attached_imports = TimeTrackingImport.where(company_id: locked_company.id, pay_period_id: drafts.map(&:id))
            .where(status: %w[previewed applied]).group_by(&:pay_period_id)
          if attached_imports.any?
            raise Error.new(
              "precreated_draft_has_external_import",
              "One or more precreated native drafts already hold an external time import. Clear them before pinning to native timekeeping.",
              status: :conflict,
              details: { pay_period_ids: attached_imports.keys.sort }
            )
          end

          candidate_fence = TimekeepingPeriodOwnershipFence.new(
            company_id: locked_company.id,
            native_effective_on: effective_on,
            state: "native_active",
            activation_generation: (Timekeeping::PeriodOwnershipFence.fence_for(locked_company)&.activation_generation || 0) + 1
          )
          pinned = drafts.map do |draft|
            auth = NativeTimePayAuthorization.covering(locked_company.id, draft.start_date, draft.end_date)
            refusal = Timekeeping::PeriodOwnershipFence.external_block_for_fence(fence: candidate_fence, pay_period: draft)
            {
              "pay_period_id" => draft.id,
              "start_date" => draft.start_date.iso8601,
              "end_date" => draft.end_date.iso8601,
              "pay_date" => draft.pay_date.iso8601,
              "period_status" => draft.status,
              "pinned_source" => "native_timekeeping",
              "external_claim_refused" => refusal.present?,
              "external_claim_refused_code" => refusal ? Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE : nil,
              "native_time_pay_authorized" => auth.present?
            }
          end

          AuditLog.record!(
            user: actor,
            organization_id: locked_company.organization_id,
            company_id: locked_company.id,
            action: "timekeeping_handoff_rehearsal#pin_precreated_drafts",
            record_type: "Company",
            record_id: locked_company.id,
            subject_name: "Pin precreated native drafts from #{effective_on.iso8601}",
            event_category: "configuration",
            metadata: {
              request_id: key,
              native_effective_on: effective_on.iso8601,
              pinned_count: pinned.size,
              pay_period_ids: pinned.map { |d| d["pay_period_id"] },
              reason: clean_reason,
              disburses_money: false
            }
          )

          {
            native_effective_on: effective_on.iso8601,
            pinned_count: pinned.size,
            pinned_drafts: pinned,
            external_claim_refused_code: Timekeeping::PeriodOwnershipFence::NATIVE_OWNED_CODE,
            disburses_money: false
          }
        end
      end

      # Repeatable end-to-end rehearsal drill (safe for demo company Harbor Finch
      # #14, `rehearsal_only: true, disburses_money: false`). Exercises all 6
      # required checks, proves failed checks stop the switch, proves resolution
      # + draft pinning + published calendar fencing + routed-forward item
      # invariants clear the gate, executes p3.16 activation + post-activation
      # fence verification (+ optional rollback rehearsal) inside a rolled-back
      # savepoint, and persists the immutable rehearsal receipt.
      def run_end_to_end_rehearsal!(request_id:, native_effective_on:, reason:, include_rollback: true)
        key = validate_request_id!(request_id)
        clean_reason = validate_reason!(reason)
        effective_on = HandoffRehearsal.parse_effective_on!(native_effective_on)

        with_locked_company(key, "rehearsal_e2e") do |locked_company, actor, fence|
          HandoffRehearsal.validate_effective_date!(company: locked_company, effective_on: effective_on)

          drill = execute_isolated_drill!(
            company: locked_company,
            actor: actor,
            fence: fence,
            effective_on: effective_on,
            include_rollback: include_rollback
          )

          rehearsal = persist_rehearsal!(
            company: locked_company,
            actor: actor,
            fence: fence,
            request_id: key,
            mode: "rehearsal_e2e",
            rehearsal_only: true,
            reason: clean_reason,
            evaluation: drill.fetch(:cleared_evaluation),
            extra_summary: {
              "rehearsal_only" => true,
              "disburses_money" => false,
              "live_state_mutated" => false,
              "drill_passed" => drill_passed?(drill.fetch(:phases), include_rollback: include_rollback),
              "phases" => drill.fetch(:phases)
            }
          )

          Result.new(rehearsal: rehearsal, replayed: false, phases: drill.fetch(:phases))
        end
      end

      private

      def with_locked_demo
        raise ModuleSwitch::Off unless HandoffRehearsal.eligible_demo?(@company)

        Timekeeping::Cutoff.with_controls_enabled_company(@company, company_lock: "FOR NO KEY UPDATE") do |locked_company|
          raise ModuleSwitch::Off unless HandoffRehearsal.eligible_demo?(locked_company)

          yield locked_company
        end
      end

      def with_locked_company(request_id, mode)
        with_locked_demo do |locked_company|
          actor = @authorize.call(locked_company)
          existing = TimekeepingHandoffRehearsal.find_by(company_id: locked_company.id, request_id: request_id)
          if existing
            unless existing.mode == mode
              raise Error.new("request_reused", "This request was already used for a different handoff rehearsal action.",
                status: :conflict)
            end
            next Result.new(rehearsal: existing, replayed: true, phases: existing.summary["phases"])
          end

          fence = TimekeepingPeriodOwnershipFence.where(company_id: locked_company.id).lock("FOR SHARE").first
          yield locked_company, actor, fence
        end
      rescue ActiveRecord::RecordNotUnique
        with_locked_demo do |locked_company|
          @authorize.call(locked_company)
          existing = TimekeepingHandoffRehearsal.find_by(company_id: locked_company.id, request_id: request_id)
          if existing && existing.mode == mode
            return Result.new(rehearsal: existing, replayed: true, phases: existing.summary["phases"])
          end
        end
        raise Error.new("rehearsal_conflict", "Another handoff rehearsal used this request concurrently.", status: :conflict)
      end

      def persist_rehearsal!(company:, actor:, fence:, request_id:, mode:, rehearsal_only:, reason:, evaluation:, extra_summary: {})
        summary = evaluation.summary.merge(
          "rehearsal_only" => rehearsal_only,
          "disburses_money" => false
        ).merge(extra_summary)

        rehearsal = TimekeepingHandoffRehearsal.create!(
          company_id: company.id,
          fence: fence,
          actor_user: actor,
          request_id: request_id,
          mode: mode,
          rehearsal_only: rehearsal_only,
          disburses_money: false,
          native_effective_on: evaluation.native_effective_on,
          fence_generation: evaluation.fence_generation,
          outcome: evaluation.outcome,
          blocking_count: evaluation.blocking_count,
          blocking_codes: evaluation.blocking_codes,
          inventory_checksum: evaluation.inventory_checksum,
          clearance_digest: evaluation.clearance_digest,
          check_results: evaluation.checks,
          summary: summary,
          reason: reason,
          created_at: @now
        )

        evaluation.items.each do |item|
          TimekeepingHandoffRehearsalItem.create!(
            company_id: company.id,
            rehearsal: rehearsal,
            check_code: item[:check_code],
            item_key: item[:item_key],
            source_record_type: item[:source_record_type],
            source_record_id: item[:source_record_id],
            status: item[:status],
            blocking: item[:blocking],
            blocking_code: item[:blocking_code],
            disposition: item[:disposition],
            owner_user_id: item[:owner_user_id],
            owner_label: item[:owner_label],
            deadline_on: item[:deadline_on],
            paying_path: item[:paying_path],
            paying_path_count: item[:paying_path_count],
            evidence_checksum: item[:evidence_checksum],
            details: item[:details] || {},
            created_at: @now
          )
        end

        AuditLog.record!(
          user: actor,
          organization_id: company.organization_id,
          company_id: company.id,
          action: "timekeeping_handoff_rehearsal##{mode}",
          record_type: "TimekeepingHandoffRehearsal",
          record_id: rehearsal.id,
          subject_name: "Clock handoff rehearsal for #{evaluation.native_effective_on.iso8601}",
          event_category: "configuration",
          metadata: {
            mode: mode,
            rehearsal_only: rehearsal_only,
            disburses_money: false,
            **summary.slice("drill_passed").symbolize_keys,
            outcome: rehearsal.outcome,
            blocking_count: rehearsal.blocking_count,
            blocking_codes: rehearsal.blocking_codes,
            inventory_checksum: rehearsal.inventory_checksum,
            clearance_digest: rehearsal.clearance_digest,
            fence_generation: rehearsal.fence_generation,
            request_id: request_id,
            reason: reason
          }
        )

        rehearsal
      end

      def drill_passed?(phases, include_rollback:)
        failing = phases.fetch("phase_a_failing_checks", {})
        cleared = phases.fetch("phase_b_cleared_gate", {})
        activation = phases.fetch("phase_c_activation_and_fence_proof", {})
        rollback = phases.fetch("phase_d_rollback_rehearsal", {})

        failing["outcome"] == "blocked" && failing["switch_stopped"] == true &&
          cleared["outcome"] == "cleared" && cleared["precreated_draft_pinned"] == true &&
          cleared["routed_forward_verified"] == true && cleared["routed_forward_paying_path_count"] == 1 &&
          !activation["skipped"] && activation["activated_state"] == "native_active" &&
          activation["prior_calendar_refused_on_native_draft"] == true &&
          activation["delayed_legacy_receipt_path_open"] == true &&
          activation["native_clock_open_on_effective_date"] == true &&
          activation["native_clock_blocked_on_legacy_date"] == true &&
          (!include_rollback || rollback["rolled_back_state"] == "legacy_only")
      end

      def execute_isolated_drill!(company:, actor:, fence:, effective_on:, include_rollback:)
        phases = {}
        cleared_evaluation = nil

        ApplicationRecord.transaction(requires_new: true) do
          legacy_end = effective_on - 1.day
          legacy_start = legacy_end.day >= 16 ? Date.new(legacy_end.year, legacy_end.month, 16) : Date.new(legacy_end.year, legacy_end.month, 1)
          native_end = effective_on.day == 1 ? Date.new(effective_on.year, effective_on.month, 15) : effective_on.end_of_month
          timely_pay_date = legacy_end + 5.days # Within 7-day Guam wage deadline (22 GCA § 3201)

          legacy_period = PayPeriod.where(company_id: company.id)
            .where("correction_status IS DISTINCT FROM 'voided'")
            .where(end_date: legacy_end).order(id: :desc).first ||
            PayPeriod.create!(
              company: company,
              start_date: legacy_start,
              end_date: legacy_end,
              pay_date: timely_pay_date,
              status: "committed",
              committed_at: @now
            )

          native_draft = PayPeriod.where(company_id: company.id)
            .where("correction_status IS DISTINCT FROM 'voided'")
            .where(status: "draft")
            .where("start_date >= ?", effective_on).order(:start_date, :id).first ||
            PayPeriod.create!(
              company: company,
              start_date: effective_on,
              end_date: native_end,
              pay_date: native_end + 5.days,
              status: "draft"
            )

          # Timely native off-cycle/corrective paycheck period whose pay_date
          # satisfies Guam's 7-day statutory wage deadline (22 GCA § 3201) for
          # legacy_period.end_date, even when the next regular native payday is
          # beyond 7 days.
          statutory_deadline = legacy_period.end_date + GUAM_WAGE_DEADLINE_DAYS.days
          timely_corrective_period = PayPeriod.create!(
            company: company,
            start_date: effective_on,
            end_date: effective_on + 1.day,
            pay_date: timely_pay_date,
            cycle: "regular",
            run_purpose: "adjustment",
            run_purpose_source: "operator_selected",
            status: "draft"
          )

          # Build verified p3.14 snapshot & records inside the savepoint.
          snapshot, records = create_drill_snapshot!(company: company, actor: actor, effective_on: effective_on)

          # ── Phase A: Failing checks MUST stop the switch ─────────────────
          ob_diff = create_drill_obligation!(
            company: company, snapshot: snapshot, record: records[:diff],
            kind: "open_settlement_case", status: "pending_review",
            checksum_status: "mismatch", disposition: "checksum_mismatch", reconciliation_status: "checksum_mismatch",
            pay_period: legacy_period, work_date: legacy_period.end_date,
            owner: actor, evidence_summary: { "owner_user_id" => actor.id, "owner_label" => actor.name, "hours_diff" => "2.50" }
          )
          ob_undelivered = create_drill_obligation!(
            company: company, snapshot: snapshot, record: records[:undelivered],
            kind: "pending_payment_attestation", status: "open",
            checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled",
            pay_period: legacy_period, work_date: legacy_period.end_date,
            owner: actor, evidence_summary: { "owner_user_id" => actor.id, "owner_label" => actor.name }
          )
          ob_delayed = create_drill_obligation!(
            company: company, snapshot: snapshot, record: records[:delayed],
            kind: "open_settlement_case", status: "pending_evidence",
            checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled",
            pay_period: legacy_period, work_date: legacy_period.end_date,
            owner: actor, evidence_summary: { "owner_user_id" => actor.id, "owner_label" => actor.name, "delayed_receipt" => true }
          )

          shadow_diff = [ {
            "item_key" => "rehearsal_shadow_hours_diff",
            "hours_diff" => "1.50",
            "amount_cents_diff" => 3750,
            "explained" => false
          } ]

          failing_eval = ReadinessEvaluator.evaluate(
            company: company,
            native_effective_on: effective_on,
            fence: fence,
            shadow_differences: shadow_diff,
            now: @now
          )

          # Prove p3.16 activation is hard-stopped by actually invoking
          # PeriodOwnershipFence::Transitions inside a nested rolled-back savepoint.
          phase_a_proof = verify_phase_a_switch_stopped!(
            company: company,
            actor: actor,
            fence: fence,
            effective_on: effective_on
          )
          switch_stopped_code = phase_a_proof[:code]

          phases["phase_a_failing_checks"] = {
            "outcome" => failing_eval.outcome,
            "blocking_count" => failing_eval.blocking_count,
            "blocking_codes" => failing_eval.blocking_codes,
            "switch_stopped" => switch_stopped_code == "handoff_readiness_blocked",
            "switch_stopped_code" => switch_stopped_code,
            "transitions_step" => phase_a_proof[:step]
          }

          # ── Phase B: Resolve blockers + pin draft + cutoff + routed item ──
          ob_diff.update!(
            obligation_status: "settled",
            checksum_status: "verified",
            recomputed_checksum: ob_diff.original_checksum,
            disposition: "converted",
            reconciliation_status: "reconciled"
          )
          ob_undelivered.update!(obligation_status: "settled")
          ob_delayed.update!(obligation_status: "settled")

          # Add a legacy owed item routed forward to the timely native
          # corrective paycheck period (paying within Guam's 7-day deadline).
          routed_obligation = create_drill_obligation!(
            company: company, snapshot: snapshot, record: records[:routed],
            kind: "excluded_hours_obligation", status: "routed_to_next_period",
            checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled",
            pay_period: legacy_period, target_pay_period: timely_corrective_period,
            destination_kind: "supplemental", work_date: legacy_period.end_date,
            action_due_on: statutory_deadline, owner: actor,
            evidence_summary: {
              "owner_user_id" => actor.id,
              "owner_label" => actor.name,
              "rehearsal_drill" => true
            }
          )

          # Record a carried cutoff row on the native draft to verify p3.15 carry preservation.
          TimekeepingCutoff.find_or_create_by!(company_id: company.id, pay_period_id: native_draft.id) do |cutoff|
            cutoff.cutoff_source = "policy"
            cutoff.notice_version = 1
          end

          resolved_shadow = [ {
            "item_key" => "rehearsal_shadow_hours_diff",
            "hours_diff" => "1.50",
            "amount_cents_diff" => 3750,
            "explained" => true,
            "disposition" => "reconciled_meal_rounding_difference",
            "owner_user_id" => actor.id,
            "owner_label" => actor.name,
            "paying_path" => "not_payable",
            "paying_path_count" => 0
          } ]

          cleared_evaluation = ReadinessEvaluator.evaluate(
            company: company,
            native_effective_on: effective_on,
            fence: fence,
            shadow_differences: resolved_shadow,
            now: @now
          )

          routed_item = cleared_evaluation.items.find { |i| i[:item_key] == "routed_obligation:#{routed_obligation.id}" }
          draft_item = cleared_evaluation.items.find { |i| i[:item_key] == "precreated_draft:#{native_draft.id}" }

          phases["phase_b_cleared_gate"] = {
            "outcome" => cleared_evaluation.outcome,
            "blocking_count" => cleared_evaluation.blocking_count,
            "clearance_digest" => cleared_evaluation.clearance_digest,
            "inventory_checksum" => cleared_evaluation.inventory_checksum,
            "precreated_draft_pinned" => draft_item&.dig(:status) == "pinned",
            "routed_forward_verified" => routed_item&.dig(:status) == "verified",
            "routed_forward_paying_path" => routed_item&.dig(:paying_path),
            "routed_forward_paying_path_count" => routed_item&.dig(:paying_path_count),
            "routed_forward_deadline_on" => routed_item&.dig(:deadline_on)&.iso8601,
            "routed_forward_evidence_checksum" => routed_item&.dig(:evidence_checksum)
          }

          # ── Phase C: Execute p3.16 fence activation + post-activation proof
          if cleared_evaluation.cleared? && (fence.nil? || fence.state == "legacy_only")
            # Evaluate the DB-backed inventory and persist a savepoint-only
            # readiness_check clearance row (rolled back at end of drill) so
            # p3.16 Transitions verifies the real mode='readiness_check'
            # clearance_digest against the DB!
            db_clearance = ReadinessEvaluator.evaluate(
              company: company,
              native_effective_on: effective_on,
              fence: fence,
              now: @now
            )
            TimekeepingHandoffRehearsal.create!(
              company_id: company.id,
              fence: fence,
              actor_user: actor,
              request_id: SecureRandom.uuid,
              mode: "readiness_check",
              rehearsal_only: false,
              disburses_money: false,
              native_effective_on: effective_on,
              fence_generation: db_clearance.fence_generation,
              outcome: "cleared",
              blocking_count: 0,
              blocking_codes: [],
              inventory_checksum: db_clearance.inventory_checksum,
              clearance_digest: db_clearance.clearance_digest,
              check_results: db_clearance.checks,
              summary: db_clearance.summary,
              reason: "Savepoint clearance for rehearsal Phase C",
              created_at: @now
            )

            transitions = Timekeeping::PeriodOwnershipFence::Transitions.new(
              company: company,
              authorize: ->(_locked) { actor },
              now: @now
            )
            begun = transitions.begin_activation(
              request_id: SecureRandom.uuid,
              native_effective_on: effective_on.iso8601,
              expected_generation: fence&.activation_generation || 0,
              reason: "Rehearsal Phase C: begin activation",
              clearance_digest: db_clearance.clearance_digest
            )
            completed = transitions.complete_activation(
              request_id: SecureRandom.uuid,
              expected_generation: begun.fence.activation_generation,
              external_fence_verification: nil,
              reason: "Rehearsal Phase C: complete activation",
              clearance_digest: db_clearance.clearance_digest
            )

            prior_calendar_refusal_code = begin
              Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: native_draft)
              nil
            rescue Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative => e
              e.code
            end
            external_legacy_block = Timekeeping::PeriodOwnershipFence.external_block(pay_period: legacy_period)
            native_open_block = Timekeeping::PeriodOwnershipFence.native_block(
              company: company, work_dates: [ effective_on ], kind: :open
            )
            native_legacy_block = Timekeeping::PeriodOwnershipFence.native_block(
              company: company, work_dates: [ effective_on - 1.day ], kind: :open
            )

            phases["phase_c_activation_and_fence_proof"] = {
              "activated_state" => completed.fence.state,
              "activation_generation" => completed.fence.activation_generation,
              "prior_calendar_refused_on_native_draft" => prior_calendar_refusal_code.present?,
              "prior_calendar_refusal_code" => prior_calendar_refusal_code,
              "delayed_legacy_receipt_path_open" => external_legacy_block.nil?,
              "native_clock_open_on_effective_date" => native_open_block.nil?,
              "native_clock_blocked_on_legacy_date" => native_legacy_block&.code == Timekeeping::PeriodOwnershipFence::BLOCKED_CODE
            }

            # ── Phase D: Rollback rehearsal ────────────────────────────────
            if include_rollback
              rb_begun = transitions.begin_rollback(
                request_id: SecureRandom.uuid,
                expected_generation: completed.fence.activation_generation,
                reason: "Rehearsal Phase D: begin rollback"
              )
              rb_done = transitions.complete_rollback(
                request_id: SecureRandom.uuid,
                expected_generation: rb_begun.fence.activation_generation,
                reason: "Rehearsal Phase D: complete rollback"
              )
              phases["phase_d_rollback_rehearsal"] = {
                "rolled_back_state" => rb_done.fence.state,
                "rollback_generation" => rb_done.fence.activation_generation,
                "external_release_checksum_present" => rb_done.release&.dig("checksum").present?
              }
            end
          else
            phases["phase_c_activation_and_fence_proof"] = {
              "skipped" => true,
              "reason" => cleared_evaluation.blocked? ? "existing_company_blockers_present" : "fence_already_active",
              "fence_state" => fence&.state
            }
          end

          # ALWAYS roll back the drill savepoint so live company data is untouched!
          raise ActiveRecord::Rollback
        end

        { phases: phases, cleared_evaluation: cleared_evaluation }
      end

      def verify_phase_a_switch_stopped!(company:, actor:, fence:, effective_on:)
        result = { code: nil, step: nil }
        ApplicationRecord.transaction(requires_new: true) do
          transitions = Timekeeping::PeriodOwnershipFence::Transitions.new(
            company: company,
            authorize: ->(_locked) { actor },
            now: @now
          )
          begin
            if fence.nil? || fence.state == "legacy_only"
              result[:step] = "begin_activation"
              transitions.begin_activation(
                request_id: SecureRandom.uuid,
                native_effective_on: effective_on.iso8601,
                expected_generation: fence&.activation_generation || 0,
                reason: "Rehearsal Phase A: verify failed checks stop switch"
              )
            elsif fence.state == "activating_native"
              result[:step] = "complete_activation"
              transitions.complete_activation(
                request_id: SecureRandom.uuid,
                expected_generation: fence.activation_generation,
                external_fence_verification: nil,
                reason: "Rehearsal Phase A: verify failed checks stop switch"
              )
            elsif fence.state == "native_active"
              result[:step] = "rollback_then_begin_activation"
              rb_begun = transitions.begin_rollback(
                request_id: SecureRandom.uuid,
                expected_generation: fence.activation_generation,
                reason: "Rehearsal Phase A: savepoint rollback to test activation gate"
              )
              rb_done = transitions.complete_rollback(
                request_id: SecureRandom.uuid,
                expected_generation: rb_begun.fence.activation_generation,
                reason: "Rehearsal Phase A: savepoint complete rollback"
              )
              transitions.begin_activation(
                request_id: SecureRandom.uuid,
                native_effective_on: effective_on.iso8601,
                expected_generation: rb_done.fence.activation_generation,
                reason: "Rehearsal Phase A: verify failed checks stop switch"
              )
            elsif fence.state == "rolling_back_to_legacy"
              result[:step] = "complete_rollback_then_begin_activation"
              rb_done = transitions.complete_rollback(
                request_id: SecureRandom.uuid,
                expected_generation: fence.activation_generation,
                reason: "Rehearsal Phase A: savepoint complete rollback"
              )
              transitions.begin_activation(
                request_id: SecureRandom.uuid,
                native_effective_on: effective_on.iso8601,
                expected_generation: rb_done.fence.activation_generation,
                reason: "Rehearsal Phase A: verify failed checks stop switch"
              )
            end
          rescue Timekeeping::PeriodOwnershipFence::Error => e
            result[:code] = e.code
          end
          raise ActiveRecord::Rollback
        end
        result
      end

      def create_drill_snapshot!(company:, actor:, effective_on:)
        manifest = { "contract_version" => 1, "source_system" => "aire", "drill_effective_on" => effective_on.iso8601 }
        manifest_canonical = ExternalWorkforceHistory::Contract.canonical_json(manifest)
        manifest_sha = ExternalWorkforceHistory::Contract.sha256(manifest_canonical)
        snapshot = ExternalWorkforceSnapshot.create!(
          company_id: company.id,
          source_system: "aire",
          snapshot_key: "rehearsal_#{SecureRandom.hex(6)}",
          contract_version: 1,
          status: "in_progress",
          bundle_sha256: manifest_sha,
          manifest_canonical: manifest_canonical,
          manifest_sha256: manifest_sha,
          expected_record_count: 4,
          started_by_user: actor,
          last_attempt_at: @now
        )

        records = %i[diff undelivered delayed routed].each_with_object({}) do |key, map|
          payload = { "id" => "drill_#{key}_1", "kind" => key.to_s, "effective_on" => effective_on.iso8601 }
          canonical = ExternalWorkforceHistory::Contract.canonical_json(payload)
          sha = ExternalWorkforceHistory::Contract.sha256(canonical)
          map[key] = ExternalWorkforceSnapshotRecord.create!(
            company_id: company.id,
            snapshot_id: snapshot.id,
            source_system: "aire",
            record_type: "payroll_batch_exclusion",
            source_id: "drill_#{key}_1",
            canonical_payload: canonical,
            payload_sha256: sha,
            payload_bytesize: canonical.bytesize,
            chunk_index: 0
          )
        end

        snapshot.update!(status: "completed", completed_at: @now)
        snapshot.update!(status: "verified", verified_at: @now, verified_by_user: actor)
        [ snapshot, records ]
      end

      def create_drill_obligation!(company:, snapshot:, record:, kind:, status:, checksum_status:, disposition:,
                                   reconciliation_status:, pay_period:, work_date:, owner:, evidence_summary:,
                                   target_pay_period: nil, destination_kind: "unassigned", action_due_on: nil)
        recomputed = checksum_status == "mismatch" ? ExternalWorkforceHistory::Contract.sha256("tampered-#{record.source_id}") : record.payload_sha256
        ExternalWorkforcePayrollObligation.create!(
          company_id: company.id,
          external_workforce_snapshot: snapshot,
          snapshot_record: record,
          source_system: "aire",
          obligation_kind: kind,
          source_record_type: "payroll_batch_exclusion",
          source_record_id: "payroll_batch_exclusion:#{record.source_id}",
          raw_source_id: record.source_id,
          pay_period: pay_period,
          target_pay_period: target_pay_period,
          work_period_start: pay_period.start_date,
          work_period_end: pay_period.end_date,
          original_work_date: work_date,
          action_due_on: action_due_on || (pay_period.end_date + GUAM_WAGE_DEADLINE_DAYS.days),
          obligation_status: status,
          destination_kind: destination_kind,
          hours: BigDecimal("2.00"),
          amount_cents: 4400,
          original_checksum: record.payload_sha256,
          recomputed_checksum: recomputed,
          checksum_status: checksum_status,
          disposition: disposition,
          reconciliation_status: reconciliation_status,
          evidence_summary: evidence_summary,
          payment_authority: false,
          read_only_evidence: true,
          reconciled_at: @now
        )
      end

      def validate_request_id!(raw)
        id = raw.to_s.strip.downcase
        return id if id.match?(UUID_FORMAT)

        raise Error.new("invalid_request_id", "Send a valid UUID request_id.")
      end

      def validate_reason!(raw)
        text = raw.to_s.strip
        raise Error.new("invalid_reason", "Enter a reason for this handoff rehearsal action.") if text.blank?
        if text.length > TimekeepingHandoffRehearsal::REASON_MAX
          raise Error.new("invalid_reason", "Keep the reason under #{TimekeepingHandoffRehearsal::REASON_MAX} characters.")
        end

        text
      end
    end
  end
end
