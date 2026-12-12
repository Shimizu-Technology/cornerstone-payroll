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
          render json: service.workspace_payload(company: current_company, actor: current_user)
        end

        def show_worker
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.worker_detail_payload(
            company: current_company,
            employee_id: params[:employee_id],
            evidence_page: params[:evidence_page],
            evidence_per_page: params[:evidence_per_page]
          )
        end

        def create_site
          skip_default_audit_log!
          site = service.create_site!(company: current_company, params: site_params, authorize: write_authorizer)
          render json: { site: site }, status: :created
        end

        def update_site
          skip_default_audit_log!
          site = service.update_site!(company: current_company, id: params[:id], params: site_params, authorize: write_authorizer)
          render json: { site: site }
        end

        def archive_site
          skip_default_audit_log!
          site = service.archive_site!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { site: site }
        end

        def unarchive_site
          skip_default_audit_log!
          site = service.unarchive_site!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { site: site }
        end

        def create_review_group
          skip_default_audit_log!
          group = service.create_review_group!(company: current_company, params: review_group_params, authorize: write_authorizer)
          render json: { review_group: group }, status: :created
        end

        def archive_review_group
          skip_default_audit_log!
          group = service.archive_review_group!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { review_group: group }
        end

        def assign_reviewer
          skip_default_audit_log!
          reviewer = service.assign_reviewer!(
            company: current_company,
            review_group_id: params[:id],
            user_id: params[:user_id],
            actor: current_user,
            authorize: write_authorizer
          )
          render json: { reviewer: reviewer }, status: :created
        end

        def revoke_reviewer
          skip_default_audit_log!
          reviewer = service.revoke_reviewer!(
            company: current_company,
            review_group_id: params[:id],
            user_id: params[:user_id],
            actor: current_user,
            authorize: write_authorizer
          )
          render json: { reviewer: reviewer }
        end

        def create_work_category
          skip_default_audit_log!
          category = service.create_work_category!(company: current_company, params: work_category_params, authorize: write_authorizer)
          render json: { work_category: category }, status: :created
        end

        def archive_work_category
          skip_default_audit_log!
          category = service.archive_work_category!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { work_category: category }
        end

        def create_schedule
          skip_default_audit_log!
          schedule = service.create_schedule!(company: current_company, params: schedule_params, authorize: write_authorizer)
          render json: { schedule: schedule }, status: :created
        end

        def archive_schedule
          skip_default_audit_log!
          schedule = service.archive_schedule!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { schedule: schedule }
        end

        def assign_worker
          skip_default_audit_log!
          assignment = service.assign_worker!(
            company: current_company,
            employee_id: params[:employee_id],
            params: validated_assignment_params!,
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

        def validated_assignment_params!
          raw = params
          validate_id_list_shape!(raw, "site_ids", code: "invalid_site", message: "Site IDs must be an array of valid site IDs.")
          validate_id_list_shape!(raw, "work_category_ids", code: "invalid_work_category", message: "Work category IDs must be an array of valid work category IDs.")
          %w[schedule_id review_group_id primary_site_id].each do |key|
            next unless raw.key?(key)

            value = raw[key]
            unless value.nil? || value.is_a?(Integer) || value.is_a?(String)
              raise Timekeeping::Assignments::ValidationError.new("invalid_#{key.delete_suffix('_id')}", "Invalid #{key.tr('_', ' ')}.")
            end
          end

          raw.permit(:schedule_id, :review_group_id, :primary_site_id, :flexible_hours, site_ids: [], work_category_ids: [])
        end

        def validate_id_list_shape!(raw, key, code:, message:)
          return unless raw.key?(key)

          value = raw[key]
          unless value.is_a?(Array) && value.all? { |item| item.is_a?(Integer) || item.is_a?(String) }
            raise Timekeeping::Assignments::ValidationError.new(code, message)
          end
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
