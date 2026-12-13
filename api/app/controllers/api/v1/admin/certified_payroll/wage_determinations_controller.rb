# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # Wage determination revisions on a project's regime layers, each with its
        # trade rates and incorporated PDF (BUILD_PLAN.md CP-0.4).
        class WageDeterminationsController < BaseController
          include ClientDocumentUploadRateLimit

          rescue_from R2StorageService::ConfigurationError, R2StorageService::UploadError do |error|
            render json: { error: error.message }, status: :service_unavailable
          end
          rescue_from ::CertifiedPayroll::WdDocumentDownload::IntegrityError do |error|
            render json: { error: error.message }, status: :service_unavailable
          end

          # The concern limits #create; this controller's upload is #upload_document.
          before_action :check_document_upload_rate!, only: :upload_document
          before_action :set_private_no_store_headers, only: %i[upload_document download_document]

          def index
            render json: {
              can_manage: can_manage?,
              wage_determinations: determinations.map { |record| present(record) },
              classifications: CertifiedPayrollClassification.where(company_id: current_company.id, status: "active")
                .includes(:timekeeping_work_category).ordered
                .map { |record| ::CertifiedPayroll::SetupPresenter.classification(record) }
            }
          end

          def create
            wd = ::CertifiedPayroll::WageDeterminationSetup.create!(
              project: project, actor: current_user, attrs: wd_params, revalidate: revalidate
            )
            render json: { wage_determination: present(wd) }, status: :created
          end

          def update
            wd = ::CertifiedPayroll::WageDeterminationSetup.update!(
              wage_determination: wage_determination, actor: current_user, attrs: wd_params, revalidate: revalidate
            )
            render json: { wage_determination: present(wd) }
          end

          # Multipart: file. A second upload replaces the document on the revision.
          def upload_document
            wd = ::CertifiedPayroll::WageDeterminationSetup.attach_document!(
              wage_determination: wage_determination, actor: current_user, file: params[:file], revalidate: revalidate,
              ip_address: request.remote_ip, user_agent: request.user_agent
            )
            skip_default_audit_log!
            render json: { wage_determination: present(wd) }
          end

          def download_document
            wd = wage_determination
            return render json: { error: "This revision has no document." }, status: :not_found unless wd.document?

            result = ::CertifiedPayroll::WdDocumentDownload.new(wage_determination: wd).fetch_verified_bytes!
            AuditLog.record!(
              user: current_user, company_id: current_company.id, organization_id: current_company.organization_id,
              action: "certified_payroll_wage_determination#download_document", record_type: "CertifiedPayrollWageDetermination",
              record_id: wd.id, subject_name: wd.label, event_category: "compliance", ip_address: request.remote_ip,
              user_agent: request.user_agent, metadata: { sha256: wd.source_document_sha256, project_id: wd.project_id }
            )
            skip_default_audit_log!
            send_data result.bytes, filename: result.filename, type: result.content_type, disposition: "attachment"
          end

          private

          def set_private_no_store_headers
            response.headers["Cache-Control"] = "private, no-store"
            response.headers["Pragma"] = "no-cache"
            response.headers["X-Content-Type-Options"] = "nosniff"
          end

          def project
            @project ||= CertifiedPayrollProject.where(company_id: current_company.id).find(params[:project_id])
          end

          def wage_determination
            CertifiedPayrollWageDetermination.where(company_id: current_company.id, project_id: project.id).find(params[:id])
          end

          def determinations
            CertifiedPayrollWageDetermination.where(company_id: current_company.id, project_id: project.id)
              .includes(rates: :classification).order(:project_regime_id, :effective_on, :id)
          end

          def present(record)
            ::CertifiedPayroll::SetupPresenter.wage_determination(
              record, rates: record.rates.sort_by { |rate| [ rate.classification.name.downcase, rate.id ] }
            )
          end

          # The layer id goes in as sent, so an array or hash is refused rather than dropped by strong parameters.
          def wd_params
            params.permit(*::CertifiedPayroll::WageDeterminationSetup::WD_ATTRIBUTES).to_h.symbolize_keys.merge(project_regime_id: params[:project_regime_id])
          end
        end
      end
    end
  end
end
