# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff-only Guam-adjusted Form 941-X corrections for the selected
      # company. Writes need payroll.filing_corrections_and_notices; recorded
      # corrections stay readable (and IRS outcomes recordable) after switch-off.
      class Form941xCorrectionsController < BaseController
        include PdfGenerationFailureHandling

        # Rails would derive "form941x_corrections"; keep policy and audit keys
        # on the routed name.
        def self.controller_path
          "api/v1/admin/form_941x_corrections"
        end

        # Raw JSON keys whose numeric amounts are checked before Ruby rounds
        # them to Float.
        RAW_MONEY_KEYS = %w[
          line_values verified_applied_deltas lookback_eligible_payment_total
          statute_extension_recoverable_cap amended_schedule_b
        ].freeze
        RAW_COLUMN_LABELS = {
          "corrected" => "Column 1",
          "previously_reported" => "Column 2",
          "employee_share_wage_delta" => "employee share",
          "employer_share_wage_delta" => "employer share"
        }.freeze

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switch_off" }, status: :forbidden
        end

        rescue_from ModuleSwitch::OrganizationChanged do
          render json: { error: "This client workspace is unavailable or your access has changed. Your changes were not saved.",
                         code: "company_context_unavailable" }, status: :forbidden
        end

        rescue_from ActiveRecord::StaleObjectError do
          render json: { error: "This Form 941-X was updated by someone else. Reload it and try again.", code: "stale_object" },
            status: :conflict
        end

        rescue_from Form941x::CorrectionService::Conflict do |error|
          render json: { error: error.message, code: "quarter_hold" }, status: :conflict
        end

        # Declared after its Conflict superclass: later handlers match first.
        rescue_from Form941x::CorrectionService::StaleBaseline do |error|
          render json: { error: error.message, code: "stale_baseline" }, status: :conflict
        end

        rescue_from Form941x::CorrectionService::NotFound do |error|
          render json: { error: error.message }, status: :not_found
        end

        rescue_from Form941x::CorrectionService::ValidationError, ClientDocumentScanner::Blocked,
          ClientDocument::RetainedEvidenceError, R2StorageService::UploadError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        before_action :require_eligible_company!
        before_action :reject_imprecise_json_amounts!, only: %i[
          preview create update record_disposition create_paired_group split_into_paired_group
        ]
        before_action :set_correction, only: %i[
          show update verify_baseline review mark_ready reopen_after_rejection void record_disposition
          split_into_paired_group external_original_evidence statute_extension_evidence download_document worksheet_pdf
        ]

        def index
          corrections = Form941xCorrection.where(company_id: current_company.id)
            .includes(:prepared_by, :agency_notices)
            .ordered
            .to_a
          render json: {
            data: corrections.map { |correction| Form941x::Serializer.summary(correction) },
            meta: meta_payload
          }
        end

        def show
          render json: { data: detail(@correction), meta: meta_payload }
        end

        # With correction_id, previews an edit of that correction under the
        # same Column 2 rules as saving it.
        def preview
          payload = service.preview(company: current_company, attributes: correction_params(include_identity: true),
            correction_id: params[:correction_id])
          result = payload.fetch(:result)
          statute = payload.fetch(:statute)
          schedule_b = payload.fetch(:schedule_b)
          certifications = payload.fetch(:certifications)
          baseline = payload.fetch(:baseline)
          render json: {
            data: {
              line_values: result.line_values,
              total_tax_correction: Form941x::Calculator.format_money(result.total_tax_correction),
              errors: (result.errors + payload.fetch(:adjustment_bar_errors) + schedule_b.errors + certifications.errors).uniq,
              readiness_blockers: (result.readiness_blockers + statute.blocking_reasons +
                schedule_b.readiness_blockers + certifications.readiness_blockers).uniq,
              warnings: (result.warnings + statute.warnings + schedule_b.warnings + certifications.warnings).uniq,
              cpa_review_reasons: Form941x::CorrectionService.cpa_review_reasons(result, statute, schedule_b),
              statute_evaluation: statute.payload,
              schedule_b_evaluation: schedule_b.payload,
              cawr_comparison: certifications.cawr_comparison,
              includes_employee_share: certifications.includes_employee_share,
              within_protective_claim_window: certifications.within_protective_claim_window,
              mixed_errors_detected: result.mixed_errors_detected == true,
              paired_claim_credit_prohibited: statute.paired_claim_credit_prohibited == true,
              paired_claim_credit_notice: statute.paired_claim_credit_notice,
              process_bars: payload.fetch(:process_bars),
              baseline_previously_reported: baseline.previously_reported,
              baseline_fingerprint: baseline.fingerprint,
              baseline_verified: payload.fetch(:baseline_verified)
            }
          }
        end

        # Live payroll suggests Column 1 ("Corrected") only. Column 2 always
        # comes from the verified IRS baseline, never from live payroll.
        def suggest_corrected
          suggestion = service.suggest_corrected(company: current_company, tax_year: params[:tax_year].to_i,
            quarter: params[:quarter].to_i)
          render json: {
            data: {
              column: "corrected",
              corrected: suggestion,
              note: "Suggested from committed payroll for Column 1 (Corrected) only. Column 2 stays the verified IRS baseline."
            }
          }
        end

        def create
          correction = service.create!(company: current_company, attributes: correction_params(include_identity: true)) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }, status: :created
        end

        def create_paired_group
          group = paired_group_service.create_paired_group!(
            company: current_company,
            attributes: paired_group_params(include_identity: true)
          ) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: {
            data: {
              correction_group_id: group.fetch(:correction_group_id),
              adjustment: detail(group.fetch(:adjustment).reload),
              claim: detail(group.fetch(:claim).reload)
            }
          }, status: :created
        end

        def split_into_paired_group
          group = paired_group_service.split_into_paired_group!(
            correction: @correction,
            lock_version: params[:lock_version],
            attributes: paired_group_params(include_identity: false)
          ) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: {
            data: {
              correction_group_id: group.fetch(:correction_group_id),
              adjustment: detail(group.fetch(:adjustment).reload),
              claim: detail(group.fetch(:claim).reload)
            }
          }
        end

        def update
          attributes = correction_params(include_identity: false).merge(lock_version: params[:lock_version])
          correction = service.update!(correction: @correction, attributes: attributes) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }
        end

        def verify_baseline
          correction = service.verify_baseline!(correction: @correction, lock_version: params[:lock_version],
            expected_baseline_fingerprint: params[:expected_baseline_fingerprint]) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }
        end

        def review
          transition(:review!)
        end

        def mark_ready
          transition(:mark_ready!)
        end

        def reopen_after_rejection
          transition(:reopen_after_rejection!)
        end

        def void
          correction = service.void!(correction: @correction, lock_version: params[:lock_version], reason: params[:reason]) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }
        end

        # Outcome proof arrives nested in irs_disposition_metadata (reference,
        # note, notice_date); top-level reference, note, and disposition_date
        # stay accepted for older clients.
        def record_disposition
          proof = disposition_proof_params
          correction = service.record_disposition!(
            correction: @correction,
            lock_version: params[:lock_version],
            disposition: params[:irs_disposition],
            verified_applied_deltas: params[:verified_applied_deltas],
            reference: proof.fetch(:reference),
            note: proof.fetch(:note),
            disposition_date: proof.fetch(:notice_date),
            unfiled_confirmation: params[:unfiled_confirmation]
          ) { |locked| revalidate_current_company_write_access!(company: locked) }
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }
        end

        def external_original_evidence
          attach_evidence("external_original")
        end

        def statute_extension_evidence
          attach_evidence("statute_extension")
        end

        def download_document
          response.set_header("Cache-Control", "private, no-store")
          response.set_header("X-Content-Type-Options", "nosniff")
          document = Form941x::CorrectionService.downloadable_document_for(correction: @correction, document_id: params[:document_id])
          return render json: { error: "Document not found" }, status: :not_found unless document

          document.ensure_usable_for!(:download, staff_read: true)
          data = R2StorageService.new.download(document.file_key)
          return render json: { error: "File not found" }, status: :not_found unless data

          AuditLog.record!(
            user: current_user,
            company_id: current_company.id,
            organization_id: current_company.organization_id,
            action: "form_941x_corrections#download_document",
            record_type: "client_documents",
            record_id: document.id,
            subject_name: document.title,
            metadata: PortalActivity.document_metadata(document).merge(form_941x_correction_id: @correction.id),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            event_category: "document_access"
          )
          skip_default_audit_log!
          send_data data, filename: W2c::Fields.redact_ssn_text(document.download_filename), type: document.content_type, disposition: "attachment"
        end

        def worksheet_pdf
          response.set_header("Cache-Control", "private, no-store")
          response.set_header("X-Content-Type-Options", "nosniff")
          generator = Form941xWorksheetPdfGenerator.new(correction: @correction)
          pdf_bytes = generator.generate

          AuditLog.record!(
            user: current_user,
            company_id: current_company.id,
            organization_id: current_company.organization_id,
            action: "form_941x_corrections#worksheet_pdf",
            record_type: "form_941x_corrections",
            record_id: @correction.id,
            subject_name: @correction.label,
            metadata: {
              status: @correction.status,
              schedule_b_mode: @correction.schedule_b_mode,
              draft: generator.draft?,
              demo: generator.demo?
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            event_category: "document_access"
          )
          skip_default_audit_log!
          send_data pdf_bytes, filename: generator.filename, type: "application/pdf", disposition: "attachment"
        end

        private

        # JSON numbers reach params as Float, which silently rounds
        # 999999999999.99001 to 999999999999.99. Re-read the raw body with
        # BigDecimal so amounts with more than two decimals or beyond
        # decimal(14,2) are refused instead of rounded. The top-level
        # reference stays masked in logs by Form941xDispositionLogPrivacy.
        def reject_imprecise_json_amounts!
          return unless request.content_type.to_s.include?("json") && request.raw_post.present?

          parsed = begin
            JSON.parse(request.raw_post, decimal_class: BigDecimal)
          rescue JSON::ParserError
            return
          end
          bad = imprecise_amount_paths(parsed)
          return if bad.empty?

          raise Form941x::CorrectionService::ValidationError,
            bad.uniq.first(5).map { |label| "#{label} #{Form941x::Calculator::MONEY_FORMAT_MESSAGE}." }.join(" ")
        end

        def imprecise_amount_paths(node, path = [], money_key = nil)
          case node
          when Hash
            node.flat_map do |key, value|
              imprecise_amount_paths(value, path + [ key ], money_key || (RAW_MONEY_KEYS.include?(key) ? key : nil))
            end
          when Array
            node.each_with_index.flat_map { |value, index| imprecise_amount_paths(value, path + [ index ], money_key) }
          when Integer, BigDecimal, Float
            precise = node.finite? && node == node.round(2) && node.abs <= Form941x::Calculator::MAX_MONEY
            money_key && !precise ? [ raw_amount_label(path, money_key) ] : []
          else
            []
          end
        end

        def raw_amount_label(path, money_key)
          return "Amended Schedule B" if money_key == "amended_schedule_b"

          line_key, column = path.drop(path.index(money_key) + 1).map(&:to_s)
          number = Form941x::Calculator::LINE_DEFINITIONS.dig(line_key, :number)
          statute_label = Form941x::CorrectionService::STATUTE_MONEY_LABELS[money_key.to_sym]
          return statute_label if statute_label
          return "Verified deltas" if money_key == "verified_applied_deltas" && number.nil?
          return "Verified delta for Line #{number}" if money_key == "verified_applied_deltas"
          return "Line values" unless number

          "Line #{number}: #{RAW_COLUMN_LABELS.fetch(column, column.to_s.humanize(capitalize: false))}"
        end

        def disposition_proof_params
          nested = params[:irs_disposition_metadata]
          if nested.nil?
            return { reference: params[:reference], note: params[:note], notice_date: params[:disposition_date] }
          end
          raise Form941x::CorrectionService::ValidationError, "irs_disposition_metadata must be an object." unless nested.is_a?(ActionController::Parameters)

          { reference: nested[:reference], note: nested[:note], notice_date: nested[:notice_date] }
        end

        def require_eligible_company!
          response.headers["Cache-Control"] = "private, no-store"
          return render json: { error: "Select a client company" }, status: :unprocessable_entity unless current_company
          return unless current_company.practice_copy? || current_company.legacy_demo?

          render json: { error: "Form 941-X corrections are not available in practice companies." }, status: :forbidden
        end

        def set_correction
          raw = params[:id].to_s
          @correction = Form941xCorrection.includes(:agency_notices).find_by(id: raw.to_i, company_id: current_company.id) if raw.match?(/\A[1-9]\d{0,18}\z/)
          render json: { error: "Form 941-X correction not found" }, status: :not_found unless @correction
        end

        def transition(method_name)
          correction = service.public_send(method_name, correction: @correction, lock_version: params[:lock_version]) do |locked|
            revalidate_current_company_write_access!(company: locked)
          end
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }
        end

        def attach_evidence(field)
          correction = service.attach_evidence!(
            correction: @correction,
            field: field,
            lock_version: params[:lock_version],
            file: params[:file].presence,
            client_document_id: params[:client_document_id].presence,
            title: params[:title],
            external_original_reference: params[:external_original_reference],
            statute_extension_authority: params[:statute_extension_authority]
          ) { |locked| revalidate_current_company_write_access!(company: locked) }
          skip_default_audit_log!
          render json: { data: detail(correction.reload) }, status: :created
        end

        def service
          @service ||= Form941x::CorrectionService.new(
            actor: current_user,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            expected_organization_id: current_company.organization_id
          )
        end

        def paired_group_service
          @paired_group_service ||= Form941x::PairedGroupService.new(
            actor: current_user,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            expected_organization_id: current_company.organization_id
          )
        end

        def switch_on?
          @switch_on = ModuleSwitch.on?(current_company, Form941xCorrection::SWITCH_KEY) unless defined?(@switch_on)
          @switch_on
        end

        def can_write?
          StaffRolePolicy.allowed?(current_user, :manage_filing_review, company: current_company)
        end

        def can_mark_ready?
          StaffRolePolicy.allowed?(current_user, :manage_client_administration, company: current_company)
        end

        def detail(correction)
          Form941x::Serializer.detail(correction, switch_on: switch_on?, can_write: can_write?, can_mark_ready: can_mark_ready?)
        end

        def meta_payload
          {
            switch_on: switch_on?,
            can_write: switch_on? && can_write?,
            can_record_disposition: can_write?,
            can_mark_ready: switch_on? && can_mark_ready?,
            as_of_chst: PayrollBusinessClock.today.iso8601,
            guam_w1_guidance: Form941x::Calculator::GUAM_W1_GUIDANCE,
            line_definitions: Form941x::Calculator::LINE_DEFINITIONS.map do |key, definition|
              { key: key, number: definition[:number], label: definition[:label], kind: definition[:kind].to_s }
            end,
            original_filing_records: Form941x::CorrectionService.eligible_original_filing_records(current_company)
              .map { |record| Form941x::Serializer.original_filing_record(record) },
            w2c_batches: Form941x::CorrectionService.eligible_w2c_batches(current_company)
              .map { |batch| Form941x::Serializer.w2c_batch_option(batch) },
            depositor_schedules_by_year: Form941x::CorrectionService.depositor_schedules_by_year(current_company)
          }
        end

        def correction_params(include_identity:, source_params: nil)
          source = source_params || (params[:form_941x_correction].is_a?(ActionController::Parameters) ? params[:form_941x_correction] : params)
          keys = Form941x::CorrectionService::EDITABLE_ATTRIBUTES -
            %i[qualifying_postmark_proof amended_schedule_b part2_certifications cawr_w2_certification]
          keys += %i[tax_year quarter] if include_identity
          permitted = source.permit(*keys).to_h.symbolize_keys
          permitted[:qualifying_postmark_proof] = postmark_proof_param(source[:qualifying_postmark_proof]) if source.key?(:qualifying_postmark_proof)
          permitted[:amended_schedule_b] = object_param(source[:amended_schedule_b], "Amended Schedule B") if source.key?(:amended_schedule_b)
          permitted[:part2_certifications] = object_param(source[:part2_certifications], "Part 2 certifications") if source.key?(:part2_certifications)
          permitted[:cawr_w2_certification] = object_param(source[:cawr_w2_certification], "Part 2 Line 3 CAWR certification") if source.key?(:cawr_w2_certification)
          if source.key?(:line_values)
            raw = source[:line_values]
            raise Form941x::CorrectionService::ValidationError, "Line values must be an object." unless raw.is_a?(ActionController::Parameters)

            permitted[:line_values] = raw.permit(
              Form941x::Calculator::LINE_KEYS.index_with { Form941x::CorrectionService::LINE_INPUT_KEYS }
            ).to_h
          end
          permitted
        end

        def paired_group_params(include_identity:)
          source = params[:form_941x_correction].is_a?(ActionController::Parameters) ? params[:form_941x_correction] : params
          permitted = correction_params(include_identity: include_identity, source_params: source)
          if source.key?(:external_original_reference)
            permitted[:external_original_reference] = object_param(source[:external_original_reference], "External original reference")
          end
          if source.key?(:external_original_document_id)
            permitted[:external_original_document_id] = source[:external_original_document_id]
          end
          if source.key?(:adjustment_attributes)
            raw_adj = source[:adjustment_attributes]
            raise Form941x::CorrectionService::ValidationError, "adjustment_attributes must be an object." unless raw_adj.nil? || raw_adj.is_a?(ActionController::Parameters)

            permitted[:adjustment_attributes] = raw_adj ? correction_params(include_identity: false, source_params: raw_adj) : {}
          end
          if source.key?(:claim_attributes)
            raw_claim = source[:claim_attributes]
            raise Form941x::CorrectionService::ValidationError, "claim_attributes must be an object." unless raw_claim.nil? || raw_claim.is_a?(ActionController::Parameters)

            permitted[:claim_attributes] = raw_claim ? correction_params(include_identity: false, source_params: raw_claim) : {}
          end
          permitted
        end

        def object_param(raw, label)
          return nil if raw.nil? || raw == ""
          return raw.to_unsafe_h if raw.is_a?(ActionController::Parameters)
          return raw if raw.is_a?(Hash)

          raise Form941x::CorrectionService::ValidationError, "#{label} must be an object."
        end

        def postmark_proof_param(raw)
          return nil if raw.blank?
          raise Form941x::CorrectionService::ValidationError, "Section 7502 proof must be an object." unless raw.is_a?(ActionController::Parameters)

          raw.permit(*Form941x::StatuteEngine::POSTMARK_KEYS).to_h
        end
      end
    end
  end
end
