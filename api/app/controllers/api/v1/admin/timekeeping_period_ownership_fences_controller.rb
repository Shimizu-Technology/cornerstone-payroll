# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The dated period ownership fence handshake (p3.16, #889). Firm admins
      # only: a time supervisor, employee, view-as grant or acting session
      # gets 403, and a company the fence isn't open to
      # (PeriodOwnershipFence.dark_open_company?: a live demo, or a real
      # company only while PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED is true) or
      # without the phone clock and cutoff controls gets 404. Every response,
      # including errors, is no-store.
      class TimekeepingPeriodOwnershipFencesController < BaseController
        include RecentVerification

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::PeriodOwnershipFence::Error, with: :render_fence_error
        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { code: "handoff_invalid", error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_content
        end

        before_action :forbid_view_as_and_acting!
        before_action :require_module_enabled!

        def show
          render json: Timekeeping::PeriodOwnershipFence::Presenter.show(company: current_company)
        end

        def inventory
          render json: Timekeeping::PeriodOwnershipFence::Presenter.inventory(company: current_company)
        end

        def begin_activation
          input = body
          respond_with_result transitions.begin_activation(
            request_id: input["request_id"], native_effective_on: input["native_effective_on"],
            expected_generation: input["expected_generation"], reason: input["reason"],
            time_tracking_source_id: input["time_tracking_source_id"],
            clearance_digest: input["clearance_digest"]
          ), created: true
        end

        def complete_activation
          input = body
          respond_with_result transitions.complete_activation(
            request_id: input["request_id"], expected_generation: input["expected_generation"],
            external_fence_verification: input["external_fence_verification"], reason: input["reason"],
            clearance_digest: input["clearance_digest"]
          )
        end

        def begin_rollback
          input = body
          respond_with_result transitions.begin_rollback(
            request_id: input["request_id"], expected_generation: input["expected_generation"], reason: input["reason"]
          ), created: true
        end

        def complete_rollback
          input = body
          respond_with_result transitions.complete_rollback(
            request_id: input["request_id"], expected_generation: input["expected_generation"], reason: input["reason"]
          )
        end

        private

        def body
          skip_default_audit_log!
          request.request_parameters
        end

        def transitions
          Timekeeping::PeriodOwnershipFence::Transitions.new(
            company: current_company, authorize: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
          )
        end

        def respond_with_result(result, created: false)
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          # The transition's own snapshot, never a second read, so the fence and
          # external_release always describe the same generation.
          payload = Timekeeping::PeriodOwnershipFence::Presenter.snapshot(result.fence, through_event: result.event)
          payload[:external_release] = result.release if result.release
          render json: payload, status: created && !result.replayed ? :created : :ok
        end

        # show, inventory and begin_activation also open while an active
        # external source keeps Phone clock off, so the handoff can bind that
        # source before Phone clock turns on (PeriodOwnershipFence.armable?).
        # show, inventory and both rollback steps also open to abort an
        # activation that never completed, so an operator isn't stranded while
        # the switches are off (PeriodOwnershipFence.abortable?), and a retry
        # of the complete_rollback that finished one can replay
        # (PeriodOwnershipFence.abort_replayable?).
        ARMABLE_ACTIONS = %w[show inventory begin_activation].freeze
        ABORTABLE_ACTIONS = %w[show inventory begin_rollback complete_rollback].freeze

        def require_module_enabled!
          fence = Timekeeping::PeriodOwnershipFence
          return if fence.enabled?(current_company)
          return if ARMABLE_ACTIONS.include?(action_name) && fence.armable?(current_company)
          return if ABORTABLE_ACTIONS.include?(action_name) && fence.abortable?(current_company)
          # A retry of the request that completed such an abort, so a lost
          # response still gets its release.
          return if action_name == "complete_rollback" && fence.abort_replayable?(current_company, request_id: params[:request_id])

          render_module_switched_off
        end

        # Handing a company's pay periods to another writer is never done
        # while viewing as, or acting as, another user.
        def forbid_view_as_and_acting!
          return unless impersonated_session?

          render json: { code: "handoff_forbidden", error: "The ownership handoff is not available while viewing or acting as another user." },
            status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Native timekeeping cutoff controls are switched off for this company." }, status: :not_found
        end

        def render_fence_error(error)
          response.headers["X-Idempotent-Replay"] = "true" if error.details[:replayed]
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
