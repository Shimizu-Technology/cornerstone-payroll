# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # A project's portal export settings (docs/certified-payroll/BUILD_PLAN.md
        # CP-2.2): portal codes, classification and deduction code maps, rows per
        # file and the personal-details opt-in. Dark behind the
        # payroll.certified_payroll.portal_exports child switch: 403
        # portal_exports_off while it is off (403 module_off while certified
        # payroll itself is). Reading is payroll operations; changing is client
        # configuration, and turning on personal details needs the stricter
        # admin-only Form I-9 capability (PortalMappings::PII_CAPABILITY).
        class PortalMappingsController < BaseController
          rescue_from ::CertifiedPayroll::PortalMappings::Off do |error|
            render json: { code: "portal_exports_off", error: error.message }, status: :forbidden
          end
          rescue_from ::CertifiedPayroll::PortalMappings::Forbidden do |error|
            render json: { error: error.message }, status: :forbidden
          end
          rescue_from ::CertifiedPayroll::PortalFormats::Unavailable do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end

          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY,
              required_keys: [ ::CertifiedPayroll::Setup::KEY ], optional_keys: [ ::CertifiedPayroll::PortalMappings::KEY ]) do |activations|
              raise ::CertifiedPayroll::PortalMappings::Off, ::CertifiedPayroll::PortalMappings::OFF_MESSAGE unless
                activations.key?(::CertifiedPayroll::PortalMappings::KEY)

              project = find_project
              mappings = CertifiedPayrollPortalMapping.where(company_id: current_company.id, project_id: project.id)
                .includes(:pii_opted_in_by).order(:portal_type, :id)
              render json: {
                can_manage: can_manage?, can_include_pii: can_include_pii?,
                options: ::CertifiedPayroll::PortalMappings.options(project),
                mappings: mappings.map { |mapping| ::CertifiedPayroll::PortalMappings.json(mapping) }
              }
            end
          end

          def create
            ensure_portal_exports_open!
            mapping = ::CertifiedPayroll::PortalMappings.create!(project: find_project, portal_type: params[:portal_type], actor: current_user,
              attrs: mapping_params, revalidate: revalidate)
            render json: { mapping: ::CertifiedPayroll::PortalMappings.json(mapping) }, status: :created
          end

          def update
            ensure_portal_exports_open!
            project = find_project
            mapping = CertifiedPayrollPortalMapping.where(company_id: current_company.id, project_id: project.id).find(params[:id])
            mapping = ::CertifiedPayroll::PortalMappings.update!(mapping: mapping, actor: current_user, attrs: mapping_params,
              expected_lock_version: params[:lock_version], revalidate: revalidate)
            render json: { mapping: ::CertifiedPayroll::PortalMappings.json(mapping) }
          end

          private

          def find_project
            CertifiedPayrollProject.where(company_id: current_company.id).find(params[:project_id])
          end

          def can_include_pii?
            ::CertifiedPayroll::PortalMappings.can_include_pii?(current_user)
          end

          # Answer 403 for a switched-off company before looking anything up (no
          # 404 that reveals whether a project exists). The write re-checks both
          # switches under the lock.
          def ensure_portal_exports_open!
            raise ModuleSwitch::Off, ::CertifiedPayroll::Setup::OFF_MESSAGE unless ModuleSwitch.on?(current_company, ::CertifiedPayroll::Setup::KEY)
            raise ::CertifiedPayroll::PortalMappings::Off, ::CertifiedPayroll::PortalMappings::OFF_MESSAGE unless
              ModuleSwitch.on?(current_company, ::CertifiedPayroll::PortalMappings::KEY)
          end

          def mapping_params
            permitted = params.permit(:portal_project_code, :portal_contractor_id, :max_rows_per_file, :include_pii, :pii_acknowledged).to_h
            permitted[:classification_mappings] = params[:classification_mappings] if params.key?(:classification_mappings)
            permitted[:deduction_mappings] = params[:deduction_mappings] if params.key?(:deduction_mappings)
            permitted.symbolize_keys
          end
        end
      end
    end
  end
end
