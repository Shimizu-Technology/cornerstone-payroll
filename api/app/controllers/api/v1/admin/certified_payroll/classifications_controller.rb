# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        class ClassificationsController < BaseController
          def index
            classifications = CertifiedPayrollClassification.where(company_id: current_company.id)
              .includes(:timekeeping_work_category).ordered
            render json: {
              can_manage: can_manage?,
              options: ::CertifiedPayroll::SetupPresenter.options(current_company),
              classifications: classifications.map { |record| ::CertifiedPayroll::SetupPresenter.classification(record) }
            }
          end

          def create
            classification = ::CertifiedPayroll::Setup.create_classification!(
              company: current_company, actor: current_user, attrs: classification_params, revalidate: revalidate
            )
            render json: { classification: ::CertifiedPayroll::SetupPresenter.classification(classification) }, status: :created
          end

          def update
            record = CertifiedPayrollClassification.where(company_id: current_company.id).find(params[:id])
            updated = ::CertifiedPayroll::Setup.update_classification!(
              classification: record, actor: current_user, attrs: classification_params.merge(status: params[:status]), revalidate: revalidate
            )
            render json: { classification: ::CertifiedPayroll::SetupPresenter.classification(updated) }
          end

          private

          def classification_params
            params.permit(*::CertifiedPayroll::Setup::CLASSIFICATION_ATTRIBUTES).to_h.symbolize_keys
          end
        end
      end
    end
  end
end
