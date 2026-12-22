# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # Employee self-view and download for their own uploaded signed paper W-4
      # supplemental copies (W4-2c). Strictly scoped to form_kind='w4' and the
      # signed-in employee's own active or former-access link. Never exposes I-9
      # or W-9 uploads, internal notes, or storage keys. Out-of-scope records
      # return an empty 404 to prevent enumeration.
      class W4UploadsController < BaseController
        include EmployeePortalFrozenDocuments

        before_action :no_store, :require_w4_uploads_access!

        AUDIT_ACTION = "employee_w4_upload"
        UPLOAD_ID = /\A[1-9]\d{0,18}\z/

        # GET /api/v1/employee/w4_uploads
        def index
          uploads = visible_uploads.to_a
          replaced_by = {}
          uploads.each do |item|
            next if item.replaces_upload_id.blank?

            replaced_by[item.replaces_upload_id] ||= item.id
          end

          audit!("listed", record: @employee_link || @view_as_employee_context&.link || employee_access_context.employee,
            metadata: { count: uploads.size })
          render json: {
            w4_uploads: uploads.map { |upload| summary(upload, replaced_by_id: replaced_by[upload.id]) },
            paper_retention_notice: SignedFormUploadActions::PAPER_RETENTION_NOTICE
          }
        end

        # GET /api/v1/employee/w4_uploads/:id/download
        def download
          upload = find_upload
          return head :not_found unless upload

          result = SignedFormUploadDownloadService.new(upload: upload).fetch_verified_bytes!
          return head :not_found unless still_servable_upload?(upload)

          audit!("downloaded", record: upload,
            metadata: { form_kind: "w4", sha256: upload.sha256, employee_w4_election_id: upload.employee_w4_election_id })
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["X-Content-Type-Options"] = "nosniff"
          send_data result.bytes, filename: result.filename, type: result.content_type, disposition: "attachment"
        rescue ClientDocumentScanner::Blocked
          head :unprocessable_entity
        rescue SignedFormUploadDownloadService::IntegrityError
          head :service_unavailable
        end

        private

        def require_w4_uploads_access!
          company = employee_access_context.company
          # A 1099 contractor has no W-4 to upload.
          return head :not_found unless employee_access_context.employee.w2_employee?
          unless ModuleSwitch.on?(company, W4PaperEntryService::KEY) && ModuleSwitch.on?(company, EmployeeSignedFormUpload::SWITCH_KEY)
            return render json: { code: "module_switched_off" }, status: :not_found
          end
          head :not_found unless CompanyFeatures.for(company).employee_portal_feature?(:tax_forms)
        end

        def visible_uploads
          EmployeeSignedFormUpload
            .where(
              company_id: employee_access_context.company_id,
              employee_id: employee_access_context.employee_id,
              form_kind: "w4"
            )
            .includes(:employee_w4_election)
            .recent_first
        end

        def find_upload
          id = params[:id].to_s
          visible_uploads.find_by(id: id.to_i) if UPLOAD_ID.match?(id)
        end

        def still_servable_upload?(upload)
          ActiveRecord::Base.uncached do
            context = refreshed_document_access_context
            next false unless context
            next false unless context.employee.w2_employee?
            next false unless CompanyFeatures.for(context.company).employee_portal_feature?(:tax_forms)
            next false unless ModuleSwitch.on?(context.company, EmployeeSignedFormUpload::SWITCH_KEY)
            next false unless ModuleSwitch.on?(context.company, W4PaperEntryService::KEY)

            current = EmployeeSignedFormUpload.find_by(
              id: upload.id,
              company_id: context.company_id,
              employee_id: context.employee_id,
              form_kind: "w4"
            )
            current.present? && current.storage_key == upload.storage_key && current.sha256 == upload.sha256
          end
        end

        def summary(upload, replaced_by_id:)
          {
            id: upload.id.to_s,
            form_kind: "w4",
            received_on: upload.received_on.iso8601,
            form_year: upload.form_year,
            original_filename: upload.original_filename,
            content_type: upload.content_type,
            byte_size: upload.byte_size,
            replaces_upload_id: upload.replaces_upload_id&.to_s,
            replaced_by_upload_id: replaced_by_id&.to_s,
            election_effective_on: upload.employee_w4_election&.effective_on&.iso8601,
            created_at: upload.created_at.iso8601
          }
        end

        def audit!(event, record:, metadata: {})
          AuditLog.record!(
            actor: Current.actor, user: @current_user,
            organization_id: employee_access_context.company.organization_id, company_id: employee_access_context.company_id,
            action: "#{AUDIT_ACTION}##{event}", record_type: record.class.name, record_id: record.id,
            subject_name: employee_access_context.employee.display_name, event_category: "employee_portal",
            metadata: metadata.merge(
              employee_account_link_id: employee_access_context.id,
              employee_id: employee_access_context.employee_id
            ).compact
          )
          skip_default_audit_log!
        end
      end
    end
  end
end
