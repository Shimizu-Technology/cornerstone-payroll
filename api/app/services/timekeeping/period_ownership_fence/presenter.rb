# frozen_string_literal: true

module Timekeeping
  module PeriodOwnershipFence
    # The fence as the admin API shows it. Dates, counts and state only: no
    # worker names, pay rates or wages, and never the shared secret.
    module Presenter
      EVENT_LIMIT = 20

      module_function

      def show(company:)
        fence = PeriodOwnershipFence.fence_for(company)
        return { fence: nil, state: "unconfigured", contract_version: CONTRACT_VERSION } unless fence

        snapshot(fence)
      end

      # One fence snapshot, as a transition returned it, so a response's fence
      # and any external release describe the same generation. Events go up to
      # the transition's own event.
      def snapshot(fence, through_event: nil)
        { fence: fence_payload(fence), contract_version: CONTRACT_VERSION,
          events: events_payload(fence, through_event: through_event) }
      end

      def inventory(company:)
        fence = PeriodOwnershipFence.fence_for(company)
        return { fence: nil, state: "unconfigured", contract_version: CONTRACT_VERSION } unless fence

        effective_on = fence.native_effective_on
        {
          fence: fence_payload(fence), contract_version: CONTRACT_VERSION,
          native_in_flight: NativeInventory.snapshot(company_id: company.id, native_effective_on: effective_on),
          precreated_native_drafts: NativeInventory.precreated_native_drafts(company.id, effective_on),
          boundary_spanning_period_ids: NativeInventory.boundary_spanning_period_ids(company.id, effective_on)
        }
      end

      def fence_payload(fence)
        payload = {
          id: fence.id, state: fence.state, native_effective_on: fence.native_effective_on.iso8601,
          activation_generation: fence.activation_generation, lock_version: fence.lock_version,
          external_source_key: fence.external_source_key, time_tracking_source_id: fence.time_tracking_source_id,
          external_fenced_at: fence.external_fenced_at&.iso8601, external_fence_checksum: fence.external_fence_checksum,
          external_in_flight_accounted_at: fence.external_in_flight_accounted_at&.iso8601,
          native_fenced_at: fence.native_fenced_at&.iso8601,
          native_in_flight_accounted_at: fence.native_in_flight_accounted_at&.iso8601,
          activated_at: fence.activated_at&.iso8601, rolled_back_at: fence.rolled_back_at&.iso8601,
          updated_at: fence.updated_at.iso8601
        }
        request = external_fence_request(fence)
        payload[:external_fence_request] = request if request
        payload
      end

      # What the external time source must fence and prove for this attempt.
      def external_fence_request(fence)
        return unless fence.state == "activating_native"

        source = fence.time_tracking_source
        {
          contract_version: CONTRACT_VERSION, direction: ExternalProof::DIRECTION,
          source_key: fence.external_source_key, source_connection_uuid: source&.connection_uuid,
          native_effective_on: fence.native_effective_on.iso8601, activation_generation: fence.activation_generation,
          fence_nonce: fence.fence_nonce, required_in_flight_categories: ExternalProof::IN_FLIGHT_CATEGORIES,
          external_proof_required: source.present?
        }
      end

      def events_payload(fence, through_event: nil)
        scope = fence.events.newest_first
        scope = scope.where(id: ..through_event.id) if through_event
        scope.limit(EVENT_LIMIT).map do |event|
          {
            id: event.id, event_type: event.event_type, outcome: event.outcome, refusal_code: event.refusal_code,
            from_state: event.from_state, to_state: event.to_state, activation_generation: event.activation_generation,
            native_effective_on: event.native_effective_on.iso8601, actor_user_id: event.actor_user_id,
            proof_checksum: event.proof_checksum, reason: event.reason, request_id: event.request_id,
            created_at: event.created_at.iso8601
          }
        end
      end
    end
  end
end
