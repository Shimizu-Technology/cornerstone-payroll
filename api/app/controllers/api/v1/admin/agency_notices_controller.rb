# frozen_string_literal: true

module Api
  module V1
    module Admin
      class AgencyNoticesController < ApplicationController
        include CompanyRlsScoped
        include Auditable

        class CompanyWriteAccessChanged < StandardError; end

        rescue_from CompanyWriteAccessChanged, ModuleSwitch::OrganizationChanged do
          render json: {
            error: "This client workspace is unavailable or your access has changed. Your changes were not saved.",
            code: "company_context_unavailable"
          }, status: :forbidden
        end

        rescue_from AgencyNotices::QueueQuery::UnauthorizedError do |error|
          render json: { error: error.message }, status: :forbidden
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
        before_action :set_notice, only: %i[update create_note attach_document unlink_document download_document]

        def index
          payload = queue_query(filter_params).call
          render json: payload
        end

        def show
          notice_id = parse_notice_id
          return render json: { error: "Agency notice not found" }, status: :not_found unless notice_id

          # Load the notice row and its timeline in one snapshot so status and
          # lock_version always match the events serialized beside them.
          snapshot_company, detail = AgencyNotices::QueueQuery.with_consistent_read_snapshot do
            snapshot_notice = AgencyNotice
              .includes(
                :company, :assigned_to, :created_by, :resolved_by, :linked_filing_record,
                { linked_w2c_batch: %i[ssa_filing_record drt_filing_record] }, :linked_form_941x,
                notice_documents: %i[attached_by client_document],
                events: %i[actor client_document]
              )
              .where(company_id: accessible_companies_relation.select(:id))
              .find_by(id: notice_id)
            next [ nil, nil ] unless snapshot_notice

            [ snapshot_notice.company, AgencyNotices::Serializer.detail(snapshot_notice) ]
          end
          return render json: { error: "Agency notice not found" }, status: :not_found unless snapshot_company
          return render json: { error: "Agency notice not found" }, status: :not_found unless verify_company_read_access!(snapshot_company)

          render json: {
            data: detail,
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
          ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(notice.reload)
          }, status: :created
        end

        def update
          notice = notice_service(@notice.company).update!(
            notice: @notice,
            attributes: update_params
          ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(notice.reload)
          }
        end

        def create_note
          notice_service(@notice.company).add_note!(
            notice: @notice,
            note: params[:note]
          ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }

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
            ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }
            enqueue_preview_generation(link.client_document)
          elsif params[:client_document_id].present?
            notice_service(@notice.company).link_existing_document!(
              notice: @notice,
              client_document_id: params[:client_document_id],
              role: params[:role]
            ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }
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
          ) { |locked_company, locked_actor| revalidate_company_write_access!(locked_company, locked_actor) }

          skip_default_audit_log!
          render json: {
            data: AgencyNotices::Serializer.detail(@notice.reload)
          }
        end

        def download_document
          response.set_header("Cache-Control", "private, no-store")
          response.set_header("X-Content-Type-Options", "nosniff")

          return render json: { error: "Agency notice not found" }, status: :not_found unless verify_company_read_access!(@notice.company)

          document = AgencyNotices::NoticeService.downloadable_document_for(
            notice: @notice,
            document_id: params[:document_id]
          )
          return render json: { error: "Document not found" }, status: :not_found unless document

          document.ensure_usable_for!(:download, staff_read: true)
          return render json: { error: "Agency notice not found" }, status: :not_found unless verify_company_read_access!(@notice.company)

          data = R2StorageService.new.download(document.file_key)
          return render json: { error: "File not found" }, status: :not_found unless data

          rechecked = reverify_download_after_fetch!(document: document)
          return if performed?

          fresh_user = rechecked.fetch(:user)
          fresh_company = rechecked.fetch(:company)
          fresh_document = rechecked.fetch(:document)

          AuditLog.record!(
            user: fresh_user,
            company_id: fresh_company.id,
            organization_id: fresh_company.organization_id,
            action: "agency_notices#download_document",
            record_type: "client_documents",
            record_id: fresh_document.id,
            subject_name: fresh_document.title,
            metadata: PortalActivity.document_metadata(fresh_document).merge(
              agency_notice_id: @notice.id,
              notice_code: @notice.notice_code
            ),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            event_category: "document_access"
          )
          skip_default_audit_log!
          send_data data,
            filename: fresh_document.download_filename,
            type: fresh_document.content_type,
            disposition: "attachment"
        end

        def assignees
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          authorized, eligible = AgencyNotices::EligibleAssigneesQuery.fetch(
            company: company,
            actor: current_user,
            organization_id: current_user.organization_id
          )
          return render json: { error: "Company not found" }, status: :not_found unless authorized

          render json: { data: eligible }
        end

        def linkable_documents
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          page_num = parsed_picker_page
          per_page = parsed_picker_per_page
          authorized_company_ids = accessible_companies_relation.where(id: company.id).select(:id)
          scope = ClientDocumentScanner.usable(ClientDocument.where(company_id: authorized_company_ids).active)
            .recent_first

          if params[:search].present?
            term = "%#{ClientDocument.sanitize_sql_like(params[:search].to_s.strip.first(200))}%"
            scope = scope.where("client_documents.title ILIKE :term OR client_documents.file_name ILIKE :term", term: term)
          end

          total_count, docs = AgencyNotices::QueueQuery.with_consistent_read_snapshot do
            [ scope.count, scope.offset((page_num - 1) * per_page).limit(per_page).to_a ]
          end
          return render json: { error: "Company not found" }, status: :not_found unless verify_company_read_access!(company)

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
            end,
            meta: {
              total_count: total_count,
              page: page_num,
              per_page: per_page,
              total_pages: (total_count.to_f / per_page).ceil
            }
          }
        end

        def filing_records
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          page_num = parsed_picker_page
          per_page = parsed_picker_per_page
          authorized_company_ids = accessible_companies_relation.where(id: company.id).select(:id)
          scope = PayrollFilingRecord.where(company_id: authorized_company_ids)
            .order(tax_year: :desc, quarter: :desc, submitted_at: :desc, id: :desc)

          if params[:search].present?
            term = "%#{PayrollFilingRecord.sanitize_sql_like(params[:search].to_s.strip.first(200))}%"
            scope = scope.where(
              "payroll_filing_records.confirmation_number ILIKE :term OR payroll_filing_records.filing_type ILIKE :term OR CAST(payroll_filing_records.tax_year AS TEXT) ILIKE :term",
              term: term
            )
          end

          total_count, records = AgencyNotices::QueueQuery.with_consistent_read_snapshot do
            [ scope.count, scope.offset((page_num - 1) * per_page).limit(per_page).to_a ]
          end
          return render json: { error: "Company not found" }, status: :not_found unless verify_company_read_access!(company)

          render json: {
            data: records.map { |record| AgencyNotices::Serializer.serialize_filing_record(record) },
            meta: {
              total_count: total_count,
              page: page_num,
              per_page: per_page,
              total_pages: (total_count.to_f / per_page).ceil
            }
          }
        end

        def linkable_amendments
          company = resolve_accessible_company!(params[:company_id])
          return if performed?

          authorized_company_ids = accessible_companies_relation.where(id: company.id).select(:id)
          w2c_scope = W2cCorrectionBatch.includes(:ssa_filing_record, :drt_filing_record)
            .where(company_id: authorized_company_ids)
            .order(tax_year: :desc, sequence_number: :desc, id: :desc)
            .limit(100)
          form_941x_scope = Form941xCorrection.where(company_id: authorized_company_ids)
            .ordered
            .limit(100)

          w2c_batches, form_941x_corrections = AgencyNotices::QueueQuery.with_consistent_read_snapshot do
            [ w2c_scope.to_a, form_941x_scope.to_a ]
          end
          return render json: { error: "Company not found" }, status: :not_found unless verify_company_read_access!(company)

          render json: {
            data: {
              w2c_batches: w2c_batches.map { |batch| AgencyNotices::Serializer.serialize_w2c_batch(batch) },
              form_941x_corrections: form_941x_corrections.map { |correction| AgencyNotices::Serializer.serialize_form_941x(correction) }
            }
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

          required_capability = StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name) || :payroll_operations
          unless current_user.payroll_access_allowed? && StaffRolePolicy.allowed?(current_user, required_capability)
            return render json: { error: StaffRolePolicy.error_message(required_capability) }, status: :forbidden
          end

          raw_org_id = request.headers["X-Organization-Id"].presence
          if raw_org_id && raw_org_id != current_user.organization_id.to_s
            render json: { error: "You do not have access to this organization" }, status: :forbidden
          end
        end

        def queue_query(query_params = {})
          AgencyNotices::QueueQuery.new(
            user: current_user,
            params: query_params
          )
        end

        def accessible_companies_relation
          AgencyNotices::QueueQuery.accessible_companies_relation(
            current_user,
            organization_id: current_user&.organization_id
          )
        end

        def resolve_accessible_company!(raw_company_id)
          raw = raw_company_id.to_s
          unless raw.match?(/\A[1-9]\d{0,18}\z/)
            render json: { error: "Select a valid client company" }, status: :unprocessable_entity
            return nil
          end

          company = accessible_companies_relation.find_by(id: raw.to_i)
          unless company && company.organization_id == current_user.organization_id
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          company
        end

        def parse_notice_id
          raw_id = params[:id].to_s
          raw_id.to_i if raw_id.match?(/\A[1-9]\d{0,18}\z/)
        end

        def set_notice
          notice_id = parse_notice_id
          return render json: { error: "Agency notice not found" }, status: :not_found unless notice_id

          @notice = AgencyNotice.includes(
            :company, :assigned_to, :created_by, :resolved_by, :linked_filing_record,
            { linked_w2c_batch: %i[ssa_filing_record drt_filing_record] }, :linked_form_941x
          )
            .where(company_id: accessible_companies_relation.select(:id))
            .find_by(id: notice_id)
          return if @notice

          render json: { error: "Agency notice not found" }, status: :not_found
        end

        def verify_company_read_access!(company)
          return false unless company

          ApplicationRecord.uncached do
            fresh_user = User.includes(:organization).find_by(id: current_user&.id)
            return false unless fresh_user&.active? && fresh_user.payroll_access_allowed?(deactivate_closed_practice: false) &&
              fresh_user.organization_id == current_user.organization_id &&
              StaffRolePolicy.allowed?(fresh_user, :staff_workspace)

            fresh_company = AgencyNotices::QueueQuery.new(user: fresh_user)
              .accessible_companies
              .find_by(id: company.id)
            return false unless fresh_company && fresh_company.organization_id == current_user.organization_id &&
              !fresh_company.practice_copy? && !fresh_company.legacy_demo?

            StaffRolePolicy.allowed?(fresh_user, :payroll_operations, company: fresh_company) &&
              CompanyStaffAccess.active_staff_for_company?(
                user_id: fresh_user.id,
                company: fresh_company,
                capability: :payroll_operations
              )
          end
        end

        def reverify_download_after_fetch!(document:)
          fresh_user = nil
          fresh_company = nil
          fresh_document = nil

          ApplicationRecord.uncached do
            fresh_user = User.includes(:organization).find_by(id: current_user&.id)
            unless fresh_user&.active? && fresh_user.payroll_access_allowed?(deactivate_closed_practice: false) &&
                fresh_user.organization_id == current_user.organization_id &&
                StaffRolePolicy.allowed?(fresh_user, :staff_workspace)
              render json: { error: "Staff access required" }, status: :forbidden
              return nil
            end

            fresh_company = AgencyNotices::QueueQuery.new(user: fresh_user)
              .accessible_companies
              .find_by(id: @notice.company_id)
            unless fresh_company && fresh_company.organization_id == current_user.organization_id &&
                !fresh_company.practice_copy? && !fresh_company.legacy_demo? &&
                StaffRolePolicy.allowed?(fresh_user, :payroll_operations, company: fresh_company) &&
                CompanyStaffAccess.active_staff_for_company?(
                  user_id: fresh_user.id,
                  company: fresh_company,
                  capability: :payroll_operations
                )
              render json: { error: "Agency notice not found" }, status: :not_found
              return nil
            end

            fresh_notice = AgencyNotice.find_by(id: @notice.id, company_id: fresh_company.id)
            fresh_document = if fresh_notice
              AgencyNotices::NoticeService.downloadable_document_for(
                notice: fresh_notice,
                document_id: document.id
              )
            end
            unless fresh_document && fresh_document.file_key == document.file_key
              render json: { error: "Document not found" }, status: :not_found
              return nil
            end
          end

          fresh_document.ensure_usable_for!(:download, staff_read: true)
          { user: fresh_user, company: fresh_company, document: fresh_document }
        end

        def revalidate_company_write_access!(locked_company, locked_actor)
          unless AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)
            raise CompanyWriteAccessChanged
          end

          locked_actor
        end

        def notice_service(_company)
          AgencyNotices::NoticeService.new(
            actor: current_user,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            expected_organization_id: current_user.organization_id
          )
        end

        def parsed_picker_page
          raw = params[:page].to_i
          raw.positive? ? raw.clamp(1, 1000) : 1
        end

        def parsed_picker_per_page
          raw = params[:per_page].to_i
          raw.positive? ? raw.clamp(1, 100) : 25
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
          permitted = source.permit(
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
            :linked_w2c_batch_id,
            :linked_form_941x_id,
            :receipt_reference,
            :note
          )
          validate_scalar_id_params!(source, permitted)
        end

        def update_params
          source = params[:agency_notice].is_a?(ActionController::Parameters) ? params.require(:agency_notice) : params
          permitted = source.permit(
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
            :linked_w2c_batch_id,
            :linked_form_941x_id,
            :lock_version,
            :note
          )
          validate_scalar_id_params!(source, permitted)
        end

        # ActionController::Parameters#permit silently drops non-scalar JSON arrays
        # and objects for scalar keys. Reject those explicitly so malformed payloads
        # fail with 422 instead of silently clearing or ignoring ID fields.
        def validate_scalar_id_params!(source, permitted)
          {
            assigned_to_id: "Invalid assignee ID",
            linked_w2c_batch_id: "Invalid W-2c batch ID",
            linked_form_941x_id: "Invalid Form 941-X correction ID"
          }.each do |key, message|
            next unless source.key?(key)
            next if permitted.key?(key)

            raise AgencyNotices::NoticeService::ValidationError, message
          end

          permitted
        end

        def enqueue_preview_generation(document)
          return unless document.preview_generation_required?

          GenerateClientDocumentPreviewJob.perform_later(document.id)
        end
      end
    end
  end
end
