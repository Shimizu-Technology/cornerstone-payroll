# frozen_string_literal: true

module Api
  module V1
    module Admin
      class YearEndBox12ClassificationsController < BaseController
        # GET /api/v1/admin/year_end/box12_classifications?year=2026
        def index
          year = parse_year!
          data = YearEnd::Box12Classifications::Workspace.new(
            company: current_company,
            year: year,
            user: current_user,
            include_proposals: true
          ).call
          render json: { data: data }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/year_end/box12_classifications
        def upsert
          input = params.require(:classification).permit(
            :tax_year,
            :employee_id,
            :source_scope,
            :payroll_item_id,
            :historical_paycheck_id,
            :historical_employee_ytd_balance_id,
            :cash_tips_reported,
            :qualified_overtime_compensation,
            :classification_method,
            :evidence_reference,
            :expected_source_digest,
            :expected_proposal_digest
          )
          year = parse_year!(input[:tax_year])
          record = YearEnd::Box12Classifications::Recorder.new(
            company: current_company,
            actor: current_user,
            tax_year: year
          ).upsert!(params: input, expected_source_digest: input[:expected_source_digest]) do
            revalidate_current_company_write_access!(company: current_company)
          end
          render json: { data: record.payload(stale: false) }, status: :ok
        rescue ActionController::ParameterMissing, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence.presence || e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Payroll source record not found for this client and tax year" }, status: :not_found
        rescue YearEnd::Box12Classifications::Recorder::StaleSource => e
          render json: { error: e.message }, status: :conflict
        rescue PayrollFilingResponsibilityPolicy::NotAuthorized => e
          render json: { error: e.message }, status: :forbidden
        end

        # DELETE /api/v1/admin/year_end/box12_classifications/:id
        def destroy
          removed = YearEnd::Box12Classifications::Recorder.new(
            company: current_company,
            actor: current_user,
            tax_year: Date.current.year
          ).destroy!(classification_id: params[:id]) do
            revalidate_current_company_write_access!(company: current_company)
          end
          render json: { data: removed }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Box 12 classification not found" }, status: :not_found
        rescue PayrollFilingResponsibilityPolicy::NotAuthorized => e
          render json: { error: e.message }, status: :forbidden
        end

        # GET /api/v1/admin/year_end/box12_classifications/csv_preview?year=2026
        def csv_preview
          year = parse_year!
          workspace = YearEnd::Box12Classifications::Workspace.new(
            company: current_company,
            year: year,
            user: current_user
          ).call
          exporter = YearEnd::Box12Classifications::CsvPreviewExporter.new(
            company: current_company,
            year: year,
            rows: workspace[:csv_preview_rows]
          )
          send_data exporter.generate,
                    filename: exporter.filename,
                    type: "text/csv; charset=utf-8",
                    disposition: "attachment"
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def parse_year!(value = params[:year])
          year = Integer(value, exception: false)
          unless year && year >= YearEnd::Checklist::FIRST_TAX_YEAR && year <= Date.current.year + 1
            raise ArgumentError, "Choose a tax year from #{YearEnd::Checklist::FIRST_TAX_YEAR} to #{Date.current.year + 1}"
          end

          year
        end
      end
    end
  end
end
