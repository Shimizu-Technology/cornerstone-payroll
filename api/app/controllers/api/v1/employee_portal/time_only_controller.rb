# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # Time entry for costing by a time-only contributor (p2.01). Requests
      # name the firm's active grant in X-Time-Only-Grant-Id, never an employee
      # link, and the route opens no pay, stub or staff data.
      class TimeOnlyController < BaseController
        include RecentVerification
        include WorkSummaryResponses

        rescue_from Timekeeping::TimeOnly::Error, with: :render_time_only_error
        rescue_from Timekeeping::WorkSummary::Error, with: :render_work_summary_error
        rescue_from Timekeeping::TimeOnly::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::TimeOnly::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :render_unavailable

        # GET /api/v1/employee/time_only
        def show
          render json: service.status_payload
        end

        # POST /api/v1/employee/time_only/entries
        def create_entry
          input = request.request_parameters
          result = service.submit!(
            action_key: action_key,
            work_date: input["work_date"],
            minutes: input["minutes"],
            description: input["description"]
          )
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        # GET /api/v1/employee/time_only/summary?period=2026-11-16..2026-11-29:
        # the contributor's own entries on this grant for a pay period (p2.04).
        def summary
          service.authorize_read!
          render_work_summary(work_summary)
        end

        # GET /api/v1/employee/time_only/summary/csv
        def summary_csv
          service.authorize_read!
          send_work_summary(work_summary, "csv", audit: method(:audit_summary_download!))
        end

        # GET /api/v1/employee/time_only/summary/pdf
        def summary_pdf
          service.authorize_read!
          send_work_summary(work_summary, "pdf", audit: method(:audit_summary_download!))
        end

        private

        def work_summary
          Timekeeping::WorkSummary.for_time_only(grant: @time_only_grant, user: current_user)
        end

        def audit_summary_download!(action:, metadata:)
          Timekeeping::TimeOnly.audit!(user: current_user, company: @time_only_grant.company, action: action, grant: @time_only_grant,
            event_category: "employee_portal", metadata: metadata)
        end

        # Takes the place of the link lookup in BaseController's callback chain,
        # so the grant is resolved before the company RLS scope is entered.
        def require_employee_link!
          return head :not_found if Current.view_as_grant || impersonated_session?

          grant_id = request.headers["X-Time-Only-Grant-Id"].to_s
          return head :not_found unless grant_id.match?(/\A[1-9]\d{0,18}\z/) && grant_id.to_i <= 2**63 - 1

          @time_only_grant = TenantScope.as_system(reason: "Resolve time-only grant for verified Clerk user") do
            grant = TimekeepingTimeOnlyGrant.includes(company: :organization).find_by(id: grant_id, user_id: @current_user.id)
            grant if grant && Timekeeping::TimeOnly.openable?(@current_user, grant, azp: azp, origin: request_origin)
          end
          return head :not_found unless @time_only_grant

          Current.company_id = @time_only_grant.company_id
        end

        def employee_access_context
          @time_only_grant
        end

        def service
          Timekeeping::TimeOnly.new(
            grant: @time_only_grant, user: current_user, azp: azp, origin: request_origin,
            verified_session: verified_employee_session, verified_assisted_fence_generation: @verified_assisted_fence_generation
          )
        end

        def azp
          @clerk_token_payload&.fetch("azp", nil)
        end

        def action_key
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]
          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""
          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::TimeOnly::ValidationError.new("invalid_action_key", "Idempotency-Key header and action_key body must match.")
          end

          body_value.presence || header_value
        end

        def render_unavailable
          head :not_found
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
        end

        def render_time_only_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
