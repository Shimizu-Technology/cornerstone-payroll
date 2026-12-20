# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeW4PaperEntriesController < BaseController
        before_action :prepare_paper_entry!

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from W4ReviewDecision::AccessDenied, ActiveRecord::ReadOnlyError do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from W4PaperEntryService::Error do |error|
          render json: { error: error.message, details: { error.field => [ error.message ] } }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: "Validation failed", details: error.record.errors.messages }, status: :unprocessable_entity
        end

        rescue_from EmployeeProfileIdentity::LinkCheckUnavailable do |error|
          render json: { error: error.message }, status: :service_unavailable
        end

        def timing
          data = W4PaperEntryService.timing_payload(company: current_company, employee: @employee,
            received_on: params[:received_on].presence || PayrollBusinessClock.today,
            signed_on: params[:signed_on].presence, form_year: params[:form_year].presence,
            hire_date: params[:hire_date].presence, withholding_exempt: params[:withholding_exempt],
            exempt_tax_year: params[:exempt_tax_year].presence, client_managed: true)
          render json: { data: data }
        end

        def create
          result = W4ReviewSubmission.call!(employee: @employee, actor: current_user,
            attributes: params.require(:w4_paper_entry).permit(*W4PaperEntryService::CLIENT_RECEIPT_FIELDS).to_h)
          kind = result.is_a?(EmployeeChangeRequest) ? "w4_request" : "w4_election"
          render json: { data: { id: result.id, kind: kind, status: ("rejected" if result.is_a?(EmployeeChangeRequest) && result.rejected?) }.compact }, status: :created
        end

        private

        def prepare_paper_entry!
          response.headers["Cache-Control"] = "private, no-store"
          raise ModuleSwitch::Off, "Digital W-4 is not enabled for this company" unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
          return if refuse_impersonated_client_form_write!

          if current_user.client_viewer? || Current.view_as_grant
            return render json: { error: "A client manager must submit a paper W-4." }, status: :forbidden
          end
          return if params[:employee_id].blank?

          @employee = Employee.find_by(company_id: current_company_id, id: params[:employee_id])
          render json: { error: "Employee not found" }, status: :not_found unless @employee
        end
      end
    end
  end
end
