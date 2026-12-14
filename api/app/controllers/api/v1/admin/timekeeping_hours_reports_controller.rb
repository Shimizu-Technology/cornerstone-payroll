# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The staff hours report (p2.05): overview, people, daily and review
      # views for a pay period or custom dates, the four saved exports with
      # their checksums and staleness, and corrections that protect exported
      # time. Phone clock must be on; every response, refusals included, is
      # never cached.
      class TimekeepingHoursReportsController < BaseController
        include WorkLinesActionKey

        prepend_before_action :set_no_store_cache_headers

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::HoursReport::Error, with: :render_error
        rescue_from Timekeeping::WorkLines::Error, with: :render_error
        rescue_from Timekeeping::ShiftReview::Error, with: :render_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_error

        before_action :require_module_enabled!
        before_action :refuse_view_as!

        # GET /api/v1/admin/timekeeping_hours_report?period=2026-11-16..2026-11-29 (or from/to)
        def show
          render json: workspace.payload(period_params)
        end

        # GET /api/v1/admin/timekeeping_hours_report/exports
        def exports
          render json: workspace.history
        end

        # POST /api/v1/admin/timekeeping_hours_report/exports
        def create_export
          skip_default_audit_log!
          input = request.request_parameters
          result = workspace.create_export!(
            kind: input["kind"], person_key: input["person_key"], period: input["period"], from: input["from"], to: input["to"]
          )
          render json: result, status: result["reused"] ? :ok : :created
        end

        # GET /api/v1/admin/timekeeping_hours_report/exports/:id/download
        def download_export
          skip_default_audit_log!
          export = workspace.download(params[:id])
          response.headers["X-Content-Type-Options"] = "nosniff"
          response.headers["X-Content-SHA256"] = export.content_sha256
          response.headers["X-Export-Reference"] = export.reference
          send_data export.content, filename: export.file_name, type: export.content_type, disposition: "attachment"
        end

        # POST /api/v1/admin/timekeeping_hours_report/corrections
        def correct
          skip_default_audit_log!
          input = request.request_parameters
          result = workspace.correct!(
            target_kind: input["target_kind"], target_id: input["target_id"], lines: input["lines"], reason: input["reason"],
            action_key: extract_action_key!, expected_version: input["expected_version"], export_acknowledged: input["export_acknowledged"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def workspace
          @workspace ||= Timekeeping::HoursReport::Workspace.new(company: current_company, actor: current_user)
        end

        def period_params
          params.permit(:period, :from, :to).to_h.symbolize_keys
        end

        def set_no_store_cache_headers
          response.headers["Cache-Control"] = "private, no-store"
        end

        def require_module_enabled!
          return if current_company && ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render_module_switched_off
        end

        # Support view sessions never read or change staff hours.
        def refuse_view_as!
          return unless Current.view_as_grant.present?

          render json: { code: "review_unauthorized", error: "Support view sessions cannot open staff hours." }, status: :forbidden
        end

        def render_module_switched_off(_error = nil)
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details || {}), status: error.status
        end
      end
    end
  end
end
