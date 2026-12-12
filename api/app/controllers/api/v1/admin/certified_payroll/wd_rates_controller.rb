# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # Trade rates on one wage determination revision (BUILD_PLAN.md CP-0.4).
        class WdRatesController < BaseController
          rescue_from ::CertifiedPayroll::WageDeterminationSetup::ImportRejected do |error|
            render json: { error: "Some rows could not be imported. Nothing was changed.", import: ::CertifiedPayroll::SetupPresenter.rate_import(error.import) },
              status: :unprocessable_entity
          end

          def create
            rate = ::CertifiedPayroll::WageDeterminationSetup.create_rate!(
              wage_determination: wage_determination, actor: current_user, attrs: rate_params.merge(classification_id: params[:classification_id]),
              revalidate: revalidate
            )
            render json: { rate: ::CertifiedPayroll::SetupPresenter.wd_rate(rate) }, status: :created
          end

          def update
            rate = ::CertifiedPayroll::WageDeterminationSetup.update_rate!(
              rate: find_rate, actor: current_user, attrs: rate_params.merge(classification_id: params[:classification_id]),
              revalidate: revalidate
            )
            render json: { rate: ::CertifiedPayroll::SetupPresenter.wd_rate(rate) }
          end

          def destroy
            ::CertifiedPayroll::WageDeterminationSetup.destroy_rate!(rate: find_rate, actor: current_user, revalidate: revalidate)
            head :no_content
          end

          # text: pasted CSV or tab-separated rates. Without commit it only previews; with commit: true it
          # applies every row, or none when any row has an error.
          def import
            text = params[:text].to_s
            unless ActiveModel::Type::Boolean.new.cast(params[:commit])
              import = ::CertifiedPayroll::WageDeterminationSetup.preview_rates(wage_determination: wage_determination, text: text)
              return render json: { import: ::CertifiedPayroll::SetupPresenter.rate_import(import), committed: false }
            end

            import = ::CertifiedPayroll::WageDeterminationSetup.import_rates!(
              wage_determination: wage_determination, actor: current_user, text: text, revalidate: revalidate
            )
            fresh = CertifiedPayrollWageDetermination.includes(rates: :classification).find(wage_determination.id)
            render json: {
              import: ::CertifiedPayroll::SetupPresenter.rate_import(import), committed: true,
              wage_determination: ::CertifiedPayroll::SetupPresenter.wage_determination(
                fresh, rates: fresh.rates.sort_by { |rate| [ rate.classification.name.downcase, rate.id ] }
              )
            }
          end

          private

          def wage_determination
            @wage_determination ||= CertifiedPayrollWageDetermination.where(company_id: current_company.id, project_id: params[:project_id])
              .find(params[:wage_determination_id])
          end

          def find_rate
            CertifiedPayrollWdRate.where(company_id: current_company.id, wage_determination_id: wage_determination.id)
              .includes(:classification).find(params[:id])
          end

          def rate_params
            params.permit(*::CertifiedPayroll::WageDeterminationSetup::RATE_ATTRIBUTES).to_h.symbolize_keys
          end
        end
      end
    end
  end
end
