# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompanyCredentialTypesController < BaseController
        include CompanyCredentialTypeActions

        def create
          type = EmployeeCredentials::Manager.create_type!(
            company: current_company,
            actor: current_user,
            attrs: credential_type_params
          ) { revalidate_current_company_write_access! }

          render json: serialize_credential_type(type), status: :created
        end

        def update
          type = CompanyCredentialType.where(company_id: current_company_id).find(params[:id])
          updated = EmployeeCredentials::Manager.update_type!(
            credential_type: type,
            actor: current_user,
            attrs: credential_type_params
          ) { revalidate_current_company_write_access! }

          render json: serialize_credential_type(updated)
        end

        private

        def client_audience?
          false
        end

        def can_manage_credential_types?(_active)
          !current_company.practice_copy? && !Current.view_as_grant &&
            StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
        end

        def credential_type_params
          permitted = params.permit(:name, :category, :owner_party, :renewal_note, :status, reminder_days: []).to_h.symbolize_keys
          if params.key?(:applies_to)
            raw = params[:applies_to]
            permitted[:applies_to] = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
          end
          permitted
        end
      end
    end
  end
end
