# frozen_string_literal: true

module Api
  module V1
    module Admin
      module PayPeriods
        # A committed pay run's post-commit fulfillment steps. Reading the
        # steps, their history and their proof stays available after
        # payroll.firm_ops is turned off; starting steps, changing them and
        # attaching proof need it on.
        class FulfillmentStepsController < BaseController
          WRITE_ACTIONS = %i[create update attach_proof].freeze

          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as_write!, only: WRITE_ACTIONS
          before_action :forbid_write_maintenance!, only: WRITE_ACTIONS

          rescue_from FulfillmentSteps::TransitionService::Forbidden, FulfillmentSteps::Initializer::Forbidden do |error|
            render json: { error: error.message }, status: :forbidden
          end
          rescue_from FulfillmentSteps::TransitionService::Off, FulfillmentSteps::Initializer::Off do |error|
            render json: { error: error.message, code: "firm_ops_off" }, status: :unprocessable_content
          end
          rescue_from FulfillmentSteps::TransitionService::Conflict do |error|
            render json: { error: error.message, code: "stale_step" }, status: :conflict
          end
          rescue_from FulfillmentSteps::TransitionService::Invalid, FulfillmentSteps::Initializer::Invalid,
            ClientDocumentScanner::Blocked, ActiveRecord::RecordInvalid do |error|
            render json: { error: error.message }, status: :unprocessable_content
          end
          rescue_from FulfillmentSteps::ProofService::NotFound do |error|
            render json: { error: error.message }, status: :not_found
          end
          rescue_from R2StorageService::UploadError, R2StorageService::DownloadError do |error|
            render json: { error: error.message, code: "storage_unavailable" }, status: :service_unavailable
          end
          rescue_from ModuleSwitch::OrganizationChanged do
            render json: { error: "This client moved to another organization. Reload and try again." }, status: :conflict
          end

          # GET /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps
          def index
            skip_default_audit_log!
            render json: FulfillmentSteps::Presenter.call(pay_period: pay_period)
          end

          # POST /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/initialize
          # Repeating the request adds nothing and changes no existing step.
          def create
            skip_default_audit_log!
            result = FulfillmentSteps::Initializer.call(pay_period: pay_period, actor: current_user)
            render json: {
              created_step_keys: result.fetch(:created_step_keys),
              steps: result.fetch(:steps).map { |step| FulfillmentSteps::Initializer.present(step, company: current_company) }
            }
          end

          # PATCH /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/:id
          def update
            skip_default_audit_log!
            FulfillmentSteps::TransitionService.update!(
              pay_period: pay_period,
              step_id: params[:id],
              actor: current_user,
              expected_lock_version: params[:expected_lock_version],
              changes: params.permit(*FulfillmentSteps::TransitionService::CHANGE_KEYS).to_h
            )
            render json: FulfillmentSteps::Presenter.call(pay_period: pay_period.reload)
          end

          # POST /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/:id/proof
          # Uploads a new staff-only file (file) or links an existing one
          # (client_document_id) as the step's proof.
          def attach_proof
            skip_default_audit_log!
            options = { pay_period: pay_period, step_id: params[:id], actor: current_user, expected_lock_version: params[:expected_lock_version] }
            if params[:file].present?
              FulfillmentSteps::ProofService.upload!(**options, file: params[:file], title: params[:title])
            elsif params[:client_document_id].present?
              FulfillmentSteps::ProofService.link!(**options, client_document_id: params[:client_document_id])
            else
              return render json: { error: "Choose a file to upload or a staff-only file to link." }, status: :unprocessable_content
            end
            render json: FulfillmentSteps::Presenter.call(pay_period: pay_period.reload)
          end

          # GET /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/:id/proof_documents/:document_id
          # Any file this step has held as proof, current or replaced.
          def download_proof
            response.set_header("X-Content-Type-Options", "nosniff")
            step = PayPeriodFulfillmentStep.find_by!(id: params[:id], company_id: current_company_id, pay_period_id: pay_period.id)
            document = proof_document_for(step)
            return render json: { error: "File not found" }, status: :not_found unless document

            document.ensure_usable_for!(:download, staff_read: true)
            data = R2StorageService.new.download(document.file_key)
            return render json: { error: "File not found" }, status: :not_found unless data

            AuditLog.record!(
              user: current_user,
              company_id: document.company_id,
              organization_id: current_company.organization_id,
              action: "pay_period_fulfillment_step#download_proof",
              record_type: "client_documents",
              record_id: document.id,
              subject_name: document.title,
              metadata: PortalActivity.document_metadata(document).merge(pay_period_fulfillment_step_id: step.id, step_key: step.step_key),
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              event_category: "document_access"
            )
            skip_default_audit_log!
            send_data data, filename: document.download_filename, type: document.content_type, disposition: "attachment"
          end

          # GET /api/v1/admin/pay_periods/:pay_period_id/fulfillment_steps/linkable_documents
          # Staff-only, active, usable files of this company that can be linked as proof.
          def linkable_documents
            skip_default_audit_log!
            scope = ClientDocumentScanner.usable(ClientDocument.where(company_id: current_company_id, visible_to_client: false).active)
            if params[:search].present?
              term = "%#{ClientDocument.sanitize_sql_like(params[:search].to_s.strip.first(200))}%"
              scope = scope.where("client_documents.title ILIKE :term OR client_documents.file_name ILIKE :term", term: term)
            end
            render json: {
              data: scope.recent_first.limit(25).map do |document|
                { id: document.id, title: document.title, file_name: document.file_name, category: document.category, created_at: document.created_at.iso8601 }
              end
            }
          end

          private

          def pay_period
            @pay_period ||= PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
          end

          def proof_document_for(step)
            raw_id = params[:document_id].to_s
            return nil unless raw_id.match?(/\A[1-9]\d{0,18}\z/)

            document_id = raw_id.to_i
            referenced = step.proof_document_id == document_id ||
              PayPeriodFulfillmentStepEvent.exists?(company_id: step.company_id, pay_period_fulfillment_step_id: step.id, client_document_id: document_id)
            referenced ? ClientDocument.find_by(id: document_id, company_id: step.company_id) : nil
          end

          def forbid_view_as_write!
            return unless Current.view_as_grant

            render json: {
              error: "Fulfillment steps cannot be changed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end
        end
      end
    end
  end
end
