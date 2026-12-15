# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # The company-scoped time supervisor workspace (#874). Supervisors have no
      # staff or client company access (User#accessible_company_ids is empty),
      # so this namespace resolves its company only from the supervisor's own
      # fresh, unexpired assignments and serves nothing but team time review,
      # the Roles & access guide, and team hours exports and activity history
      # (#883). Support view-as never enters it.
      class BaseController < ApplicationController
        include RecentVerification

        # First, so every refusal below (401, 403, 404) is also no-store.
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_time_supervisor!
        before_action :refuse_view_as!

        # After the identity gates above, so a non-supervisor is refused before
        # this request enters TenantScope.as_system; before the company and
        # module-switch lookups below, which read RLS-protected tables.
        include CompanyRlsScoped
        include Auditable

        before_action :require_supervisor_company!
        before_action :require_phone_clock!

        private

        def timekeeping_audience
          :supervisor
        end

        def require_time_supervisor!
          return if current_user&.time_supervisor? && current_user.payroll_access_allowed?

          render json: { error: "Time supervisor access required", code: "time_supervisor_required" }, status: :forbidden
        end

        def refuse_view_as!
          return unless impersonated_session? || request.headers[ViewAsGrant::HEADER].present?

          render json: { error: "Support view and Sign in as sessions cannot open the supervisor workspace.", code: "view_as_forbidden" },
            status: :forbidden
        end

        # Only an explicitly requested company the supervisor holds an active
        # assignment to; with no header, the first such company. Never the
        # home company, and never a staff or client grant.
        def resolve_company_id
          return unless current_user&.time_supervisor?

          ids = current_user.supervisor_company_ids
          requested = request.headers["X-Company-Id"]
          return ids.first if requested.nil?
          return unless requested.match?(/\A[1-9]\d{0,18}\z/)

          ids.find { |id| id == requested.to_i }
        end

        def require_supervisor_company!
          return if current_company

          render json: {
            error: "This company is unavailable or your supervisor access has changed.",
            code: "company_context_unavailable"
          }, status: :forbidden
        end

        # Rereads the login and its company assignment under the locks, as
        # ShiftReview does for a supervisor's review write (#877, #880).
        def locked_supervisor_authorizer
          lambda do |locked_company|
            actor = User.lock("FOR SHARE").find_by(id: current_user.id)
            locked_company.company_assignments.where(user_id: actor&.id).lock("FOR SHARE").load
            allowed = actor&.active? && actor.time_supervisor? && actor.payroll_access_allowed? &&
              Timekeeping::ShiftReview.supervisor_can_review_company?(user: actor, company: locked_company)
            unless allowed
              raise Timekeeping::Kiosk::ForbiddenError.new(
                "company_context_unavailable", "This company is unavailable or your supervisor access has changed."
              )
            end

            actor
          end
        end

        def require_phone_clock!
          return if ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end
      end
    end
  end
end
