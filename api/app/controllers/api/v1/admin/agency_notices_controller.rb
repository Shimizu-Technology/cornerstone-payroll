# frozen_string_literal: true

module Api
  module V1
    module Admin
      class AgencyNoticesController < ApplicationController
        include CompanyRlsScoped
        include Auditable

        class CompanyWriteAccessChanged < StandardError; end

        rescue_from CompanyWriteAccessChanged do
          render json: {
            error: "This client workspace is unavailable or your access has changed. Your changes were not saved.",
            code: "company_context_unavailable"
          }, status: :forbidden
        end

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switch_off" }, status: :forbidden
        end

        rescue_from ActiveRecord::StaleObjectError do
          render json: {
            error: "This agency notice was updated by another user. Reload the notice and try again.",
            code: "stale_object"
          }, status: :conflict
        end

        rescue_from AgencyNotices::NoticeService::Conflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from AgencyNotices::NoticeService::NotFound do |error|
          render json: { error: error.message }, status: :not_found
        end

        rescue_from AgencyNotices::NoticeService::Error, ArgumentError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ClientDocumentScanner::Blocked, ClientDocument::RetainedEvidenceError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from R2StorageService::UploadError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: {
            error: error.record.errors.full_messages.join(", "),
            details: error.record.errors.messages
          }, status: :unprocessable_entity
        end

        before_action :require_agency_notices_access!
        before_action :set_notice, only: %i[show update create_note attach_document unlink_document download_document]

        def index
          payload = queue_query(filter_params).call
          render json: payload
        end

        def show
          render json: {
            data: AgencyNotices::Serializer.detail(@notice),
            meta: {
              as_of_chst: PayrollBusinessClock.today.iso8601,
              timezone: PayrollBusinessClock::TIME_ZONE,
              scope_cue: AgencyNotices::RoutingCue::SCOPE_CUE
            }
          }
        end

        def create
          company = resolve_accessible_company!(create_company_id)
          return if performed?

          notice = notice_service(company).create!(
            company: company,
            attributes: create_params
          ) { |locked_company| revalidate_company_write_access!(locked_company) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(notice.reload)
          }, status: :created
        end

        def update
          notice = notice_service(@notice.company).update!(
            notice: @notice,
            attributes: update_params
          ) { |locked_company| revalidate_company_write_access!(locked_company) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(notice.reload)
          }
        end

        def create_note
          notice_service(@notice.company).add_note!(
            notice: @notice,
            note: params[:note]
          ) { |locked_company| revalidate_company_write_access!(locked_company) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(@notice.reload)
          }, status: :created
        end

        def attach_document
          if params[:file].present?
            link = notice_service(@notice.company).upload_document!(
              notice: @notice,
              file: params[:file],
              title: params[:title],
              role: params[:role],
              notes: params[:notes]
            ) { |locked_company| revalidate_company_write_access!(locked_company) }
            enqueue_preview_generation(link.client_document)
          elsif params[:client_document_id].present?
            notice_service(@notice.company).link_existing_document!(
              notice: @notice,
              client_document_id: params[:client_document_id],
              role: params[:role]
            ) { |locked_company| revalidate_company_write_access!(locked_company) }
          else
            return render json: { error: "Choose a file to upload or select an existing client document to link" }, status: :unprocessable_entity
          end

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(@notice.reload)
          }, status: :created
        end

        def unlink_document
          notice_service(@notice.company).unlink_document!(
            notice: @notice,
            client_document_id: params[:document_id],
            note: params[:note]
          ) { |locked_company| revalidate_company_write_access!(locked_company) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(@notice.reload)
          }
        end

        def download_document
          response.set_header("Cache-Control", "private, no-store")
          response.set_header("X-Content-Type-Options", "nosniff")

          document = AgencyNotices::NoticeService.downloadable_document_for(
            notice: @notice,
            document_id: params[:document_id]
          )
          return render json: { error: "Document not found" }, status: :not_found unless document

          document.ensure_usable_for!(:download, staff_read: true)
          data = R2StorageService.new.download(document.file_key)
          return render json: { error: "File not found" }, status: :not_found unless data

          AuditLog.record!(
            user: current_user,
            company_id: @notice.company_id,
            organization_id: @notice.company.organization_id,
            action: "agency_notices#download_document",
            record_type: "client_documents",
            record_id: document.id,
            subject_name: document.title,
            metadata: PortalActivity.document_metadata(document).merge(
              agency_notice_id: @notice.id,
              notice_code: @notice.notice_code
            ),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            event_category: "document_access"
          )
          skip_default_audit_log!
          send_data data,
            filename: document.download_filename,
            type: document.content_type,
            disposition: "attachment"
        end

        def assignees
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          render json: {
            data: AgencyNotices::EligibleAssigneesQuery.call(company: company)
          }
        end

        def linkable_documents
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          docs = ClientDocument.where(company_id: company.id)
            .active
            .where.not(scan_status: ClientDocumentScanner::BLOCKED_STATUSES)
            .recent_first
            .limit(100)

          render json: {
            data: docs.map do |doc|
              {
                id: doc.id,
                title: doc.title,
                file_name: doc.file_name,
                category: doc.category,
                visible_to_client: doc.visible_to_client,
                evidence_retained: doc.evidence_retained,
                created_at: doc.created_at.iso8601
              }
            end
          }
        end

        def filing_records
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          records = PayrollFilingRecord.where(company_id: company.id)
            .order(tax_year: :desc, quarter: :desc, submitted_at: :desc, id: :desc)
            .limit(100)

          render json: {
            data: records.map { |record| AgencyNotices::Serializer.serialize_filing_record(record) }
          }
        end

        private

        def rls_system_reason
          "Agency notices span authorized staff companies"
        end

        def require_agency_notices_access!
          response.headers["Cache-Control"] = "private, no-store"

          if Current.view_as_grant
            return render json: { error: "Staff access required" }, status: :forbidden
          end

          unless current_user && StaffRolePolicy.allowed?(current_user, :staff_workspace)
            return render json: { error: "Staff access required" }, status: :forbidden
          end

          unless current_user.payroll_access_allowed? && StaffRolePolicy.allowed?(current_user, :payroll_operations)
            return render json: { error: StaffRolePolicy.error_message(:payroll_operations) }, status: :forbidden
          end

          raw_org_id = request.headers["X-Organization-Id"].presence
          return unless raw_org_id

          unless raw_org_id.to_s.match?(/\A[1-9]\d{0,18}\z/)
            return render json: { error: "Invalid organization context" }, status: :unprocessable_entity
          end

          if current_user.super_admin?
            org = Organization.find_by(id: raw_org_id.to_i)
            return render json: { error: "Organization not found" }, status: :not_found unless org
            @scoped_organization_id = org.id
          elsif raw_org_id != current_user.organization_id.to_s
            render json: { error: "You do not have access to this organization" }, status: :forbidden
          end
        end

        def scoped_organization_id
          @scoped_organization_id || current_user.organization_id
        end

        def queue_query(query_params = {})
          AgencyNotices::QueueQuery.new(
            user: current_user,
            params: query_params,
            organization_id: scoped_organization_id
          )
        end

        def accessible_company_ids
          @accessible_company_ids ||= queue_query.accessible_company_ids
        end

        def resolve_accessible_company!(raw_company_id)
          raw = raw_company_id.to_s
          unless raw.match?(/\A[1-9]\d{0,18}\z/)
            render json: { error: "Select a valid client company" }, status: :unprocessable_entity
            return nil
          end

          company_id = raw.to_i
          unless accessible_company_ids.include?(company_id)
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          company = Company.find_by(id: company_id)
          unless company
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          company
        end

        def set_notice
          raw_id = params[:id].to_s
          unless raw_id.match?(/\A[1-9]\d{0,18}\z/)
            return render json: { error: "Agency notice not found" }, status: :not_found
          end

          @notice = AgencyNotice.includes(:company, :assigned_to, :created_by, :resolved_by, :linked_filing_record)
            .find_by(id: raw_id.to_i, company_id: accessible_company_ids)
          return if @notice

          render json: { error: "Agency notice not found" }, status: :not_found
        end

        def revalidate_company_write_access!(locked_company)
          actor = User.lock.find_by(id: current_user&.id)
          locked_company.company_assignments.where(user_id: actor&.id).lock.load
          allowed = actor&.active? && actor.payroll_access_allowed? &&
            !locked_company.practice_copy? && !locked_company.legacy_demo? &&
            locked_company.active? && locked_company.organization&.active? &&
            if actor.super_admin?
              true
            else
              CompanyStaffAccess.active_staff_for_company?(
                user_id: actor.id,
                company: locked_company,
                capability: :payroll_operations
              )
            end
          raise CompanyWriteAccessChanged unless allowed

          actor
        end

        def notice_service(company)
          AgencyNotices::NoticeService.new(
            actor: current_user,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            expected_organization_id: company.organization_id
          )
        end

        def filter_params
          params.permit(:company_id, :agency, :assigned_to_id, :status, :search, :page, :per_page)
        end

        def create_company_id
          notice_payload = params[:agency_notice].is_a?(ActionController::Parameters) ? params[:agency_notice] : params
          notice_payload[:company_id].presence || params[:company_id].presence || request.headers["X-Company-Id"].presence
        end

        def create_params
          source = params[:agency_notice].is_a?(ActionController::Parameters) ? params.require(:agency_notice) : params
          source.permit(
            :agency,
            :notice_code,
            :title,
            :tax_year,
            :quarter,
            :notice_date,
            :received_on,
            :response_due_on,
            :assigned_to_id,
            :linked_filing_record_id,
            :receipt_reference,
            :note
          )
        end

        def update_params
          source = params[:agency_notice].is_a?(ActionController::Parameters) ? params.require(:agency_notice) : params
          source.permit(
            :agency,
            :notice_code,
            :title,
            :tax_year,
            :quarter,
            :notice_date,
            :received_on,
            :response_due_on,
            :assigned_to_id,
            :status,
            :disposition,
            :resolution_summary,
            :receipt_reference,
            :linked_filing_record_id,
            :lock_version,
            :note
          )
        end

        def enqueue_preview_generation(document)
          return unless document.preview_generation_required?

          GenerateClientDocumentPreviewJob.perform_later(document.id)
        end
      end
    end
  end
end
