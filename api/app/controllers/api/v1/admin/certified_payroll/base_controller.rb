# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # Certified payroll setup (docs/certified-payroll/BUILD_PLAN.md CP-0.3).
        # With the payroll.certified_payroll switch off (and it can be turned on
        # for demo companies only until release), every endpoint answers 403
        # module_off. Writes re-check the switch and the company's entitlement
        # under lock in ::CertifiedPayroll::Setup.
        class BaseController < Api::V1::Admin::BaseController
          rescue_from ModuleSwitch::Off do
            render json: { code: "module_off", error: ::CertifiedPayroll::Setup::OFF_MESSAGE }, status: :forbidden
          end
          rescue_from ::CertifiedPayroll::Setup::Invalid do |error|
            # Field errors go under details, where the web client reads them; the lead line
            # avoids repeating the same text in both places.
            message = error.details.present? ? "Some values could not be saved." : error.message
            render json: { error: message, details: error.details }, status: :unprocessable_entity
          end
          rescue_from ::CertifiedPayroll::Setup::Conflict do |error|
            render json: { error: error.message }, status: :conflict
          end
          rescue_from ActiveRecord::RecordNotFound do
            render json: { error: "That record could not be found." }, status: :not_found
          end

          before_action :require_company!
          before_action :require_module_on!

          private

          def require_company!
            render json: { error: "Select a client first." }, status: :unprocessable_entity unless current_company
          end

          def require_module_on!
            return if ModuleSwitch.on?(current_company, ::CertifiedPayroll::Setup::KEY)

            raise ModuleSwitch::Off, ::CertifiedPayroll::Setup::OFF_MESSAGE
          end

          def can_manage?
            StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
          end

          def revalidate
            -> { revalidate_current_company_write_access! }
          end
        end
      end
    end
  end
end
