# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeWorkProfilesController < BaseController
        before_action :set_employee
        before_action :require_manager_or_admin!, only: %i[create confirm]

        def index
          profiles = @employee.employee_work_profiles.order(effective_on: :desc)
          render json: { data: profiles.map { |profile| serialize(profile) } }
        end

        def create
          @created_profile = EmployeeWorkProfileChangeService.call!(
            employee: @employee,
            actor: current_user,
            attributes: work_profile_params
          )
          render json: { data: serialize(@created_profile) }, status: :created
        rescue EmployeeWorkProfileChangeService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Validation failed", details: e.record.errors.messages }, status: :unprocessable_entity
        end

        # Confirms an existing profile where it stands, keeping its start date
        # (EmployeeWorkProfileConfirmation). Takes the payroll commit lock
        # order first, then locks the worker and rechecks the user's access,
        # the same order as the bulk confirmation.
        def confirm
          result = nil
          ApplicationRecord.transaction do
            EmployeeWorkProfileConfirmation.lock_against_payroll_commit!(current_company)
            @employee.lock!
            revalidate_current_company_write_access!(company: current_company, capability: :manage_client_configuration)
            result = EmployeeWorkProfileConfirmation.call!(
              employee: @employee, actor: current_user, profile_id: params[:id],
              attributes: params.require(:work_profile).permit(*EmployeeWorkProfileConfirmation::PERMITTED_ATTRIBUTES).to_h,
              expected_latest_profile_id: expected_latest_profile_id
            )
            record_confirm_audit!(result)
          end
          render json: { data: serialize(result.profile) }
        rescue EmployeeWorkProfileChangeService::StaleProfile => e
          render json: { error: e.message, code: "stale_work_profile" }, status: :conflict
        rescue EmployeeWorkProfileChangeService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Validation failed", details: e.record.errors.messages }, status: :unprocessable_entity
        end

        private

        def audit_record_metadata(_record)
          return {} unless @created_profile && (@created_profile.mixed_rate_pay_basis || work_profile_params.key?(:mixed_rate_pay_basis))

          { mixed_rate_pay_basis: @created_profile.mixed_rate_pay_basis }
        end

        def expected_latest_profile_id
          return EmployeeWorkProfileChangeService::UNCHECKED unless params.key?(:expected_current_profile_id)

          value = params[:expected_current_profile_id]
          valid = value.nil? || (value.is_a?(Integer) && value.positive?) || (value.is_a?(String) && value.match?(/\A[1-9]\d*\z/))
          raise EmployeeWorkProfileChangeService::Error, "The current profile is not valid. Refresh the page and try again" unless valid

          value
        end

        def record_confirm_audit!(result)
          AuditLog.record!(
            user: current_user,
            company_id: current_company_id,
            action: "employee_work_profiles#confirm",
            record_type: "employee_work_profiles",
            record_id: result.profile.id,
            subject_name: @employee.full_name,
            metadata: {
              http_method: request.request_method,
              path: request.path,
              employee_id: @employee.id,
              effective_on: result.profile.effective_on.iso8601,
              confirmed_in_place: true,
              changed_fields: result.changed_fields,
              notes_changed: result.notes_changed,
              before: result.before,
              after: result.after,
              response_status: 200
            },
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id
          )
        end

        def set_employee
          @employee = Employee.find_by(id: params[:employee_id], company_id: current_company_id)
          render json: { error: "Employee not found" }, status: :not_found unless @employee
        end

        def work_profile_params
          params.require(:work_profile).permit(*EmployeeWorkProfileChangeService::PERMITTED_ATTRIBUTES)
        end

        def serialize(profile)
          payload = profile.as_json(except: :notes)
          payload["notes"] = profile.notes if StaffRolePolicy.can_view_restricted_lifecycle_notes?(current_user)
          payload.merge("confirmed_by_name" => profile.confirmed_by&.name)
        end
      end
    end
  end
end
