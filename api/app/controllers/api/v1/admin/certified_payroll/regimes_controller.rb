# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # The wage regime layers on one project.
        class RegimesController < BaseController
          def create
            regime = ::CertifiedPayroll::Setup.add_regime!(
              project: project, actor: current_user, attrs: regime_params, revalidate: revalidate
            )
            render json: { regime: ::CertifiedPayroll::SetupPresenter.regime(regime) }, status: :created
          end

          def update
            regime = ::CertifiedPayroll::Setup.update_regime!(
              regime: project_regime, actor: current_user, attrs: regime_params, revalidate: revalidate
            )
            render json: { regime: ::CertifiedPayroll::SetupPresenter.regime(regime) }
          end

          def destroy
            ::CertifiedPayroll::Setup.remove_regime!(regime: project_regime, actor: current_user, revalidate: revalidate)
            head :no_content
          end

          private

          def project
            @project ||= CertifiedPayrollProject.where(company_id: current_company.id).find(params[:project_id])
          end

          def project_regime
            CertifiedPayrollProjectRegime.where(company_id: current_company.id, project_id: project.id).find(params[:id])
          end

          def regime_params
            params.permit(*::CertifiedPayroll::Setup::REGIME_ATTRIBUTES).to_h.symbolize_keys
          end
        end
      end
    end
  end
end
