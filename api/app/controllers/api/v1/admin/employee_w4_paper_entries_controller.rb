# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeW4PaperEntriesController < BaseController
        before_action :disable_http_caching

        # GET /api/v1/admin/employees/:employee_id/w4_paper_entry/timing
        # GET /api/v1/admin/w4_paper_entry/timing
        def timing
          unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
            return render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end

          employee = if params[:employee_id].present?
            Employee.where(company_id: current_company_id).find_by(id: params[:employee_id]).tap do |found|
              return render json: { error: "Employee not found" }, status: :not_found unless found
            end
          end

          data = W4PaperEntryService.timing_payload(
            company: current_company,
            employee: employee,
            received_on: params[:received_on].presence || PayrollBusinessClock.today.iso8601,
            signed_on: params[:signed_on].presence,
            form_year: params[:form_year].presence,
            hire_date: params[:hire_date].presence,
            withholding_exempt: params[:withholding_exempt],
            exempt_tax_year: params[:exempt_tax_year].presence,
            corrects_election_id: params[:corrects_election_id].presence
          )
          render json: { data: data }
        rescue W4PaperEntryService::Error => error
          render json: { error: error.message, details: { error.field => [ error.message ] } }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employees/:employee_id/w4_paper_entry
        def create
          unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
            return render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end

          employee = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          permitted = paper_entry_params
          election = nil
          Employee.transaction do
            current_company.lock!
            revalidate_current_company_write_access!
            employee.lock!
            ModuleSwitch.with_open!(current_company, W4PaperEntryService::KEY) do
              election = W4PaperEntryService.new(
                employee: employee,
                attributes: permitted,
                actor: current_user,
                reason: permitted[:w4_change_reason],
                corrects_election_id: permitted[:w4_corrects_election_id]
              ).call!
            end
          end

          if election.is_a?(EmployeeChangeRequest)
            return render json: { data: { id: election.id, kind: "w4_request", status: "rejected", reason: JSON.parse(election.review_notes).fetch("reason") } },
              status: :created
          end

          render json: {
            data: election.as_json(except: [ :created_by_id ]).merge(
              "created_by_name" => election.created_by&.name
            )
          }, status: :created
        rescue ModuleSwitch::Off => error
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        rescue W4PaperEntryService::Error => error
          render json: { error: "Validation failed", details: { error.field => [ error.message ] } }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: "Validation failed", details: error.record.errors.messages }, status: :unprocessable_entity
        end

        private

        def paper_entry_params
          params.require(:w4_paper_entry).permit(
            :filing_status,
            :w4_step2_multiple_jobs,
            :w4_dependent_credit,
            :w4_step4a_other_income,
            :w4_step4b_deductions,
            :additional_withholding,
            :w4_form_version,
            :w4_signed_on,
            :received_on,
            :w4_effective_on,
            :withholding_exempt,
            :exempt_tax_year,
            :nonresident_alien,
            :w4_original_holder,
            :w4_original_location,
            :w4_change_reason,
            :w4_corrects_election_id
          )
        end

        def disable_http_caching
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end
      end
    end
  end
end
