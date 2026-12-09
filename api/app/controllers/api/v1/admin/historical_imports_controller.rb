# frozen_string_literal: true

module Api
  module V1
    module Admin
      class HistoricalImportsController < BaseController
        DEFAULT_PER_PAGE = 50
        MAX_PER_PAGE = 200
        DEFAULT_DETAIL_RECORD_LIMIT = 2_000

        before_action :require_historical_payroll_enabled!
        before_action :set_batch, only: %i[
          show apply lock verify_source_files download_evidence_manifest download_source_file archive_unlinked_workers update_worker
          verify_cutover update_cutover_review approve_cutover download_cutover_evidence
          preview_client_bootstrap apply_client_bootstrap
          preview_ytd_bridge apply_ytd_bridge
        ]
        before_action only: %i[preview_client_bootstrap apply_client_bootstrap] do
          require_provider_capability!(:client_bootstrap)
        end
        before_action only: %i[preview_ytd_bridge apply_ytd_bridge] do
          require_provider_capability!(:ytd_bridge)
        end

        before_action :use_prior_provider_workflow

        def index
          page = [ params.fetch(:page, 1).to_i, 1 ].max
          per_page = params.fetch(:per_page, DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
          batches = filtered_batches(HistoricalImportBatch.where(company_id: current_company_id))
                    .includes(
                      :applied_by,
                      :locked_by,
                      :historical_import_source_files,
                      historical_client_bootstrap: :applied_by,
                      historical_ytd_bridge: :applied_by,
                      historical_import_cutover_review: %i[verified_by approved_by]
                    )
                    .recent_first
          total = batches.count
          archive = archive_summary
          page_batches = batches.offset((page - 1) * per_page).limit(per_page).to_a
          mapping_counts = worker_mapping_counts(page_batches)
          can_review_original_stubs = StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
          original_stub_upload_enabled = can_review_original_stubs && CompanyFeatures.for(current_company).employee_portal_feature?(:stubs)
          render json: {
            data: page_batches.map do |batch|
              batch_json(
                batch,
                mapping_counts: mapping_counts.fetch(batch.id, {}),
                include_client_bootstrap_details: false,
                include_ytd_bridge_details: false,
                include_tax_wage_reconciliation: false
              )
            end,
            meta: {
              current_page: page,
              per_page: per_page,
              total_count: total,
              total_pages: (total.to_f / per_page).ceil,
              archive: archive,
              original_stub_upload_enabled: original_stub_upload_enabled,
              quickbooks_check_warnings: can_review_original_stubs ? EmployeeDocuments::QuickbooksHistory.review_warnings(current_company_id) : [],
              import_providers: import_registry.contracts
            }
          }
        end

        def show
          page = [ params.fetch(:page, 1).to_i, 1 ].max
          per_page = params.fetch(:per_page, DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
          scope = filtered_paychecks(@batch.historical_paychecks)
          total = scope.count
          paychecks = scope.includes(:historical_worker, :employee, :historical_pay_period)
                           .reverse_chronological
                           .offset((page - 1) * per_page)
                           .limit(per_page)

          render json: {
            data: batch_json(@batch, include_source_files: true, include_cutover_evidence: true).merge(
              periods: @batch.historical_pay_periods.reverse_chronological
                             .limit(import_registry.find(@batch.source_system)&.max_periods || DEFAULT_DETAIL_RECORD_LIMIT)
                             .map { |period| period_json(period) },
              workers: @batch.historical_workers.includes(:employee).order(:normalized_name)
                             .limit(import_registry.find(@batch.source_system)&.max_workers || DEFAULT_DETAIL_RECORD_LIMIT)
                             .map { |worker| worker_json(worker) },
              paychecks: paychecks.map { |paycheck| paycheck_json(paycheck) }
            ),
            meta: {
              current_page: page,
              per_page: per_page,
              total_count: total,
              total_pages: (total.to_f / per_page).ceil
            }
          }
        end

        def preview
          files = Array(params[:files]).compact
          result = HistoricalPayrollImports::ImportService.new(
            company: current_company,
            files: files,
            actor: current_user,
            source_system: params[:source_system],
            registry: import_registry
          ).call
          unless result.success?
            render json: error_payload(result.error), status: :unprocessable_entity
            return
          end

          render json: { data: batch_json(result.batch, include_source_files: true, include_cutover_evidence: true), meta: { idempotent: result.idempotent } }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def apply
          batch = QuickbooksHistory::LifecycleService.new(batch: @batch, actor: current_user).apply!(
            acknowledgement: params[:acknowledgement]
          )
          render json: { data: batch_json(batch) }
        rescue ArgumentError => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def lock
          batch = QuickbooksHistory::LifecycleService.new(batch: @batch, actor: current_user).lock!
          render json: { data: batch_json(batch) }
        rescue ArgumentError => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def verify_source_files
          result = QuickbooksHistory::SourceFileVerificationService.new(batch: @batch, actor: current_user).call
          render json: {
            data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true),
            meta: { all_verified: result.all_verified }
          }
        rescue ClientDocumentScanner::Blocked => e
          render json: error_payload(e), status: :unprocessable_entity
        rescue R2StorageService::ConfigurationError => e
          Rails.logger.error("Historical source verification configuration failed: #{e.message}")
          render json: { error: "Historical source storage is unavailable", details: {} }, status: :service_unavailable
        end

        def download_source_file
          source_file = @batch.historical_import_source_files.find(params[:source_file_id])
          source_file.ensure_upload_usable!(:download)
          bytes = QuickbooksHistory::SourceFileVerificationService.new(
            batch: @batch,
            actor: current_user,
            audit: false
          ).verified_bytes!(source_file)
          AuditLog.record!(
            user: current_user,
            organization_id: @batch.company.organization_id,
            company_id: @batch.company_id,
            action: "historical_imports#download_source_file",
            record_type: "historical_import_source_files",
            record_id: source_file.id,
            subject_name: source_file.original_filename,
            metadata: { historical_import_batch_id: @batch.id, sha256: source_file.sha256 }
          )
          send_data bytes,
                    filename: source_file.original_filename,
                    type: source_file.content_type,
                    disposition: "attachment"
        rescue ClientDocumentScanner::Blocked => e
          render json: error_payload(e), status: :unprocessable_entity
        rescue R2StorageService::ConfigurationError, R2StorageService::DownloadError => e
          Rails.logger.error("Historical source download failed for batch #{@batch.id}: #{e.class}: #{e.message}")
          render json: {
            error: "That source file is unavailable or failed integrity verification",
            details: {}
          }, status: :unprocessable_entity
        end

        def download_evidence_manifest
          manifest = QuickbooksHistory::EvidenceCoverageManifest.new(batch: @batch)
          AuditLog.record!(
            user: current_user,
            organization_id: @batch.company.organization_id,
            company_id: @batch.company_id,
            action: "historical_imports#download_evidence_manifest",
            record_type: "historical_import_batches",
            record_id: @batch.id,
            subject_name: @batch.source_label,
            metadata: { bundle_digest: @batch.bundle_digest, manifest_version: QuickbooksHistory::EvidenceCoverageManifest::VERSION }
          )
          send_data manifest.to_csv,
                    filename: manifest.filename,
                    type: "text/csv; charset=utf-8",
                    disposition: "attachment"
        end

        def archive_unlinked_workers
          result = QuickbooksHistory::BulkArchiveOnlyService.new(batch: @batch, actor: current_user).call
          unless result.success?
            render json: error_payload(result.error), status: :unprocessable_entity
            return
          end

          render json: {
            data: batch_json(@batch.reload),
            meta: { reviewed_count: result.reviewed_count }
          }
        end

        def preview_client_bootstrap
          bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(
            batch: @batch,
            actor: current_user
          ).call
          render json: { data: client_bootstrap_json(bootstrap, include_details: true) }
        rescue QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized => e
          render json: error_payload(e), status: :forbidden
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def apply_client_bootstrap
          bootstrap = @batch.historical_client_bootstrap || raise(ArgumentError, "Build and review the current-payroll preview first")
          result = QuickbooksHistory::ClientBootstrapEnqueueService.new(
            bootstrap: bootstrap,
            actor: current_user,
            acknowledgement: params[:acknowledgement]
          ).call
          render json: {
            data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true),
            meta: { enqueued: result.enqueued }
          }, status: result.bootstrap.pending? ? :accepted : :ok
        rescue QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized => e
          render json: error_payload(e), status: :forbidden
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def preview_ytd_bridge
          bridge = QuickbooksHistory::YtdBridgePreviewService.new(batch: @batch, actor: current_user).call
          render json: { data: ytd_bridge_json(bridge, include_details: true) }
        rescue QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized => e
          render json: error_payload(e), status: :forbidden
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def apply_ytd_bridge
          bridge = @batch.historical_ytd_bridge || raise(ArgumentError, "Build and review the historical YTD preview first")
          QuickbooksHistory::YtdBridgeApplyService.new(
            bridge: bridge,
            actor: current_user,
            acknowledgement: params[:acknowledgement]
          ).call
          render json: { data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true) }
        rescue QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized => e
          render json: error_payload(e), status: :forbidden
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def update_worker
          worker = @batch.historical_workers.find(params[:worker_id])
          archive_only = ActiveModel::Type::Boolean.new.cast(params[:archive_only])
          if params[:employee_id].present?
            employee = Employee.find_by(id: params[:employee_id], company_id: current_company_id)
            raise ArgumentError, "The selected live employee could not be found for this client" unless employee
          end
          QuickbooksHistory::MappingService.new(
            worker: worker,
            employee: employee,
            actor: current_user,
            archive_only: archive_only
          ).call
          render json: { data: worker_json(worker.reload) }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def verify_cutover
          result = QuickbooksHistory::CutoverVerificationEnqueueService.new(batch: @batch, actor: current_user).call
          render json: {
            data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true),
            meta: { enqueued: result.enqueued, status: result.review.status }
          }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def update_cutover_review
          review = @batch.historical_import_cutover_review || raise(ArgumentError, "Run cutover verification first")
          QuickbooksHistory::CutoverReviewService.new(review: review, actor: current_user).save!(
            exception_dispositions: cutover_exception_dispositions(review),
            attestations: cutover_attestations,
            approval_notes: params[:approval_notes]
          )
          render json: { data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true) }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def approve_cutover
          review = @batch.historical_import_cutover_review || raise(ArgumentError, "Run cutover verification first")
          QuickbooksHistory::CutoverReviewService.new(review: review, actor: current_user).approve!(
            acknowledgement: params[:acknowledgement]
          )
          render json: { data: batch_json(@batch.reload, include_source_files: true, include_cutover_evidence: true) }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def download_cutover_evidence
          review = @batch.historical_import_cutover_review || raise(ArgumentError, "Run cutover verification first")
          unless review.approved? || StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
            render json: { error: "Approved cutover evidence or manager/admin access required", details: {} }, status: :forbidden
            return
          end

          exporter = QuickbooksHistory::CutoverEvidenceExporter.new(review: review)
          bytes = exporter.generate
          AuditLog.record!(
            user: current_user,
            organization_id: @batch.company.organization_id,
            company_id: @batch.company_id,
            action: "historical_imports#download_cutover_evidence",
            record_type: "historical_import_cutover_reviews",
            record_id: review.id,
            subject_name: @batch.source_label,
            metadata: { historical_import_batch_id: @batch.id, evidence_digest: review.evidence_digest }
          )
          send_data bytes,
                    filename: exporter.filename,
                    type: SpreadsheetReportExporter::CONTENT_TYPE,
                    disposition: "attachment"
        rescue ArgumentError => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        private

        def use_prior_provider_workflow
          return unless @batch&.source_system == "prior_provider" && request.request_method != "GET"

          render json: { error: "Use Client Management → Prior-provider history for this archive" }, status: :unprocessable_entity
        end

        def cutover_exception_dispositions(review)
          allowed_keys = Array(review.evidence.to_h["exceptions"]).pluck("key")
          permitted_object(:exception_dispositions).permit(*allowed_keys).to_h
        end

        def cutover_attestations
          permitted_object(:attestations).permit(*HistoricalImportCutoverReview::ATTESTATIONS.keys).to_h
        end

        def permitted_object(key)
          value = params[key]
          return value if value.is_a?(ActionController::Parameters)
          raise ArgumentError, "#{key} must be an object" unless value.nil?

          ActionController::Parameters.new
        end

        def require_historical_payroll_enabled!
          return if current_company&.historical_payroll_enabled?

          render json: {
            error: "Historical payroll is not enabled for this client",
            details: {}
          }, status: :forbidden
        end

        def set_batch
          @batch = HistoricalImportBatch.where(company_id: current_company_id)
                                        .includes(
                                          historical_client_bootstrap: :applied_by,
                                          historical_ytd_bridge: :applied_by,
                                          historical_import_cutover_review: %i[verified_by approved_by]
                                        )
                                        .find(params[:id])
        end

        def filtered_paychecks(scope)
          scope = scope.where(historical_pay_period_id: params[:period_id]) if params[:period_id].present?
          scope = scope.where(pay_date: Date.new(params[:year].to_i, 1, 1)..Date.new(params[:year].to_i, 12, 31)) if params[:year].present?
          if params[:search].present?
            query = "%#{HistoricalPaycheck.sanitize_sql_like(params[:search].to_s.strip)}%"
            scope = scope.where("source_employee_name ILIKE ? OR check_number ILIKE ?", query, query)
          end
          scope
        rescue Date::Error
          scope.none
        end

        def filtered_batches(scope)
          if params[:search].present?
            query = "%#{HistoricalImportBatch.sanitize_sql_like(params[:search].to_s.strip)}%"
            scope = scope.where("historical_import_batches.source_label ILIKE ? OR historical_import_batches.bundle_digest ILIKE ?", query, query)
          end
          scope = scope.where(status: params[:status]) if params[:status].present?
          # Filter before counting and paging so totals and pages match the list.
          scope = scope.where.not(source_system: params[:exclude_source_system].to_s) if params[:exclude_source_system].present?
          if params[:department_id].present?
            scope = scope.joins(historical_workers: :employee)
                         .where(employees: { department_id: params[:department_id] })
                         .distinct
          end
          scope
        end

        def error_payload(error)
          details = error.respond_to?(:record) ? error.record.errors.to_hash : {}
          { error: error.message, details: details }
        end

        def import_registry
          @import_registry ||= HistoricalPayrollImports::Registry.default
        end

        def require_provider_capability!(capability)
          adapter = import_registry.fetch!(@batch.source_system)
          return if adapter.capabilities.fetch(capability)

          render json: {
            error: "#{adapter.label} does not support #{capability.to_s.humanize.downcase}",
            details: {}
          }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: error_payload(e), status: :unprocessable_entity
        end

        def archive_summary
          visible_batches = HistoricalImportBatch.where(company_id: current_company_id).visible_history
          paychecks = HistoricalPaycheck.where(historical_import_batch_id: visible_batches.select(:id))
          {
            applied_batch_count: visible_batches.count,
            paycheck_count: paychecks.count,
            worker_count: HistoricalWorker.where(historical_import_batch_id: visible_batches.select(:id)).distinct.count(:normalized_name),
            first_pay_date: paychecks.minimum(:pay_date),
            last_pay_date: paychecks.maximum(:pay_date),
            gross_pay: paychecks.sum(:gross_pay).to_s,
            net_pay: paychecks.sum(:net_pay).to_s
          }
        end

        def batch_json(
          batch,
          mapping_counts: nil,
          include_source_files: false,
          include_cutover_evidence: false,
          include_client_bootstrap_details: true,
          include_ytd_bridge_details: true,
          include_tax_wage_reconciliation: true
        )
          mapping_counts ||= batch.historical_workers.group(:mapping_status).count
          source_files = if batch.association(:historical_import_source_files).loaded?
            batch.historical_import_source_files.target.sort_by { |file| [ file.position, file.id ] }
          else
            batch.historical_import_source_files.in_manifest_order.to_a
          end
          payload = {
            id: batch.id,
            company_id: batch.company_id,
            source_system: batch.source_system,
            source_label: batch.source_label,
            bundle_digest: batch.bundle_digest,
            importer_version: batch.importer_version,
            status: batch.status,
            source_file_manifest: batch.source_file_manifest,
            preview_summary: batch.preview_summary,
            reconciliation_summary: batch.reconciliation_summary,
            warnings: batch.warnings,
            errors: batch.validation_errors,
            source_retention_summary: {
              expected_file_count: Array(batch.source_file_manifest).size,
              retained_file_count: source_files.size,
              verified_file_count: source_files.count(&:verified?),
              failed_file_count: source_files.count { |file| !file.verified? },
              ready: batch.source_files_complete_and_verified?,
              last_verified_at: source_files.filter_map(&:verified_at).max
            },
            worker_review_summary: {
              total: mapping_counts.values.sum,
              needs_review: mapping_counts.fetch("needs_review", 0),
              linked: mapping_counts.fetch("exact_match", 0) + mapping_counts.fetch("manual_match", 0),
              archive_only: mapping_counts.fetch("archive_only", 0)
            },
            applied_at: batch.applied_at,
            applied_by_name: batch.applied_by&.name,
            locked_at: batch.locked_at,
            locked_by_name: batch.locked_by&.name,
            cutover_review: cutover_review_json(
              batch.historical_import_cutover_review,
              include_evidence: include_cutover_evidence
            ),
            client_bootstrap: client_bootstrap_json(
              batch.historical_client_bootstrap,
              include_details: include_client_bootstrap_details
            ),
            ytd_bridge: ytd_bridge_json(
              batch.historical_ytd_bridge,
              include_details: include_ytd_bridge_details
            ),
            created_at: batch.created_at
          }
          payload[:tax_wage_reconciliation] = batch.tax_wage_reconciliation if include_tax_wage_reconciliation
          if include_source_files
            payload[:source_files] = source_files.map { |source_file| source_file_json(source_file) }
            payload[:evidence_manifest] = QuickbooksHistory::EvidenceCoverageManifest.new(batch: batch).call
          end
          payload
        end

        def cutover_review_json(review, include_evidence: false)
          return nil unless review

          payload = {
            id: review.id,
            status: review.status,
            evidence_digest: review.evidence_digest,
            verified_at: review.verified_at,
            verified_by_name: review.verified_by&.name,
            verification_started_at: review.verification_started_at,
            verification_error: review.verification_error,
            exception_dispositions: review.exception_dispositions,
            attestations: review.attestations,
            attestation_labels: HistoricalImportCutoverReview::ATTESTATIONS,
            approval_notes: review.approval_notes,
            ready_for_approval: review.ready_for_approval?,
            approved_at: review.approved_at,
            approved_by_name: review.approved_by&.name,
            approval_acknowledgement: HistoricalImportCutoverReview::APPROVAL_ACKNOWLEDGEMENT,
            updated_at: review.updated_at
          }
          payload[:evidence] = review.evidence if include_evidence
          payload
        end

        def source_file_json(source_file)
          {
            id: source_file.id,
            original_filename: source_file.original_filename,
            content_type: source_file.content_type,
            byte_size: source_file.byte_size,
            sha256: source_file.sha256,
            report_type: source_file.report_type,
            position: source_file.position,
            verification_status: source_file.verification_status,
            verified_at: source_file.verified_at,
            verification_error: source_file.verification_error
          }
        end

        def client_bootstrap_json(bootstrap, include_details:)
          return nil unless bootstrap

          payload = {
            id: bootstrap.id,
            status: bootstrap.status,
            plan_digest: bootstrap.plan_digest,
            preview_summary: bootstrap.preview_summary,
            ready_to_apply: bootstrap.ready_to_apply?,
            apply_started_at: bootstrap.apply_started_at,
            apply_error: bootstrap.apply_error,
            applied_at: bootstrap.applied_at,
            applied_by_name: bootstrap.applied_by&.name,
            acknowledgement: QuickbooksHistory::ClientBootstrapApplyService::ACKNOWLEDGEMENT,
            created_at: bootstrap.created_at,
            updated_at: bootstrap.updated_at
          }
          if include_details
            payload.merge!(
              warnings: bootstrap.warnings,
              errors: bootstrap.validation_errors,
              review_items: bootstrap.review_items
            )
          end
          payload
        end

        def ytd_bridge_json(bridge, include_details:)
          return nil unless bridge

          payload = {
            id: bridge.id,
            revision: bridge.revision,
            supersedes_historical_ytd_bridge_id: bridge.supersedes_historical_ytd_bridge_id,
            status: bridge.status,
            plan_digest: bridge.plan_digest,
            preview_summary: bridge.preview_summary,
            reconciliation_summary: bridge.reconciliation_summary,
            ready_to_apply: bridge.ready_to_apply?,
            applied_at: bridge.applied_at,
            applied_by_name: bridge.applied_by&.name,
            acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT,
            created_at: bridge.created_at,
            updated_at: bridge.updated_at
          }
          payload.merge!(warnings: bridge.warnings, errors: bridge.validation_errors) if include_details
          payload
        end

        def worker_mapping_counts(batches)
          counts = HistoricalWorker.where(historical_import_batch_id: batches.map(&:id))
                                   .group(:historical_import_batch_id, :mapping_status)
                                   .count
          counts.each_with_object(Hash.new { |hash, key| hash[key] = {} }) do |((batch_id, status), count), grouped|
            grouped[batch_id][status] = count
          end
        end

        def period_json(period)
          {
            id: period.id,
            period_type: period.period_type,
            start_date: period.start_date,
            end_date: period.end_date,
            pay_date: period.pay_date,
            source_label: period.source_label,
            paycheck_count: period.paycheck_count,
            totals: period.totals
          }
        end

        def worker_json(worker)
          {
            id: worker.id,
            source_name: worker.source_name,
            source_status: worker.source_status,
            hire_date: worker.hire_date,
            employee_id: worker.employee_id,
            employee_name: worker.employee&.full_name,
            mapping_status: worker.mapping_status,
            match_method: worker.match_method,
            match_confidence: worker.match_confidence&.to_f
          }
        end

        def paycheck_json(paycheck)
          {
            id: paycheck.id,
            historical_pay_period_id: paycheck.historical_pay_period_id,
            historical_worker_id: paycheck.historical_worker_id,
            employee_id: paycheck.employee_id,
            employee_name: paycheck.employee&.full_name,
            source_employee_name: paycheck.source_employee_name,
            pay_date: paycheck.pay_date,
            period_start: paycheck.period_start,
            period_end: paycheck.period_end,
            period_type: paycheck.historical_pay_period.period_type,
            payment_method: paycheck.payment_method,
            check_number: paycheck.check_number,
            source_status: paycheck.source_status,
            reconciliation_status: paycheck.reconciliation_status,
            hours_total: paycheck.hours_total.to_s,
            gross_pay: paycheck.gross_pay.to_s,
            adjusted_gross: paycheck.adjusted_gross.to_s,
            pretax_deductions: paycheck.pretax_deductions.to_s,
            employee_taxes: paycheck.employee_taxes.to_s,
            federal_income_tax: paycheck.federal_income_tax.to_s,
            social_security_tax: paycheck.social_security_tax.to_s,
            medicare_tax: paycheck.medicare_tax.to_s,
            after_tax_deductions: paycheck.after_tax_deductions.to_s,
            net_pay: paycheck.net_pay.to_s,
            employer_taxes: paycheck.employer_taxes.to_s,
            employer_contributions: paycheck.employer_contributions.to_s,
            total_payroll_cost: paycheck.total_payroll_cost.to_s,
            hours_breakdown: paycheck.hours_breakdown,
            earnings_breakdown: paycheck.earnings_breakdown,
            pretax_deduction_breakdown: paycheck.pretax_deduction_breakdown,
            after_tax_deduction_breakdown: paycheck.after_tax_deduction_breakdown,
            employee_tax_breakdown: paycheck.employee_tax_breakdown,
            employer_tax_breakdown: paycheck.employer_tax_breakdown,
            employer_contribution_breakdown: paycheck.employer_contribution_breakdown
          }
        end
      end
    end
  end
end
