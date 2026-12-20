# frozen_string_literal: true

module Timekeeping
  module PeriodOwnershipFence
    # The admin side of the two-sided handshake (p3.16, #889):
    # begin_activation / complete_activation and begin_rollback /
    # complete_rollback. Every step runs under the Organization -> Company ->
    # switch lock chain (Timekeeping::Cutoff.with_controls_enabled_company) and then the
    # fence row FOR UPDATE, so it waits for in-flight native and external
    # writes and every writer that starts later sees the new state.
    #
    # - request_id makes a retried step a replay; reusing it for a different
    #   step or generation is refused.
    # - expected_generation is the generation the caller last saw. A stale
    #   caller is refused with 409 stale_fence_generation and the refusal is
    #   recorded, so a delayed retry can never reopen a fenced writer.
    # - A refused completion is recorded as an event and leaves the state
    #   where it was (an interrupted activation stays activating_native with
    #   both writers closed).
    class Transitions
      UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      AIRE_PERIOD_START_DAYS = [ 1, 16 ].freeze
      STEP_EVENT_TYPES = {
        "begin_activation" => %w[activation_begun],
        "complete_activation" => %w[activation_completed activation_refused],
        "begin_rollback" => %w[rollback_begun],
        "complete_rollback" => %w[rollback_completed rollback_refused]
      }.freeze

      Result = Data.define(:fence, :event, :replayed, :release)

      def initialize(company:, authorize:, now: Time.current)
        @company = company
        @authorize = authorize
        @now = now
      end

      def begin_activation(request_id:, native_effective_on:, expected_generation:, reason:, time_tracking_source_id: nil,
                           clearance_digest: nil)
        step("begin_activation", request_id, expected_generation, reason) do |ctx|
          fence = ctx.fence
          if fence && fence.state != "legacy_only"
            raise Error.new("transition_not_allowed", "A handoff is already #{fence.state.humanize.downcase}. Complete or roll it back first.",
              status: :conflict, details: { state: fence.state, activation_generation: fence.activation_generation })
          end
          effective_on = parse_effective_on!(native_effective_on)
          source = bind_source!(ctx.company, time_tracking_source_id)
          validate_effective_date!(ctx.company, effective_on, source)

          # An open native shift would deadlock the handoff: once the fence is
          # up the worker may not be able to clock out the way the boundary
          # needs. Refuse before any fence row is created or changed so the
          # worker can clock out and the operator can retry cleanly.
          open_shifts = TimekeepingShift.where(company_id: ctx.company.id).active.count
          if open_shifts.positive?
            raise Error.new("native_in_flight_unaccounted",
              "Close active native shifts before beginning a period ownership handoff.",
              status: :conflict, details: { native_in_flight: { "open_shifts" => open_shifts } })
          end

          # Hard readiness gate (p3.17, #890): unexplained differences,
          # undelivered payments, delayed legacy receipts, or invalid
          # routed-forward obligations MUST stop the switch before any fence
          # row is created or advanced.
          readiness_error = handoff_readiness_error(
            company: ctx.company,
            effective_on: effective_on,
            fence: fence,
            clearance_digest: clearance_digest,
            allowed_generations: [ ctx.generation ]
          )
          raise readiness_error if readiness_error

          attributes = {
            native_effective_on: effective_on, state: "activating_native",
            activation_generation: ctx.generation + 1, time_tracking_source: source,
            external_source_key: source&.source_type, fence_nonce: SecureRandom.hex(16),
            external_fenced_at: nil, external_fence_checksum: nil, external_in_flight_accounted_at: nil,
            native_fenced_at: @now, native_in_flight_accounted_at: nil, activated_at: nil, rolled_back_at: nil,
            updated_by_user: ctx.actor
          }
          saved = if fence
            fence.update!(attributes)
            fence
          else
            TimekeepingPeriodOwnershipFence.create!(attributes.merge(company_id: ctx.company.id))
          end
          applied(ctx, saved, "activation_begun", from: "legacy_only", inventory: native_inventory(ctx.company, effective_on))
        end
      end

      def complete_activation(request_id:, expected_generation:, external_fence_verification:, reason:, clearance_digest: nil)
        step("complete_activation", request_id, expected_generation, reason) do |ctx|
          fence = require_fence!(ctx)
          inventory = native_inventory(ctx.company, fence.native_effective_on)
          # Every refusal with a fence is recorded (event and audit), whether it
          # comes before the proof (wrong state, changed source, a pay period
          # created across the date while activating) or from the proof itself.
          precheck = completion_precheck(ctx.company, fence)
          next refused(ctx, fence, "activation_refused", precheck, inventory, external_fence_verification) if precheck

          refusal = activation_refusal(ctx.company, fence, fence.time_tracking_source, inventory, external_fence_verification, clearance_digest)
          next refused(ctx, fence, "activation_refused", refusal, inventory, external_fence_verification) if refusal.is_a?(Error)

          fence.update!(
            state: "native_active", external_fenced_at: refusal[:fenced_at], external_fence_checksum: refusal[:checksum],
            external_in_flight_accounted_at: refusal[:accounted_at], native_in_flight_accounted_at: @now,
            activated_at: @now, rolled_back_at: nil, updated_by_user: ctx.actor
          )
          applied(ctx, fence, "activation_completed", from: "activating_native", inventory: inventory,
            proof: refusal[:proof], checksum: refusal[:checksum])
        end
      end

      def begin_rollback(request_id:, expected_generation:, reason:)
        step("begin_rollback", request_id, expected_generation, reason) do |ctx|
          fence = require_fence!(ctx)
          unless fence.state.in?(%w[activating_native native_active])
            raise Error.new("transition_not_allowed", "There is no native handoff to roll back.",
              status: :conflict, details: { state: fence.state, activation_generation: fence.activation_generation })
          end

          from = fence.state
          fence.update!(
            state: "rolling_back_to_legacy", activation_generation: fence.activation_generation + 1,
            fence_nonce: SecureRandom.hex(16), native_fenced_at: @now, native_in_flight_accounted_at: nil,
            updated_by_user: ctx.actor
          )
          applied(ctx, fence, "rollback_begun", from: from, inventory: native_inventory(ctx.company, fence.native_effective_on))
        end
      end

      def complete_rollback(request_id:, expected_generation:, reason:)
        step("complete_rollback", request_id, expected_generation, reason) do |ctx|
          fence = require_fence!(ctx)
          inventory = native_inventory(ctx.company, fence.native_effective_on)
          unless fence.state == "rolling_back_to_legacy"
            next refused(ctx, fence, "rollback_refused", state_error(fence, "rollback_not_in_progress", "No rollback is waiting to be completed."),
              inventory, nil)
          end
          if inventory.fetch("unhandled").positive?
            error = Error.new("native_in_flight_unaccounted",
              "Native Payroll still has open shifts, uncommitted native periods or native shifts no pay period has picked up. Close or commit them before the external writer resumes.",
              status: :conflict, details: { native_in_flight: inventory.slice("open_shifts", "unclosed_native_periods", "unclosed_native_period_ids", "uncovered_native_shifts") })
            next refused(ctx, fence, "rollback_refused", error, inventory, nil)
          end

          # Read before the update clears activated_at: true when this rollback
          # aborts an activation that never reached native_active.
          aborted_activation = fence.activated_at.nil?
          fence.update!(
            state: "legacy_only", native_in_flight_accounted_at: @now, rolled_back_at: @now,
            external_fenced_at: nil, external_fence_checksum: nil, external_in_flight_accounted_at: nil,
            activated_at: nil, updated_by_user: ctx.actor
          )
          # The issued release is kept on the event, so a replay of this request
          # returns it byte for byte (same released_at, checksum and signature),
          # whenever it runs and even after the source's secret is rotated. It
          # holds no secret: dates, counts, a checksum and an HMAC signature.
          released_at = @now.iso8601
          release = release_for(fence, inventory, released_at)
          result = applied(ctx, fence, "rollback_completed", from: "rolling_back_to_legacy", inventory: inventory,
            proof: { "released_at" => released_at, "aborted_activation" => aborted_activation, "external_release" => release })
          Result.new(fence: result.fence, event: result.event, replayed: false, release: release)
        end
      end

      private

      Context = Struct.new(:company, :actor, :fence, :generation, :request_id, :reason, keyword_init: true)

      def step(name, raw_request_id, raw_generation, raw_reason)
        request_id = raw_request_id.to_s.strip.downcase
        raise Error.new("invalid_request_id", "Refresh and try again.") unless request_id.match?(UUID_FORMAT)

        reason = raw_reason.to_s.strip
        raise Error.new("invalid_reason", "Enter a reason for this step.") if reason.blank?
        if reason.length > TimekeepingPeriodOwnershipFenceEvent::REASON_MAX
          raise Error.new("invalid_reason", "Keep the reason under #{TimekeepingPeriodOwnershipFenceEvent::REASON_MAX} characters.")
        end

        expected = parse_generation!(raw_generation)
        outcome = with_transition_locks(name, request_id) do |locked_company|
          actor = @authorize.call(locked_company)
          fence = TimekeepingPeriodOwnershipFence.where(company_id: locked_company.id).lock("FOR UPDATE").first
          replay = replay_result(locked_company, fence, name, request_id)
          next replay if replay

          generation = fence&.activation_generation || 0
          if expected != generation
            next stale(locked_company, fence, actor, name, request_id, reason, expected, generation)
          end

          yield Context.new(company: locked_company, actor: actor, fence: fence, generation: generation,
            request_id: request_id, reason: reason)
        end
        raise outcome if outcome.is_a?(Error)

        outcome
      rescue ActiveRecord::RecordNotUnique
        replay = with_transition_locks(name, request_id) { |locked_company| authorized_replay(locked_company, name, request_id) }
        return replay if replay

        raise Error.new("transition_conflict", "Another handoff step won the concurrent update. Refresh and try again.", status: :conflict)
      end

      # FOR NO KEY UPDATE conflicts with the phone clock and kiosk's Company
      # FOR SHARE lock, so a first fence row cannot be created while a
      # concurrent clock_in! is deciding there is no fence. It stays
      # compatible with FOR KEY SHARE holders and keeps the lock order.
      #
      # Two steps also run with Phone clock or cutoff controls off, under the
      # Phone clock family advisory lock in ModuleSwitch#transition's order:
      # - begin_activation for a company whose active external source keeps
      #   Phone clock off (ModuleSwitch.single_clock_conflict?), and
      # - begin_rollback / complete_rollback aborting an activation that never
      #   completed (PeriodOwnershipFence.abortable?), so an operator is never
      #   stranded before the client approves the kiosk wording. The rollback
      #   drain checks still apply. Once that abort has completed, only a
      #   retry of the very complete_rollback request that finished it may run
      #   (PeriodOwnershipFence.abort_replayable?), so a lost response can be
      #   replayed with its release; anything else stays switched off.
      # Every other step needs both switches.
      UNSWITCHED_STEPS = {
        "begin_activation" => :armable?,
        "begin_rollback" => :abortable?,
        "complete_rollback" => :abortable?
      }.freeze

      def with_transition_locks(name, request_id, &block)
        gate = UNSWITCHED_STEPS[name]
        return with_unswitched_company(gate, name, request_id, &block) if gate && !Timekeeping::Cutoff.controls_enabled?(@company)

        Timekeeping::Cutoff.with_controls_enabled_company(@company, company_lock: "FOR NO KEY UPDATE") do |locked_company|
          raise ModuleSwitch::Off, "This module is off" unless PeriodOwnershipFence.dark_open_company?(locked_company)

          yield locked_company
        end
      end

      def with_unswitched_company(gate, name, request_id)
        TimekeepingPeriodOwnershipFence.transaction do
          locked_org = OrganizationLock.acquire!(@company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR NO KEY UPDATE").find(@company.id)
          ModuleSwitch.acquire_family_advisory_locks!([ [ locked_company.id, ModuleSwitch::PHONE_CLOCK_KEY ] ])
          locked_company.association(:organization).target = locked_org
          allowed = PeriodOwnershipFence.public_send(gate, locked_company) ||
            (name == "complete_rollback" && PeriodOwnershipFence.abort_replayable?(locked_company, request_id: request_id))
          raise ModuleSwitch::Off, "This module is off" unless locked_company.organization_id == locked_org.id && allowed

          yield locked_company
        end
      end

      def authorized_replay(locked_company, name, request_id)
        @authorize.call(locked_company)
        fence = TimekeepingPeriodOwnershipFence.where(company_id: locked_company.id).lock("FOR UPDATE").first
        replay_result(locked_company, fence, name, request_id)
      end

      def parse_generation!(raw)
        value = Integer(raw.to_s, 10)
        raise ArgumentError if value.negative?

        value
      rescue ArgumentError, TypeError
        raise Error.new("invalid_generation", "Send the activation generation you last saw.")
      end

      # A recorded request id answers again without changing anything.
      def replay_result(company, fence, name, request_id)
        event = TimekeepingPeriodOwnershipFenceEvent.find_by(company_id: company.id, request_id: request_id)
        return unless event

        same_step = if event.event_type == "stale_generation_rejected"
          event.external_proof["submitted_step"] == name
        else
          STEP_EVENT_TYPES.fetch(name).include?(event.event_type)
        end
        raise Error.new("request_reused", "This request was already used for a different step.", status: :conflict) unless same_step
        if event.outcome == "refused"
          return Error.new(event.refusal_code, "This request was already refused (#{event.refusal_code}). Use a new request after fixing the cause.",
            status: :conflict, details: { request_id: request_id, replayed: true })
        end

        # A release is only ever signed for the generation the fence is still
        # at: once a later activation has started, an old request id replays the
        # recorded event without minting a release for the new generation.
        release = if event.event_type == "rollback_completed" && fence &&
            fence.state == "legacy_only" && fence.activation_generation == event.activation_generation
          # The release as issued, never re-signed with the current secret, in
          # the same canonical key order as the first response (jsonb reorders).
          issued = event.external_proof["external_release"]
          if issued
            ExternalProof.canonical_release(issued)
          else
            release_for(fence, event.native_inventory, event.external_proof["released_at"] || event.created_at.iso8601)
          end
        end
        Result.new(fence: fence, event: event, replayed: true, release: release)
      end

      def stale(company, fence, actor, name, request_id, reason, expected, generation)
        error = Error.new("stale_fence_generation",
          "This request is for generation #{expected}, but the fence is at generation #{generation}. Refresh and start again.",
          status: :conflict, details: { current_generation: generation, requested_generation: expected })
        return error unless fence

        # The step is kept so a replay of this request id for another step is
        # request_reused, not this refusal.
        record_event(company, fence, actor, "stale_generation_rejected", "refused", from: fence.state, to: fence.state,
          request_id: request_id, reason: reason, refusal_code: error.code, inventory: {}, proof: { "submitted_step" => name },
          checksum: nil)
        error
      end

      def require_fence!(ctx)
        ctx.fence || raise(Error.new("fence_not_found", "No ownership handoff has been started for this company.", status: :not_found))
      end

      def state_error(fence, code, message)
        Error.new(code, message, status: :conflict, details: { state: fence.state, activation_generation: fence.activation_generation })
      end

      # Why completion is refused before the proof is read, or nil: the fence
      # isn't activating, the active source changed, or a pay period spanning
      # native_effective_on was created while activating (it would end up
      # owned by neither writer).
      def completion_precheck(company, fence)
        unless fence.state == "activating_native"
          return state_error(fence, "activation_not_in_progress", "No activation is waiting to be completed.")
        end

        ensure_source_unchanged!(company, fence)
        spanning = NativeInventory.boundary_spanning_period_ids(company.id, fence.native_effective_on)
        return if spanning.empty?

        Error.new("boundary_overlaps_pay_period",
          "A pay period spans #{fence.native_effective_on.iso8601}. Change its dates or void it before the handoff completes.",
          status: :conflict, details: { pay_period_ids: spanning.first(25) })
      rescue Error => e
        e
      end

      def activation_refusal(company, fence, source, inventory, verification, clearance_digest = nil)
        if inventory.fetch("open_shifts").positive?
          return Error.new("native_in_flight_unaccounted",
            "Native Payroll has open shifts. Close them before native timekeeping takes over.",
            status: :conflict, details: { native_in_flight: inventory.slice("open_shifts") })
        end

        readiness_error = handoff_readiness_error(
          company: company,
          effective_on: fence.native_effective_on,
          fence: fence,
          clearance_digest: clearance_digest,
          allowed_generations: [ fence.activation_generation, [ fence.activation_generation - 1, 0 ].max ].uniq
        )
        return readiness_error if readiness_error

        # A company without an external source has nothing to fence on that side.
        return local_proof(fence) unless source

        ExternalProof.verify!(verification, fence: fence, source: source, now: @now)
      rescue Error => e
        e
      end

      def handoff_readiness_error(company:, effective_on:, fence:, clearance_digest:, allowed_generations:)
        evaluation = Timekeeping::HandoffRehearsal::ReadinessEvaluator.evaluate(
          company: company,
          native_effective_on: effective_on,
          fence: fence,
          now: @now
        )
        if evaluation.blocked?
          return Error.new(
            "handoff_readiness_blocked",
            "Resolve blocking handoff readiness checks (#{evaluation.blocking_codes.join(', ')}) before activating native timekeeping.",
            status: :conflict,
            details: {
              blocking_codes: evaluation.blocking_codes,
              blocking_count: evaluation.blocking_count,
              inventory_checksum: evaluation.inventory_checksum
            }
          )
        end

        return nil if clearance_digest.blank?

        digest = clearance_digest.to_s.strip.downcase
        matching = TimekeepingHandoffRehearsal.where(
          company_id: company.id,
          native_effective_on: effective_on,
          mode: "readiness_check",
          outcome: "cleared",
          clearance_digest: digest,
          fence_generation: allowed_generations
        ).order(id: :desc).first

        return nil if matching && ActiveSupport::SecurityUtils.secure_compare(matching.inventory_checksum, evaluation.inventory_checksum)

        Error.new(
          "stale_handoff_clearance",
          "The rehearsal clearance no longer matches the current handoff inventory. Re-run readiness evaluation before activating.",
          status: :conflict,
          details: {
            expected_inventory_checksum: evaluation.inventory_checksum,
            requested_clearance_digest: digest
          }
        )
      end

      def release_for(fence, inventory, released_at)
        ExternalProof.release_payload(fence: fence, source: fence.time_tracking_source, native_inventory: inventory,
          now: Time.iso8601(released_at))
      end

      def local_proof(fence)
        proof = { "external_source" => "none", "native_effective_on" => fence.native_effective_on.iso8601,
                  "activation_generation" => fence.activation_generation }
        { proof: proof, checksum: TimeTracking::CanonicalPayload.checksum(proof), fenced_at: @now, accounted_at: @now }
      end

      # A source added or removed after the handshake began changes what the
      # external side must prove, so the handshake has to start again.
      def ensure_source_unchanged!(company, fence)
        active = TimeTrackingSource.where(company_id: company.id, active: true).first
        return fence.time_tracking_source if active&.id == fence.time_tracking_source_id

        raise Error.new("external_source_changed",
          "The active time tracking source changed during the handoff. Roll back and start again.", status: :conflict)
      end

      def bind_source!(company, requested_id)
        source = TimeTrackingSource.where(company_id: company.id, active: true).first
        if requested_id.present? && requested_id.to_s != source&.id.to_s
          raise Error.new("source_mismatch", "That is not this company's active time tracking source.")
        end

        source
      end

      def parse_effective_on!(raw)
        text = raw.to_s
        raise ArgumentError unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(text)
      rescue ArgumentError, Date::Error
        raise Error.new("invalid_effective_date", "Choose the date native timekeeping takes over (YYYY-MM-DD).")
      end

      def validate_effective_date!(company, effective_on, source)
        if effective_on < PayrollBusinessClock.today
          raise Error.new("invalid_effective_date", "Choose today or a later date for the handoff.")
        end
        if source&.source_type == "aire_services" && AIRE_PERIOD_START_DAYS.exclude?(effective_on.day)
          raise Error.new("invalid_effective_date", "Choose the first or sixteenth of a month: the external source's pay periods start on those days.")
        end

        spanning = NativeInventory.boundary_spanning_period_ids(company.id, effective_on)
        return if spanning.empty?

        raise Error.new("boundary_overlaps_pay_period",
          "A pay period spans #{effective_on.iso8601}. Choose the first day of a pay period.",
          details: { pay_period_ids: spanning.first(25) })
      end

      def native_inventory(company, effective_on)
        NativeInventory.snapshot(company_id: company.id, native_effective_on: effective_on)
      end

      def applied(ctx, fence, event_type, from:, inventory:, proof: {}, checksum: nil)
        event = record_event(ctx.company, fence, ctx.actor, event_type, "applied", from: from, to: fence.state,
          request_id: ctx.request_id, reason: ctx.reason, refusal_code: nil, inventory: inventory, proof: proof, checksum: checksum)
        Result.new(fence: fence, event: event, replayed: false, release: nil)
      end

      # The refusal is written first; the caller raises it after the
      # transaction commits so the record is kept.
      def refused(ctx, fence, event_type, error, inventory, verification)
        proof = verification.respond_to?(:to_unsafe_h) ? verification.to_unsafe_h : verification
        proof = proof.is_a?(Hash) ? proof.deep_stringify_keys.except("signature").slice(*refusal_proof_keys) : {}
        record_event(ctx.company, fence, ctx.actor, event_type, "refused", from: fence.state, to: fence.state,
          request_id: ctx.request_id, reason: ctx.reason, refusal_code: error.code, inventory: inventory, proof: proof, checksum: nil)
        error
      end

      def refusal_proof_keys
        %w[contract_version direction native_effective_on activation_generation external_writes_fenced fenced_from_work_date
           fenced_at accounted_at in_flight checksum]
      end

      def record_event(company, fence, actor, event_type, outcome, from:, to:, request_id:, reason:, refusal_code:, inventory:, proof:, checksum:)
        event = TimekeepingPeriodOwnershipFenceEvent.create!(
          company_id: company.id, fence: fence, actor_user: actor, event_type: event_type, outcome: outcome,
          refusal_code: refusal_code, from_state: from, to_state: to, activation_generation: fence.activation_generation,
          native_effective_on: fence.native_effective_on, request_id: request_id, proof_checksum: checksum,
          external_proof: proof, native_inventory: inventory, reason: reason
        )
        record_audit!(company, actor, event)
        event
      end

      def record_audit!(company, actor, event)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "timekeeping_period_ownership_fence##{event.event_type}", record_type: "TimekeepingPeriodOwnershipFenceEvent",
          record_id: event.id, subject_name: "Native timekeeping handoff from #{event.native_effective_on.iso8601}",
          event_category: "configuration",
          metadata: {
            outcome: event.outcome, refusal_code: event.refusal_code, from_state: event.from_state, to_state: event.to_state,
            activation_generation: event.activation_generation, native_effective_on: event.native_effective_on.iso8601,
            proof_checksum: event.proof_checksum, reason: event.reason, request_id: event.request_id
          }
        )
      end
    end
  end
end
