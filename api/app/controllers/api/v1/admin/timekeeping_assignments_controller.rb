# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingAssignmentsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::Assignments::Error, with: :render_assignment_error

        before_action :require_module_enabled!

        def index
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.workspace_payload(company: current_company)
        end

        def show_worker
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.worker_detail_payload(company: current_company, employee_id: params[:employee_id])
        end

        def create_site
          skip_default_audit_log!
          site = service.create_site!(company: current_company, actor: current_user, params: site_params, authorize: write_authorizer)
          render json: { site: site }, status: :created
        end

        def archive_site
          skip_default_audit_log!
          site = service.archive_site!(company: current_company, actor: current_user, id: params[:id], authorize: write_authorizer)
          render json: { site: site }
        end

        def create_review_group
          skip_default_audit_log!
          group = service.create_review_group!(company: current_company, actor: current_user, params: review_group_params, authorize: write_authorizer)
          render json: { review_group: group }, status: :created
        end

        def archive_review_group
          skip_default_audit_log!
          group = service.archive_review_group!(company: current_company, actor: current_user, id: params[:id], authorize: write_authorizer)
          render json: { review_group: group }
        end

        def create_work_category
          skip_default_audit_log!
          category = service.create_work_category!(company: current_company, actor: current_user, params: work_category_params, authorize: write_authorizer)
          render json: { work_category: category }, status: :created
        end

        def archive_work_category
          skip_default_audit_log!
          category = service.archive_work_category!(company: current_company, actor: current_user, id: params[:id], authorize: write_authorizer)
          render json: { work_category: category }
        end

        def create_schedule
          skip_default_audit_log!
          schedule = service.create_schedule!(company: current_company, actor: current_user, params: schedule_params, authorize: write_authorizer)
          render json: { schedule: schedule }, status: :created
        end

        def archive_schedule
          skip_default_audit_log!
          schedule = service.archive_schedule!(company: current_company, actor: current_user, id: params[:id], authorize: write_authorizer)
          render json: { schedule: schedule }
        end

        def assign_worker
          skip_default_audit_log!
          assignment = service.assign_worker!(
            company: current_company,
            actor: current_user,
            employee_id: params[:employee_id],
            params: assignment_params,
            authorize: write_authorizer
          )
          render json: { assignment: assignment }
        end

        private

        def service
          @service ||= Timekeeping::Assignments.new
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::Assignments::SWITCH_KEY)

          render_module_switched_off
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def site_params
          params.permit(:name, :code, :timezone)
        end

        def review_group_params
          params.permit(:name, :code)
        end

        def work_category_params
          params.permit(:name, :code)
        end

        def schedule_params
          params.permit(:name, :timezone, :start_time_minutes, :end_time_minutes, :crosses_midnight, :early_clock_in_minutes, workdays: [])
        end

        def assignment_params
          params.permit(:schedule_id, :review_group_id, :primary_site_id, site_ids: [], work_category_ids: [])
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_assignment_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
