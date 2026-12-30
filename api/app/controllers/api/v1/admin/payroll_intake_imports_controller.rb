# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollIntakeImportsController < BaseController
        include SheetPreviewResponse

        MAX_FILES = 10

        before_action :set_pay_period
        before_action :set_session, only: [ :show, :apply, :download_source_document, :preview_source_document ]

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports
        def index
          sessions = @pay_period.payroll_intake_sessions.includes(:documents, rows: :employee).recent_first
          render json: {
            imports: sessions.map { |session| session_json(session) },
            disposition_targets: disposition_targets_json
          }
        end

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/:id
        def show
          render json: { import: session_json(@session), disposition_targets: disposition_targets_json }
        end

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/template?source_type=cornerstone_workbook&file_format=xlsx|csv
        def template
          source_type = params[:source_type].presence&.to_s || "cornerstone_workbook"
          unless @pay_period.company.payroll_intake_source_enabled?(source_type)
            return render json: { error: "Payroll intake source '#{source_type}' is not enabled for this client" }, status: :unprocessable_entity
          end

          file_format = (params[:file_format].presence || params[:format].presence || "xlsx").to_s.downcase
          case source_type
          when "cornerstone_workbook"
            unless file_format.in?(%w[xlsx csv])
              return render json: { error: "Unsupported template format '#{file_format}'. Use xlsx or csv." }, status: :unprocessable_entity
            end

            generator = PayrollIntake::UniversalWorkbook::Template.new(pay_period: @pay_period)
            payload = file_format == "csv" ? generator.generate_csv : generator.generate_xlsx
            send_data payload,
                      filename: generator.filename(format: file_format),
                      type: generator.content_type(format: file_format),
                      disposition: "attachment"
          when "mosa_revel"
            unless file_format == "xlsx"
              return render json: { error: "The change workbook template is available as an Excel .xlsx file." }, status: :unprocessable_entity
            end

            generator = PayrollImport::MosaSupplementalTemplate.new(@pay_period)
            send_data generator.generate,
                      filename: generator.filename,
                      type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                      disposition: "attachment"
          else
            render json: { error: "No downloadable template is available for '#{source_type}'." }, status: :unprocessable_entity
          end
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/preview
        def preview
          files = uploaded_files
          if files.size > MAX_FILES
            return render json: { error: "Choose no more than #{MAX_FILES} source files per payroll intake." }, status: :unprocessable_entity
          end

          service = PayrollIntake::PreviewService.new(
            pay_period: @pay_period,
            source_type: params[:source_type].presence || "spike_email",
            pasted_text: params[:pasted_text],
            files: files,
            actor: current_user,
            supersedes_package_id: params[:supersedes_package_id],
            supersession_reason: params[:supersession_reason]
          )

          result = service.call
          if result[:duplicate] && !result[:session].applyable?
            message = if result[:session].superseded?
              "This exact source belongs to a superseded revision. Continue with the current corrected package."
            else
              "This exact source package was already applied. Upload again only when the source changed."
            end
            return render json: { error: message }, status: :unprocessable_entity
          end
          render json: {
            import: session_json(result[:session]),
            duplicate: result[:duplicate],
            disposition_targets: disposition_targets_json
          }
        rescue PayrollIntake::PreviewService::ReplacementRequiredError => e
          render json: {
            error: e.message,
            details: { replacement_required: true, current_package: replacement_package_json(e.current_session) }
          }, status: :unprocessable_entity
        rescue ArgumentError, ClientDocumentScanner::Blocked => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        rescue StandardError => e
          Rails.logger.error("Payroll intake preview failed: #{e.class}: #{e.message}")
          render json: { error: "We couldn’t read these payroll files. Check the file formats and try again." }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/:id/apply
        def apply
          results = PayrollIntake::ApplyService.new(
            session: @session,
            hours_write: hours_source_write,
            row_overrides: apply_params[:rows] || [],
            actor: current_user,
            force_overwrite: ActiveModel::Type::Boolean.new.cast(apply_params[:force_overwrite]),
            acknowledge_warnings: ActiveModel::Type::Boolean.new.cast(apply_params[:acknowledge_warnings]),
            worksheet_expectation: PayPeriodWorksheetDrafts.expectation(params),
            high_hours_confirmations: params[:high_hours_confirmations] || {}
          ).call

          status = results[:errors].any? ? :unprocessable_entity : :ok
          render json: {
            # Each refused row, named, for the page's error message.
            **(results[:errors].any? ? { details: { row_errors: results[:errors] } } : {}),
            results: results,
            import: session_json(@session.reload),
            pay_period: pay_period_json(@pay_period.reload)
          }, status: status
        rescue ArgumentError, ActiveRecord::RecordInvalid, ClientDocumentScanner::Blocked,
          ::CertifiedPayroll::CalculationError, ::CertifiedPayroll::RateResolver::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue HoursSources::Write::Conflict, PayPeriodWorksheetDrafts::Error, PayPeriod::OrganizationChanged
          raise
        rescue StandardError => e
          Rails.logger.error("Payroll intake apply failed: #{e.class}: #{e.message}")
          render json: { error: "We couldn’t apply this payroll import. Try again or contact support." }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/:id/documents/:document_id/download
        def download_source_document
          document = @session.documents.find(params[:document_id])
          if document.verification_status == "legacy_unverified"
            return render json: { error: "This legacy source predates verified package retention." }, status: :unprocessable_entity
          end

          bytes = PayrollIntake::SourcePackageVerifier.new(session: @session).verified_bytes!(document, purpose: :download)
          audit_source_document!(document, "payroll_intake_imports#download_source_document")
          send_data bytes,
                    filename: document.filename.presence || "payroll-source-#{document.id}.txt",
                    type: document.content_type.presence || "text/plain",
                    disposition: "attachment"
        rescue PayrollIntake::SourcePackageVerifier::VerificationError, ClientDocumentScanner::Blocked => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_intake_imports/:id/documents/:document_id/preview
        # Shows a retained source beside import review: the PDF inline, or a
        # workbook as capped sheet tables. Same lookup and checks as download.
        def preview_source_document
          response.set_header("Cache-Control", "private, no-store")
          response.set_header("X-Content-Type-Options", "nosniff")
          document = @session.documents.find_by(id: params[:document_id])
          return render json: { error: "Source file not found" }, status: :not_found unless document
          if document.verification_status == "legacy_unverified"
            return render json: { error: "This legacy source predates verified package retention." }, status: :unprocessable_entity
          end

          pdf = document.content_type == "application/pdf" || File.extname(document.filename.to_s).casecmp?(".pdf")
          unless pdf || SpreadsheetPreview.spreadsheet?(document.filename)
            return render json: { error: "This source file can't be previewed here. Download it instead." }, status: :unprocessable_entity
          end

          bytes = PayrollIntake::SourcePackageVerifier.new(session: @session).verified_bytes!(document, purpose: :preview)
          action = "payroll_intake_imports#preview_source_document"
          return render_sheet_preview(bytes: bytes, filename: document.filename) { audit_source_document!(document, action) } unless pdf

          audit_source_document!(document, action)
          send_data bytes, filename: document.filename.presence || "payroll-source-#{document.id}.pdf", type: "application/pdf", disposition: "inline"
        rescue PayrollIntake::SourcePackageVerifier::VerificationError, ClientDocumentScanner::Blocked => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def audit_source_document!(document, action)
          AuditLog.record!(
            user: current_user,
            organization_id: @session.company.organization_id,
            company_id: @session.company_id,
            action: action,
            record_type: "payroll_intake_sessions",
            record_id: @session.id,
            subject_name: @session.source_label,
            metadata: {
              package_id: @session.package_id,
              package_revision: @session.package_revision,
              document_id: document.id,
              source_role: document.source_role,
              sha256: document.sha256
            }
          )
        end

        def set_pay_period
          @pay_period = PayPeriod.includes(:payroll_items).find(params[:pay_period_id])
          return if @pay_period.company_id == current_company_id

          render json: { error: "Pay period not found" }, status: :not_found and return
        end

        def set_session
          @session = @pay_period.payroll_intake_sessions.includes(:documents, rows: :employee).find(params[:id])
        end

        def uploaded_files
          Array(params[:files] || params[:attachments] || params[:file]).compact
        end

        def apply_params
          params.permit(
            :force_overwrite,
            :acknowledge_warnings,
            rows: [
              :id, :row_id, :position, :include, :employee_id,
              :disposition, :disposition_reason, :target_pay_period_id,
              :week1_hours, :week2_hours, :regular_hours, :overtime_hours,
              :pto_hours, :holiday_hours, :bonus,
              :week1_tips, :week2_tips, :reported_tips, :tips_paid_out,
              :loan_deduction, :acknowledge_warnings
            ]
          )
        end

        def session_json(session)
          {
            id: session.id,
            company_id: session.company_id,
            pay_period_id: session.pay_period_id,
            source_type: session.source_type,
            source_label: session.source_label,
            status: session.status,
            import_hash: session.import_hash,
            parser_version: session.parser_version,
            package_id: session.package_id,
            package_revision: session.package_revision,
            package_schema_version: session.package_schema_version,
            current: session.current?,
            superseded_at: session.superseded_at,
            supersedes_id: session.supersedes_id,
            supersedes_package_id: session.supersedes&.package_id,
            supersedes_revision: session.supersedes&.package_revision,
            supersession_reason: session.supersession_reason,
            replacement_package_id: session.replacement_session&.package_id,
            replacement_revision: session.replacement_session&.package_revision,
            evidence_snapshot: session.evidence_snapshot || {},
            warnings: session.warnings || [],
            totals: session.totals || {},
            error_message: session.error_message,
            duplicate: false,
            created_at: session.created_at,
            reviewed_at: session.reviewed_at,
            applied_at: session.applied_at,
            documents: session.documents.map { |document| document_json(document) },
            rows: session.rows.map { |row| row_json(row) }
          }
        end

        def document_json(document)
          {
            id: document.id,
            document_type: document.document_type,
            source_role: document.source_role,
            position: document.position,
            filename: document.filename,
            content_type: document.content_type,
            byte_size: document.byte_size,
            sha256: document.sha256,
            verification_status: document.verification_status,
            verified_at: document.verified_at,
            metadata: document.metadata || {},
            text_preview: document.text_content.to_s.truncate(500),
            download_path: document.verification_status == "legacy_unverified" ? nil :
              "/api/v1/admin/pay_periods/#{document.payroll_intake_session.pay_period_id}/payroll_intake_imports/#{document.payroll_intake_session_id}/documents/#{document.id}/download"
          }
        end

        def row_json(row)
          {
            id: row.id,
            position: row.position,
            status: row.status,
            excluded: row.excluded,
            disposition: row.disposition,
            disposition_reason: row.disposition_reason,
            dispositioned_at: row.dispositioned_at,
            dispositioned_by_id: row.dispositioned_by_id,
            target_pay_period_id: row.target_pay_period_id,
            source_employee_name: row.source_employee_name,
            employee_id: row.employee_id,
            employee_name: row.employee&.full_name,
            match_method: row.match_method,
            match_confidence: row.match_confidence&.to_f,
            confidence: row.confidence&.to_f,
            week1_hours: row.week1_hours.to_f,
            week2_hours: row.week2_hours.to_f,
            extracted_total_hours: row.total_hours,
            regular_hours: row.regular_hours.to_f,
            overtime_hours: row.overtime_hours.to_f,
            pto_hours: row.source_payload.to_h["pto_hours"].to_d.to_f,
            holiday_hours: row.source_payload.to_h["holiday_hours"].to_d.to_f,
            bonus: row.source_payload.to_h["bonus"].present? ? row.source_payload.to_h["bonus"].to_d.to_f : nil,
            payroll_components: Array(row.source_payload.to_h["payroll_components"]),
            week1_tips: row.week1_tips.to_f,
            week2_tips: row.week2_tips.to_f,
            reported_tips: row.reported_tips.to_f,
            tips_paid_out: row.tips_paid_out.to_f,
            loan_deduction: row.loan_deduction.to_f,
            warnings: row.warnings || [],
            errors: row.errors_payload,
            source_payload: row.source_payload || {},
            staff_overrides: row.staff_overrides || {},
            applied_payroll_item_id: row.applied_payroll_item_id
          }
        end

        def disposition_targets_json
          PayPeriod.where(company_id: @pay_period.company_id, cycle: "regular", correction_status: nil)
                   .where.not(id: @pay_period.id)
                   .where("start_date > ?", @pay_period.end_date)
                   .where.not(status: "committed")
                   .period_chronological
                   .map do |period|
            {
              id: period.id,
              label: "#{period.period_description} · pay #{period.pay_date.strftime('%m/%d/%Y')}",
              start_date: period.start_date,
              end_date: period.end_date,
              pay_date: period.pay_date
            }
          end
        end

        def replacement_package_json(session)
          {
            id: session.id,
            package_id: session.package_id,
            package_revision: session.package_revision,
            status: session.status,
            applied_at: session.applied_at,
            created_at: session.created_at
          }
        end

        def pay_period_json(pay_period)
          {
            id: pay_period.id,
            company_id: pay_period.company_id,
            start_date: pay_period.start_date,
            end_date: pay_period.end_date,
            pay_date: pay_period.pay_date,
            status: pay_period.status,
            period_description: pay_period.period_description,
            payroll_intake_source_types: pay_period.company.payroll_intake_source_types,
            payroll_intake_adapters: pay_period.company.payroll_intake_descriptors.map do |descriptor|
              effective = PayrollIntake::EffectiveSettings.for(
                company: pay_period.company,
                pay_period: pay_period,
                source_type: descriptor.key
              )
              descriptor.serialize(
                required_sources: effective.required_sources,
                tips_default: effective.tips_default,
                overtime_mode: effective.overtime_mode,
                workweek_alignment: effective.workweek_alignment
              )
            end,
            intake_stale_at: pay_period.intake_stale_at,
            intake_stale_reason: pay_period.intake_stale_reason,
            intake_stale_session_id: pay_period.intake_stale_session_id,
            employee_count: pay_period.payroll_items.count,
            total_gross: pay_period.payroll_items.financially_reportable.sum(:gross_pay),
            total_net: pay_period.payroll_items.financially_reportable.sum(:net_pay),
            payroll_items: pay_period.payroll_items.includes(:employee, :payroll_item_field_entries).map { |item| payroll_item_json(item) }
          }
        end

        def payroll_item_json(item)
          {
            id: item.id,
            employee_id: item.employee_id,
            employee_name: item.employee_full_name,
            employment_type: item.employment_type,
            pay_rate: item.pay_rate,
            salary_override: item.salary_override,
            non_taxable_pay: item.non_taxable_pay,
            bonus: item.bonus,
            bonus_source: item.bonus_source,
            imported_bonus: item.imported_bonus,
            hours_worked: item.hours_worked,
            overtime_hours: item.overtime_hours,
            holiday_hours: item.holiday_hours,
            pto_hours: item.pto_hours,
            gross_pay: item.gross_pay,
            withholding_tax: item.withholding_tax,
            social_security_tax: item.social_security_tax,
            medicare_tax: item.medicare_tax,
            total_deductions: item.total_deductions,
            net_pay: item.net_pay,
            employer_social_security_tax: item.employer_social_security_tax,
            employer_medicare_tax: item.employer_medicare_tax,
            reported_tips: item.reported_tips,
            tips_paid_out: item.tips_paid_out,
            tips: item.tips,
            tip_pool: item.tip_pool,
            loan_deduction: item.loan_deduction,
            loan_payment: item.loan_payment,
            import_source: item.import_source,
            custom_earnings: item.custom_earnings || [],
            custom_deductions: item.custom_deductions || [],
            payroll_adjustments: item.payroll_adjustments || [],
            wage_rate_hours: item.wage_rate_hours,
            payroll_field_entries: item.ordered_payroll_item_field_entries.map do |entry|
              {
                id: entry.id,
                payroll_item_id: entry.payroll_item_id,
                payroll_field_definition_id: entry.payroll_field_definition_id,
                label: entry.label,
                kind: entry.kind,
                tax_treatment: entry.tax_treatment,
                category: entry.category,
                reporting_group: entry.reporting_group,
                amount: entry.amount.to_f,
                source: entry.source,
                employee_paid: entry.employee_paid,
                employer_paid: entry.employer_paid,
                active: entry.active,
                notes: entry.notes
              }
            end
          }
        end
      end
    end
  end
end
