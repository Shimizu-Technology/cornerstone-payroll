# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff-only W-2c / W-3c correction batches for the selected company.
      # Writes need the corrected filings switch on and are never allowed in
      # test workspaces; recorded batches, replaced proof, and the summary PDF
      # stay readable after the switch is turned off.
      class W2cCorrectionBatchesController < BaseController
        include PdfGenerationFailureHandling

        # Rails tries handlers last-declared first, so generic handlers come first.
        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end
        rescue_from W2c::BatchService::Error, W2c::CorrectValueSuggester::Unavailable, Efw2cW2GuGenerator::InvalidFile, ReportValidationError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from ClientDocumentScanner::Blocked, ClientDocument::RetainedEvidenceError, R2StorageService::UploadError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from W2c::BatchService::NotFound do |error|
          render json: { error: error.message }, status: :not_found
        end
        rescue_from W2c::BatchService::Conflict do |error|
          render json: { error: error.message, code: error.code }, status: :conflict
        end
        rescue_from W2c::BatchService::Forbidden do |error|
          render json: { error: error.message, code: "insufficient_capability" }, status: :forbidden
        end
        rescue_from ActiveRecord::StaleObjectError do
          render json: { error: "This W-2c batch was updated by someone else. Reload it and try again.", code: "stale_object" }, status: :conflict
        end
        rescue_from W2c::BatchService::PracticeCopyBlocked do |error|
          render json: { error: error.message, code: "practice_copy" }, status: :forbidden
        end
        rescue_from ModuleSwitch::OrganizationChanged do
          render json: { error: "This client workspace is unavailable or your access has changed. Your changes were not saved.", code: "company_context_unavailable" }, status: :forbidden
        end
        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switch_off" }, status: :forbidden
        end

        before_action :no_store
        before_action :require_company!
        before_action :set_batch, except: %i[index create original_filing_records employee_options linkable_documents]

        def index
          scope = W2cCorrectionBatch.where(company_id: current_company.id).includes(:items, :prepared_by, :agency_notices)
            .order(tax_year: :desc, sequence_number: :desc)
          scope = scope.where(tax_year: params[:tax_year].to_i) if params[:tax_year].to_s.match?(/\A\d{4}\z/)
          render json: { data: scope.map { |batch| W2c::Serializer.summary(batch) }, meta: access_meta }
        end

        def show
          render_detail(@batch)
        end

        def create
          batch = service.create!(company: current_company, attributes: batch_params)
          render_detail(batch, status: :created)
        end

        def update
          render_detail(service.update!(batch: @batch, attributes: batch_params))
        end

        def original_filing_records
          year = params[:tax_year].to_i
          records = PayrollFilingRecord.where(company_id: current_company.id, filing_type: "w2_gu_w3_ss", tax_year: year)
            .originals.order(:agency, :sequence_number, :id)
          render json: { data: records.map { |record| W2c::Serializer.filing_record(record) } }
        end

        def employee_options
          employees = Employee.where(company_id: current_company.id)
            .where("COALESCE(employment_type, '') <> ?", "contractor")
            .order(:last_name, :first_name, :id)
            .limit(1000)
          render json: {
            data: employees.map do |employee|
              {
                id: employee.id,
                name: employee.full_name,
                first_name: employee.first_name,
                middle_name: employee.middle_name,
                last_name: employee.last_name,
                ssn_masked: W2c::Ssn.mask(employee.ssn_encrypted),
                active: employee.try(:active?),
                employment_type: employee.employment_type
              }
            end
          }
        end

        def linkable_documents
          scope = ClientDocumentScanner.usable(ClientDocument.where(company_id: current_company.id).active).recent_first
          if params[:search].present?
            term = "%#{ClientDocument.sanitize_sql_like(params[:search].to_s.strip.first(200))}%"
            scope = scope.where("client_documents.title ILIKE :term OR client_documents.file_name ILIKE :term", term: term)
          end
          render json: {
            data: scope.limit(50).map do |doc|
              { id: doc.id, title: W2c::Fields.redact_ssn_text(doc.title), file_name: W2c::Fields.redact_ssn_text(doc.file_name),
                category: doc.category, created_at: doc.created_at.iso8601 }
            end
          }
        end

        # Masked cumulative Previously Reported baseline per target agency for
        # one employee, so the item editor previews exactly what saving with
        # "use accepted history" stores.
        def employee_baseline
          employee = Employee.find_by(id: params[:employee_id].to_i, company_id: current_company.id)
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          render json: { data: W2c::Serializer.employee_baseline(@batch, employee) }
        end

        def suggestions
          employee = Employee.find_by(id: params[:employee_id].to_i, company_id: current_company.id)
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          render json: { data: W2c::CorrectValueSuggester.new(company: current_company, tax_year: @batch.tax_year).suggest(employee: employee) }
        end

        def upsert_item
          service.upsert_item!(batch: @batch, attributes: item_params)
          render_detail(@batch.reload)
        end

        def destroy_item
          service.destroy_item!(batch: @batch, item_id: params[:item_id], lock_version: params[:lock_version])
          render_detail(@batch.reload)
        end

        def update_furnishing
          service.update_furnishing!(batch: @batch, item_id: params[:item_id], attributes: params.permit(:furnishing_method, :furnished_on))
          render_detail(@batch.reload)
        end

        def add_baseline_adjustment
          attrs = params.permit(:agency, :employee_id, :source, :reason, :proof_reference, :verified_on, :effective_on, :lock_version).to_h
          attrs[:values] = params[:values].respond_to?(:to_unsafe_h) ? params[:values].to_unsafe_h : {}
          render_detail(service.add_baseline_adjustment!(batch: @batch, attributes: attrs))
        end

        def verify_baseline
          render_detail(service.verify_baseline!(batch: @batch, lock_version: params[:lock_version]))
        end

        def review
          render_detail(service.review!(batch: @batch, lock_version: params[:lock_version]))
        end

        def attest_shared_baseline
          attrs = params.permit(:ssa_baseline_verified, :drt_baseline_verified, :verified_on, :reference_or_note, :lock_version)
          render_detail(service.attest_shared_baseline!(batch: @batch, attributes: attrs))
        end

        def confirm_ssa_complete
          render_detail(service.confirm_ssa_complete!(batch: @batch, attributes: params.permit(:verified_on, :reference_or_note, :lock_version)))
        end

        def record_form_8508_waiver
          attrs = params.permit(:reference, :approved_on, :notes, :select_paper_ssa, :clear, :lock_version)
          render_detail(service.record_form_8508_waiver!(batch: @batch, attributes: attrs))
        end

        def attest_manual_ssa_review
          attrs = params.permit(:reviewed_on, :exception_proof_reference, :notes, :lock_version)
          render_detail(service.attest_manual_ssa_review!(batch: @batch, attributes: attrs))
        end

        def efw2c_download
          company = Company.find(current_company.id)
          company.with_lock do
            revalidate_current_company_write_access!(company: company, capability: :manage_client_administration)
            return render json: { error: W2c::BatchService::PRACTICE_COPY_MESSAGE, code: "practice_copy" }, status: :forbidden if company.practice_copy?
            return render json: { error: Company::DEMO_UNAVAILABLE_MESSAGE }, status: :unprocessable_entity if company.demo? && !LocalDeployment.local?

            batch = W2cCorrectionBatch.includes(:company, :items, :ssa_original_filing_record).find_by(id: @batch.id, company_id: company.id)
            return render json: { error: "W-2c batch not found" }, status: :not_found unless batch
            unless batch.targets?("ssa")
              return render json: { error: "This W-2c batch does not target SSA" }, status: :unprocessable_entity
            end
            unless batch.status.in?(%w[ready_to_file filed]) && batch.inputs_fingerprint.present? && batch.baseline_verified_at.present?
              return render json: { error: "Mark the W-2c batch ready to file before downloading the SSA EFW2C file" }, status: :unprocessable_entity
            end
            unless batch.ssa_original_complete_verified?
              return render json: { error: "Confirm SSA Complete for the original filing before downloading the SSA EFW2C file" }, status: :unprocessable_entity
            end

            eligibility = W2c::ChannelEligibility.evaluate(batch)
            unless eligibility.effective_channel == "efw2c_upload" && eligibility.channel_allowed?("efw2c_upload") && eligibility.eligible?
              msg = eligibility.blocked_channels["efw2c_upload"] || eligibility.blockers.first || "EFW2C upload is not permitted for this batch"
              return render json: { error: msg }, status: :unprocessable_entity
            end

            current_fp = batch.compute_inputs_fingerprint
            unless current_fp == batch.inputs_fingerprint
              return render json: { error: "This batch's inputs changed after it was marked ready. Review and mark it ready again before downloading EFW2C." }, status: :conflict
            end

            submitter = FilingSubmitter.find_by(organization_id: company.organization_id)
            generator = Efw2cW2GuGenerator.new(batch: batch, submitter: submitter)
            content = generator.generate
            digest = Digest::SHA256.hexdigest(content)

            AuditLog.record!(
              user: current_user,
              company_id: batch.company_id,
              organization_id: company.organization_id,
              action: W2cCorrectionBatch::EFW2C_DOWNLOAD_AUDIT_ACTION,
              record_type: "w2c_correction_batches",
              record_id: batch.id,
              subject_name: batch.display_name,
              event_category: "document_access",
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              metadata: {
                batch_id: batch.id,
                w2c_correction_batch_id: batch.id,
                tax_year: batch.tax_year,
                sequence_number: batch.sequence_number,
                file_digest: digest,
                batch_fingerprint: batch.inputs_fingerprint,
                rcw_count: generator.rcw_count,
                rco_count: generator.rco_count
              }
            )
            skip_default_audit_log!
            response.set_header("Cache-Control", "private, no-store")
            response.set_header("X-Content-Type-Options", "nosniff")
            send_data content,
              filename: W2c::Fields.redact_ssn_text(generator.filename),
              type: "text/plain; charset=US-ASCII",
              disposition: "attachment"
          end
        end

        def mark_ready
          render_detail(service.mark_ready!(batch: @batch, lock_version: params[:lock_version]))
        end

        def void
          render_detail(service.void!(batch: @batch, lock_version: params[:lock_version], reason: params[:reason]))
        end

        def update_drt_sibling_tracking
          attrs = params.permit(:channel, :status, :reference, :submitted_on, :notes, :lock_version)
          render_detail(service.update_drt_sibling_tracking!(batch: @batch, attributes: attrs))
        end

        def attach_external_evidence
          if params[:file].present?
            _batch, document = service.upload_external_evidence!(batch: @batch, agency: params[:agency], file: params[:file],
              lock_version: params[:lock_version], title: params[:title])
            GenerateClientDocumentPreviewJob.perform_later(document.id) if document.preview_generation_required?
          elsif params[:client_document_id].present?
            service.link_external_evidence!(batch: @batch, agency: params[:agency], client_document_id: params[:client_document_id],
              lock_version: params[:lock_version])
          else
            return render json: { error: "Choose a file to upload or an existing document to link" }, status: :unprocessable_entity
          end
          render_detail(@batch.reload, status: :created)
        end

        def download_evidence
          document_id = params[:document_id].to_s
          allowed = document_id.match?(/\A[1-9]\d{0,18}\z/) && W2c::BatchService.evidence_document_ids(@batch).include?(document_id.to_i)
          document = allowed ? ClientDocument.find_by(id: document_id.to_i, company_id: @batch.company_id) : nil
          return render json: { error: "Document not found" }, status: :not_found unless document

          document.ensure_usable_for!(:download, staff_read: true)
          data = R2StorageService.new.download(document.file_key)
          return render json: { error: "File not found" }, status: :not_found unless data

          AuditLog.record!(
            user: current_user,
            company_id: @batch.company_id,
            organization_id: current_company.organization_id,
            action: "w2c_correction_batches#download_evidence",
            record_type: "client_documents",
            record_id: document.id,
            subject_name: W2c::Fields.redact_ssn_text(document.title),
            metadata: PortalActivity.document_metadata(document).merge(title: W2c::Fields.redact_ssn_text(document.title), w2c_correction_batch_id: @batch.id),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            event_category: "document_access"
          )
          skip_default_audit_log!
          response.set_header("X-Content-Type-Options", "nosniff")
          send_data data, filename: W2c::Fields.redact_ssn_text(document.download_filename), type: document.content_type, disposition: "attachment"
        end

        def summary_pdf
          generator = W2cSummaryPdfGenerator.new(batch: @batch)
          pdf_bytes = generator.generate
          AuditLog.record!(
            user: current_user,
            company_id: @batch.company_id,
            organization_id: current_company.organization_id,
            action: "w2c_correction_batches#summary_pdf",
            record_type: "w2c_correction_batches",
            record_id: @batch.id,
            subject_name: @batch.display_name,
            event_category: "document_access",
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            metadata: { status: @batch.status, draft: generator.draft?, demo: generator.demo?, item_count: @batch.items.size }
          )
          skip_default_audit_log!
          response.set_header("X-Content-Type-Options", "nosniff")
          send_data pdf_bytes, filename: generator.filename, type: "application/pdf", disposition: "attachment"
        end

        private

        def no_store
          response.headers["Cache-Control"] = "private, no-store"
          skip_default_audit_log! unless request.get? || request.head?
        end

        def require_company!
          render json: { error: "Select a client company" }, status: :unprocessable_entity unless current_company
        end

        def set_batch
          raw = params[:id].to_s
          @batch = W2cCorrectionBatch.includes(:company, :agency_notices).find_by(id: raw.to_i, company_id: current_company.id) if raw.match?(/\A[1-9]\d{0,18}\z/)
          render json: { error: "W-2c batch not found" }, status: :not_found unless @batch
        end

        def service
          W2c::BatchService.new(
            actor: current_user,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            expected_organization_id: current_company.organization_id,
            revalidate: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company, capability: write_capability) }
          )
        end

        # mark_ready needs client administration; every other write needs
        # filing review.
        def write_capability
          StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name) || :manage_filing_review
        end

        def access_meta
          switch_on = ModuleSwitch.on?(current_company, W2cCorrectionBatch::SWITCH_KEY)
          {
            switch_on: switch_on,
            practice_copy: current_company.practice_copy?,
            writable: write_allowed?(switch_on),
            batch_count: W2cCorrectionBatch.where(company_id: current_company.id).count,
            guam_today: PayrollBusinessClock.today.iso8601
          }
        end

        def write_allowed?(switch_on)
          switch_on && !current_company.practice_copy? && !current_company.legacy_demo? &&
            StaffRolePolicy.allowed?(current_user, :manage_filing_review, company: current_company)
        end

        def render_detail(batch, status: :ok)
          switch_on = ModuleSwitch.on?(current_company, W2cCorrectionBatch::SWITCH_KEY)
          render json: {
            data: W2c::Serializer.detail(batch, writable: write_allowed?(switch_on), switch_on: switch_on,
              can_mark_ready: StaffRolePolicy.allowed?(current_user, :manage_client_administration, company: current_company)),
            meta: access_meta
          }, status: status
        end

        def batch_params
          source = params[:w2c_correction_batch].is_a?(ActionController::Parameters) ? params[:w2c_correction_batch] : params
          permitted = source.permit(:tax_year, :reason_summary, :ssa_original_filing_record_id, :drt_original_filing_record_id,
            :ssa_submission_channel, :original_return_count, :lock_version, target_agencies: []).to_h
          %i[ssa_external_original_reference drt_external_original_reference].each do |key|
            next unless source.key?(key)

            value = source[key]
            permitted[key] = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value.presence
          end
          permitted
        end

        def item_params
          attrs = params.permit(:employee_id, :before_ssn, :after_ssn, :correction_reason, :use_employee_ssn_for_after,
            :clear_after_ssn, :use_cumulative_baseline, :expected_baseline_fingerprint, :lock_version).to_h
          %i[before_values after_values].each do |key|
            next unless params.key?(key)

            value = params[key]
            attrs[key] = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
          end
          attrs
        end
      end
    end
  end
end
