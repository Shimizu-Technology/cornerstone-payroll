# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # The Copeland Act classification screen (CP-1.4b): each deduction
        # type's class, and the date a worker's written authorization went on
        # file. Dark like the rest of certified payroll setup.
        class DeductionsController < BaseController
          def index
            types = ::CertifiedPayroll::DeductionClassification.types(current_company)
            deductions = EmployeeDeduction.where(company_id: current_company.id, deduction_type_id: types.map(&:id))
              .includes(:employee).to_a.group_by(&:deduction_type_id)
            render json: {
              can_manage: can_manage?,
              categories: DeductionType::COPELAND_CATEGORIES,
              deduction_types: types.map { |type| type_json(type, deductions.fetch(type.id, [])) }
            }
          end

          def update
            type = ::CertifiedPayroll::DeductionClassification.update_type!(
              company: current_company, actor: current_user, deduction_type_id: params[:id], attrs: type_params, revalidate: revalidate
            )
            deductions = EmployeeDeduction.where(company_id: current_company.id, deduction_type_id: type.id).includes(:employee).to_a
            render json: { deduction_type: type_json(type, deductions) }
          end

          def authorization
            deduction = ::CertifiedPayroll::DeductionClassification.record_authorization!(
              company: current_company, actor: current_user, employee_deduction_id: params[:id],
              on_file_on: params[:written_authorization_on_file_on], revalidate: revalidate
            )
            render json: { employee_deduction: employee_deduction_json(deduction) }
          end

          private

          def type_params
            params.permit(*::CertifiedPayroll::DeductionClassification::TYPE_ATTRIBUTES).to_h.symbolize_keys
          end

          def type_json(type, deductions)
            {
              id: type.id, name: type.name, category: type.category, sub_category: type.sub_category, active: type.active,
              copeland_category: type.copeland_category, written_authorization_required: type.written_authorization_required,
              dol_approval_reference: type.dol_approval_reference, dol_approval_expires_on: type.dol_approval_expires_on&.iso8601,
              suggestion: ::CertifiedPayroll::DeductionClassification.suggestion(type),
              employee_deductions: deductions.sort_by { |row| [ row.employee.full_name, row.id ] }.map { |row| employee_deduction_json(row) }
            }
          end

          def employee_deduction_json(row)
            { id: row.id, employee_name: row.employee.full_name, active: row.active,
              written_authorization_on_file_on: row.written_authorization_on_file_on&.iso8601 }
          end
        end
      end
    end
  end
end
