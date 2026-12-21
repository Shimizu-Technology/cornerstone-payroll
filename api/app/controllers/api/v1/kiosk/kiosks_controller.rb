# frozen_string_literal: true

module Api
  module V1
    module Kiosk
      class KiosksController < ActionController::API
        FORBIDDEN_IDENTIFIER_KEYS = %w[company_id employee_id kiosk_device_id kiosk_session_id clock_subject_id].freeze
        # Delivery routes find the session from its token or grant and the
        # intent from the client's own key, never from a raw id (spec 8.10).
        DELIVERY_ACTIONS = %w[record_intent cancel_intent report_failed report_leaving undo_action].freeze
        DELIVERY_FORBIDDEN_KEYS = %w[session_id intent_id device_id].freeze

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
            result = recording_refusal(company_id, device_id, device_token, "clock_in") do
              service.clock_in!(
                company_id: company_id,
                device_id: device_id,
                device_token: device_token,
                session_token: session_token_header,
                action_key: extract_action_key!,
                work_category_id: input["work_category_id"],
                assignment_version: input["assignment_version"],
                **delivery_params(input)
              )
            end
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        def clock_out
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = recording_refusal(company_id, device_id, device_token, "clock_out") do
              service.clock_out!(
                company_id: company_id,
                device_id: device_id,
                device_token: device_token,
                session_token: session_token_header,
                action_key: extract_action_key!,
                shift_id: input["shift_id"],
                shift_check: input["shift_check"],
                **delivery_params(input)
              )
            end
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        def start_break
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = recording_refusal(company_id, device_id, device_token, "break_start") do
              service.start_break!(
                company_id: company_id,
                device_id: device_id,
                device_token: device_token,
                session_token: session_token_header,
                action_key: extract_action_key!,
                break_type: input["break_type"],
                company_break_type_id: input["company_break_type_id"],
                shift_id: input["shift_id"],
                shift_check: input["shift_check"],
                **delivery_params(input)
              )
            end
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # Ends a break; with clock_out: true it also clocks out in the same
        # save (spec 8.6).
        def end_break
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            kind = input["clock_out"] == true ? "break_end_clock_out" : "break_end"
            result = recording_refusal(company_id, device_id, device_token, kind) do
              service.end_break!(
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
                shift_check: input["shift_check"],
                **delivery_params(input)
              )
            end
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # "Worked during lunch? Tell your manager" (W-B): an append-only report
        # on one of the session worker's recent unpaid lunches.
        def report_worked_lunch
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.report_worked_meal!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              break_id: input["break_id"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # "Switch work" mid-shift (AP-2). The shift comes from the path, the
        # worker from the session.
        def switch_work_category
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.switch_work_category!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              shift_id: params[:shift_id],
              work_category_id: input["work_category_id"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # "I stopped earlier" (AP-2b): closes the open shift, and an open
        # break, at the times the worker states. The shift comes from the
        # path, the worker from the session. Always waits for review.
        def stopped_earlier
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            result = service.stopped_earlier!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!,
              shift_id: params[:shift_id],
              clocked_out_at: input["clocked_out_at"],
              break_id: input["break_id"],
              break_ended_at: input["break_ended_at"],
              fully_relieved: input["fully_relieved"]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # The countdown started (spec 8.10). Writes no timecard row.
        def record_intent
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.record_action_intent!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: input["action_key"],
              kind: input["kind"],
              elapsed_ms: input["elapsed_ms"]
            )
            render json: payload, status: :accepted
          end
        end

        def cancel_intent
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.cancel_action_intent!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              commit_grant: commit_grant_header,
              action_key: params[:action_key],
              reason: input["reason"]
            )
            render json: payload, status: :accepted
          end
        end

        def report_failed
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            payload = service.report_action_failed!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              commit_grant: commit_grant_header,
              action_key: params[:action_key],
              kind: input["kind"],
              queued_ms: input["queued_ms"]
            )
            render json: payload, status: :accepted
          end
        end

        # "I'm going home now" after a clock-in that didn't save (spec 8.10).
        def report_leaving
          with_resolved_device do |company_id, device_id, device_token|
            result = service.report_leaving!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: extract_action_key!
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # Immediate audited worker undo for a just-saved kiosk punch.
        def undo_action
          with_resolved_device do |company_id, device_id, device_token|
            result = service.undo_action!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header,
              action_key: params[:action_key]
            )
            response.headers["X-Idempotent-Replay"] = "true" if result.replayed
            render json: result.payload, status: result.status_code
          end
        end

        # "Send me my pay stub" (#880) for the signed-in worker. The answer
        # says only that the office got it.
        def request_statement
          with_resolved_device do |company_id, device_id, device_token|
            payload = Timekeeping::KioskStatementRequests.new.request_statement!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              session_token: session_token_header
            )
            render json: payload, status: payload["status"] == "requested" ? :created : :ok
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
            retrying_deadlock_once { yield company_id, device_id, token }
          end
        end

        # A deadlock rolls the request's whole transaction back, so nothing was
        # saved and the request runs once more from the top. The tablet would
        # otherwise tell the worker it doesn't know whether the punch saved.
        # Only when no transaction of a caller's is still open to roll back
        # with it (a test's own transaction is not joinable, so it isn't one).
        def retrying_deadlock_once
          retried = false
          begin
            yield
          rescue ActiveRecord::Deadlocked => error
            raise if retried || ApplicationRecord.with_connection { |connection| connection.current_transaction.joinable? }

            # Logged so a new lock-order problem shows up before it fails twice.
            Rails.logger.warn("[kiosk] retrying after deadlock action=#{action_name} request_id=#{request.request_id} " \
              "error=#{error.message.lines.first&.strip}")
            ApplicationRecord.with_connection(&:clear_query_cache)
            retried = true
            retry
          end
        end

        def device_token_header
          request.headers["X-Kiosk-Device-Token"].to_s.strip
        end

        def session_token_header
          request.headers["X-Kiosk-Session-Token"].to_s.strip
        end

        def commit_grant_header
          request.headers["X-Kiosk-Commit-Grant"].to_s.strip
        end

        # The tablet sends false once the worker has left; absent means true.
        def attended_header
          request.headers["X-Kiosk-Attended"].to_s.strip.downcase != "false"
        end

        def delivery_params(input)
          { commit_grant: commit_grant_header, attended: attended_header, queued_ms: input["queued_ms"] }
        end

        # A raised 4xx rolls the punch back, so its refusal is recorded on the
        # intent in a transaction of its own before the error renders (spec
        # 8.10, "Outcomes"). Recording never replaces the punch's own error.
        def recording_refusal(company_id, device_id, device_token, kind)
          yield
        rescue Timekeeping::Kiosk::Error => error
          begin
            service.record_intent_refusal!(
              company_id: company_id,
              device_id: device_id,
              device_token: device_token,
              action_key: refusal_action_key,
              kind: kind,
              error: error,
              attended: attended_header
            )
          rescue StandardError => recording_error
            Rails.logger.error("Kiosk refusal not recorded: code=#{error.code} error=#{recording_error.class}")
          end
          raise
        end

        def refusal_action_key
          extract_action_key!
        rescue Timekeeping::Kiosk::ValidationError
          nil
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
          forbidden = DELIVERY_ACTIONS.include?(action_name) ? FORBIDDEN_IDENTIFIER_KEYS + DELIVERY_FORBIDDEN_KEYS : FORBIDDEN_IDENTIFIER_KEYS
          supplied = request.request_parameters.keys.map(&:to_s) & forbidden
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
