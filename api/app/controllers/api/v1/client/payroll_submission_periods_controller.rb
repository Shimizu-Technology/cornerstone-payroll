# frozen_string_literal: true

module Api
  module V1
    module Client
      class PayrollSubmissionPeriodsController < BaseController
        before_action :require_payroll_files, only: %i[submissions answer_later template check_hours_report]
        include PayrollSubmissionPeriodActions

        # GET /api/v1/client/payroll_submission_periods/:ref/template?file_format=xlsx|csv
        def template
          descriptor = payroll_catalog_company.portal_submittable_intake_descriptor
          file_format = (params[:file_format].presence || params[:format].presence || "xlsx").to_s.downcase

          case descriptor&.key
          when "cornerstone_workbook"
            unless file_format.in?(%w[xlsx csv])
              return render json: { error: "Unsupported template format '#{file_format}'. Use xlsx or csv." }, status: :unprocessable_entity
            end

            generator = PayrollIntake::UniversalWorkbook::Template.new(
              company: payroll_catalog_company,
              pay_period: payroll_catalog.workbook_period(@entry),
              start_date: @entry.start_date,
              end_date: @entry.end_date
            )
            payload = file_format == "csv" ? generator.generate_csv : generator.generate_xlsx
            send_data payload,
                      filename: generator.filename(format: file_format),
                      type: generator.content_type(format: file_format),
                      disposition: "attachment"
          when "mosa_revel"
            unless file_format == "xlsx"
              return render json: { error: "The change workbook template is available as an Excel .xlsx file." }, status: :unprocessable_entity
            end

            pay_date = payroll_catalog.pay_date_for(@entry)
            unless pay_date
              return render json: { error: "This pay period is not ready for a change workbook download yet." }, status: :unprocessable_entity
            end

            generator = PayrollImport::MosaSupplementalTemplate.new(
              company: payroll_catalog_company, start_date: @entry.start_date, end_date: @entry.end_date, pay_date: pay_date
            )
            send_data generator.generate,
                      filename: generator.filename,
                      type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                      disposition: "attachment"
          else
            render json: { error: "No downloadable payroll template is configured for this client." }, status: :unprocessable_entity
          end
        end

        # Send a new revision: descriptor-defined payroll files, changes, notes, attachments.
        def submissions
          skip_default_audit_log!
          portal_role_keys = (payroll_catalog_company.portal_submittable_intake_descriptor&.portal_roles || []).map(&:to_sym)
          permitted_keys = (%i[revel_payroll changes_workbook workbook_choice no_changes changes_link_url notes
                               idempotency_key based_on_revision excel_attachments_supporting intake_source_type] + portal_role_keys).uniq
          result = PayrollSubmissions::CreateRevision.new(
            company: payroll_catalog_company, actor: current_user, entry: @entry, catalog: payroll_catalog,
            params: params.permit(*permitted_keys, attachments: [], keep_document_ids: []).to_h.merge(changes: params[:changes]),
            request_context: payroll_request_context,
            expected_organization_id: authorized_company_organization_id
          ).call
          @entry = payroll_catalog.resolve(result.submission.payroll_submission_period_id)
          render json: { data: payroll_serializer.detail(@entry), outcome: result.outcome, notices: result.notices },
            status: result.outcome == :created ? :created : :ok
        end

        # Fill in one every-payday entry the client said they'd send later. The
        # files and every other answer go again exactly as they were.
        def answer_later
          skip_default_audit_log!
          answer = params.require(:answer).permit(:standing_change_id, :skipped, :amount, :hours, :regular_hours, :overtime_hours, :workweek, :shown_rate, :note).to_h
          result = PayrollSubmissions::AnswerLater.new(
            company: payroll_catalog_company, actor: current_user, entry: @entry, catalog: payroll_catalog, answer: answer,
            params: params.permit(:idempotency_key, :based_on_revision).to_h,
            request_context: payroll_request_context, expected_organization_id: authorized_company_organization_id
          ).call
          @entry = payroll_catalog.resolve(result.submission.payroll_submission_period_id)
          render json: { data: payroll_serializer.detail(@entry), outcome: result.outcome }, status: result.outcome == :created ? :created : :ok
        end

        # POST /api/v1/client/payroll_submission_periods/:ref/check_hours_report
        # Reads the dates printed in the hours report the client chose, before
        # they send it. Nothing is saved; a mismatch is a warning, never a block.
        def check_hours_report
          skip_default_audit_log!
          file = params[:revel_payroll]
          unless file.respond_to?(:path) && payroll_catalog_company.portal_submittable_intake_descriptor&.key == "mosa_revel"
            return render json: { error: "Choose the hours report to check." }, status: :unprocessable_entity
          end
          if file.size > PayrollSubmissions::FileSet::SOURCE_FILE_LIMIT
            return render json: { error: "#{file.original_filename} is larger than 8 MB. Choose a smaller file." }, status: :unprocessable_entity
          end

          period = PayrollSubmissions::HoursReportDates.call(file)
          render json: { data: {
            start_date: period&.dig(:start_date), end_date: period&.dig(:end_date),
            matches: period ? period[:start_date] == @entry.start_date.iso8601 && period[:end_date] == @entry.end_date.iso8601 : nil
          } }
        end

        # Approve the posted draft, or request a change with a note.
        def decision
          skip_default_audit_log!
          payroll_actions.decide!(saved_period!, decision: params[:decision], draft_id: params[:draft_id], note: params[:note])
          render_period
        rescue ActiveRecord::RecordNotFound => error
          Rails.logger.warn("[Client::PayrollSubmissionPeriodsController#decision] #{error.class}: #{error.message}")
          render json: { error: "Payroll period or draft not found" }, status: :not_found
        end
        private

        # Whether the person looking is emailed before files are due, and how
        # many days before. Only their own answer: not who else is on the list.
        def period_list_meta
          { files_due_email: PayrollReminderService.files_due_email_for(payroll_catalog_company, current_user) }
        end

        def require_payroll_files
          unless payroll_catalog_company.portal_payroll_files_enabled?
            render json: { error: "Payroll files are not enabled for this client" }, status: :forbidden
          end
        end
      end
    end
  end
end
