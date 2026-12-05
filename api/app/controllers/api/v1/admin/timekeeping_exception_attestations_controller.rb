# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Narrow Phase 1 operator path for recording independently supported
      # employer attestation of worker-reported meal waivers and completed
      # >14h split-shift emergency pairs.
      class TimekeepingExceptionAttestationsController < BaseController
        rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def create
          if Current.view_as_grant.present?
            return render json: {
              code: "attestation_unauthorized",
              error: "Support view sessions cannot attest timekeeping exceptions."
            }, status: :forbidden
          end

          input = request.request_parameters
          result = Timekeeping::PhoneClock.attest_exception!(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id],
            exception_type: input["exception_type"],
            action_key: extract_action_key!,
            reason: input["reason"],
            evidence_summary: input["evidence_summary"],
            work_date: input["work_date"],
            related_shift_id: input["related_shift_id"],
            expected_revision_token: input["expected_revision_token"]
          )
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def extract_action_key!
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]

          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""

          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::PhoneClock::ValidationError.new(
              "invalid_action_key",
              "Idempotency-Key header and action_key body must match."
            )
          end

          body_value.presence || header_value
        end

        def module_switched_off
          render json: { code: "module_switched_off", error: "Time clock is not enabled for this company." }, status: :not_found
        end

        def render_clock_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
