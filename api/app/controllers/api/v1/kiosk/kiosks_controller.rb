# frozen_string_literal: true

module Api
  module V1
    module Kiosk
      class KiosksController < ActionController::API
        FORBIDDEN_IDENTIFIER_KEYS = %w[company_id employee_id kiosk_device_id kiosk_session_id clock_subject_id].freeze

        before_action :set_private_no_store_headers!
        before_action :reject_authorization_header!
        before_action :reject_client_supplied_identifiers!

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::Kiosk::Error, with: :render_kiosk_error
        # A missing lookup key (kiosk spec 6.2) is an outage, not a server error.
        rescue_from Timekeeping::KioskLookupKey::KeyUnavailable, with: :render_kiosk_unavailable

        def pair
          pairing_code = request.request_parameters["pairing_code"]
          resolved = Timekeeping::Kiosk.resolve_company_for_pairing_code(pairing_code)
          unless resolved
            return render json: { code: "invalid_pairing_code", error: "Invalid or expired pairing code." }, status: :unauthorized
          end

          device_id, company_id = resolved
          payload = TenantScope.with_company(company_id) do
            service.pair_device!(company_id: company_id, device_id: device_id, pairing_code: pairing_code)
          end
          render json: payload, status: :created
        end

        def status
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.device_status(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token
            )
            render json: payload, status: :ok
          end
        end

        def create_session
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.start_worker_session!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              worker_code: input["worker_code"],
              worker_code_present: input.key?("worker_code"),
              pin: input["pin"]
            )
            render json: payload, status: :created
          end
        end

        def end_session
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.end_worker_session!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header
            )
            render json: payload, status: :ok
          end
        end

        # "Still here?" (spec 8.5). No body and no idempotency key.
        def extend_session
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.extend_worker_session!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header
            )
            render json: payload, status: :ok
          end
        end

        def clock_in
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.clock_in!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              work_category_id: input["work_category_id"],
              assignment_version: input["assignment_version"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        def clock_out
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.clock_out!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              shift_id: input["shift_id"],
              shift_check: input["shift_check"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        def start_break
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.start_break!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              break_type: input["break_type"],
              shift_id: input["shift_id"],
              shift_check: input["shift_check"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # Ends a break; with clock_out: true it also clocks out in the same
        # save (spec 8.6).
        def end_break
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.end_break!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              shift_id: input["shift_id"],
              break_id: input["break_id"],
              fully_relieved: input["fully_relieved"],
              clock_out: input["clock_out"],
              break_check: input["break_check"],
              shift_check: input["shift_check"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        private

        def service
          @service ||= Timekeeping::Kiosk.new
        end

        def with_resolved_device
          token = device_token_header
          resolved = Timekeeping::Kiosk.resolve_company_for_device_token(token)
          unless resolved
            return render json: {
              code: "kiosk_device_unauthorized",
              error: "This kiosk is not paired or has been revoked."
            }, status: :unauthorized
          end

          device_id, company_id = resolved
          TenantScope.with_company(company_id) do
            yield company_id, device_id, token
          end
        end

        def device_token_header
          request.headers["X-Kiosk-Device-Token"].to_s.strip
        end

        def session_token_header
          request.headers["X-Kiosk-Session-Token"].to_s.strip
        end

        def extract_action_key!
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]

          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""

          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::Kiosk::ValidationError.new(
              "invalid_action_key",
              "Idempotency-Key header and action_key body must match."
            )
          end

          body_value.presence || header_value
        end

        def set_private_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def reject_authorization_header!
          return if request.headers["Authorization"].blank?

          render json: {
            code: "kiosk_staff_auth_forbidden",
            error: "Kiosk endpoints do not accept user Authorization headers."
          }, status: :forbidden
        end

        def reject_client_supplied_identifiers!
          supplied = request.request_parameters.keys.map(&:to_s) & FORBIDDEN_IDENTIFIER_KEYS
          return if supplied.empty?

          render json: {
            code: "forbidden_kiosk_identifiers",
            error: "Kiosk requests derive company, site, device, and worker identity from server-issued credentials only."
          }, status: :unprocessable_entity
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Kiosk clock is switched off for this company." }, status: :not_found
        end

        def render_kiosk_unavailable
          render json: { error: "Time clock sign-in is temporarily unavailable", code: "kiosk_unavailable" }, status: :service_unavailable
        end

        def render_kiosk_error(error)
          response.headers["Retry-After"] = error.retry_after.to_s if error.retry_after
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
