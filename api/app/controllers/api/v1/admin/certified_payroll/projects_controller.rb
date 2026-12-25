# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        class ProjectsController < BaseController
          def index
            projects = CertifiedPayrollProject.where(company_id: current_company.id)
              .includes(:timekeeping_site, :regimes).ordered.to_a
            counts = ::CertifiedPayroll::SetupPresenter.determination_counts_for(projects.flat_map(&:regimes))
            render json: {
              can_manage: can_manage?,
              options: ::CertifiedPayroll::SetupPresenter.options(current_company),
              projects: projects.map do |project|
                ::CertifiedPayroll::SetupPresenter.project(project, regimes: project.regimes.sort_by { |r| [ r.effective_on, r.regime_key, r.id ] },
                  determination_counts: counts)
              end
            }
          end

          def show
            project = CertifiedPayrollProject.where(company_id: current_company.id).find(params[:id])
            render json: {
              can_manage: can_manage?,
              options: ::CertifiedPayroll::SetupPresenter.options(current_company),
              project: ::CertifiedPayroll::SetupPresenter.project(project),
              # Whether the project page shows its portal export settings (CP-2.2).
              portal_exports_on: ModuleSwitch.on?(current_company, ::CertifiedPayroll::PortalMappings::KEY)
            }
          end

          def create
            project = ::CertifiedPayroll::Setup.create_project!(
              company: current_company, actor: current_user, attrs: project_params, revalidate: revalidate
            )
            render json: { project: ::CertifiedPayroll::SetupPresenter.project(project) }, status: :created
          end

          def update
            project = CertifiedPayrollProject.where(company_id: current_company.id).find(params[:id])
            updated = ::CertifiedPayroll::Setup.update_project!(
              project: project, actor: current_user, attrs: project_params.merge(status: params[:status]), revalidate: revalidate
            )
            render json: { project: ::CertifiedPayroll::SetupPresenter.project(updated) }
          end

          private

          def project_params
            params.permit(*::CertifiedPayroll::Setup::PROJECT_ATTRIBUTES).to_h.symbolize_keys
          end
        end
      end
    end
  end
end
