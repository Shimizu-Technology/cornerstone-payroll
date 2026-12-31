# frozen_string_literal: true

module Api
  module V1
    module Admin
      class ReportsController < BaseController
        include RecentVerification

        class FilingValidationError < ArgumentError; end
        DEFAULT_REPORT_ERROR_MESSAGE = "We couldn't prepare this report. Try again or contact support."

        EXTERNAL_FILING_OUTCOME_FIELDS = %i[
          filed_at
          paid_at
          payment_amount
          filing_confirmation_number
          payment_confirmation_number
          proof_attached
        ].freeze

        REPORT_DESCRIPTIONS = {
          payroll_register: "Full payroll detail for the selected pay period, including hours, earnings, taxes, deductions, employer taxes, net pay, and check numbers.",
          payroll_summary_by_employee: "Employee-by-employee payroll summary for the selected pay period, including earnings, deductions, taxes, employer contributions, and total payroll cost.",
          deductions_contributions: "Detailed employee deductions and employer contribution activity for the selected pay period.",
          paycheck_history: "Check numbers, check dates, earnings, deductions, and net pay for payroll items in the selected pay period.",
          retirement_plans: "401(k), Roth 401(k), and employer retirement contribution activity for the selected pay period.",
          tax_summary: "Payroll tax withholding summary used to review Guam/federal payroll tax liability for the selected year or quarter.",
          ytd_summary: "Payroll totals by worker for the selected tax year or pay-date range.",
          annual_payroll_summary: "Year-by-year payroll totals across locked QuickBooks imports and committed Cornerstone payroll.",
          employee_pay_history: "Paycheck history for an individual worker, including recent pay periods and year-to-date totals.",
          form_941_gu: "Federal Form 941 preparation worksheet for Guam employers, with Guam-specific line 2/3 skip handling and FICA liability detail.",
          quarterly_compliance_packet: "Quarterly Guam and federal payroll filing packet covering Form 500, W-1, SWICA, Federal Form 941, and review tie-outs.",
          w2_gu: "W-2GU preparation workbook for W-2 employees for the selected tax year.",
          form_1099_nec: "1099-NEC preparation workbook for contractor compensation and filing readiness.",
          installment_loans: "Employee installment loan balances and transaction history as of the selected date."
        }.freeze
        HISTORICAL_COMPONENT_SOURCES = %w[quickbooks prior_provider historical_adjustment].freeze
        OFFICIAL_FORM_STRING_LIMIT = 250
        OFFICIAL_FORM_DAILY_LIABILITY_LIMIT = 120
        OFFICIAL_FORM_SWICA_EMPLOYEE_LIMIT = 500
        OFFICIAL_FORM_COMPANY_FIELDS = %i[
          company_name ein company_address company_address_line1 company_address_line2
          company_city company_state company_zip
        ].freeze
        OFFICIAL_FORM_941_LINE_FIELDS = %i[
          line1_employee_count line5a_ss_wages line5a_ss_combined_tax
          line5b_ss_tips line5b_ss_tips_combined_tax line5c_medicare_wages
          line5c_medicare_combined_tax line5d_add_medicare_wages
          line5d_add_medicare_tax line5e_total_ss_medicare
          line6_total_taxes_before_adj line7_adj_fractions_cents
          line10_total_taxes_after_adj line12_total_after_credits
        ].freeze

        rescue_from PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError,
          with: :render_component_history_error

        before_action :pause_persisted_reports, only: %i[transmittal_log_pdf full_print_package_pdf check_signoff_sheet], prepend: true
        around_action :lock_quarterly_preparation, only: :update_quarterly_compliance_packet_task

        # GET /api/v1/admin/reports/dashboard
        # Dashboard stats and metrics
        def dashboard
          render json: {
            stats: {
              total_employees: Employee.where(company_id: current_company_id).not_w9_intake.count,
              active_employees: Employee.active.where(company_id: current_company_id).count,
              current_pay_period: current_pay_period_summary,
              ytd_totals: ytd_company_totals,
              recent_payrolls: recent_payroll_summary,
              last_regular_payroll: last_payroll_summary(regular: true),
              last_adjustment_payroll: last_payroll_summary(regular: false)
            }
          }
        end

        # GET /api/v1/admin/reports/payroll_register
        # Detailed payroll for a pay period
        def payroll_register
          report_data, error_response = build_payroll_register_data
          return error_response if error_response

          render json: { report: report_data }
        end

        # GET /api/v1/admin/reports/payroll_register_csv
        # Downloads payroll register as CSV for the given pay period.
        def payroll_register_csv
          report_data, error_response = build_payroll_register_data
          return error_response if error_response

          exporter = PayrollRegisterCsvExporter.new(report_data)
          send_data exporter.generate,
            filename: exporter.filename,
            type: "text/csv; charset=utf-8",
            disposition: "attachment"
        end

        # GET /api/v1/admin/reports/payroll_register_pdf
        # Downloads payroll register as PDF for the given pay period.
        def payroll_register_pdf
          report_data, error_response = build_payroll_register_data
          return error_response if error_response

          generator = PayrollRegisterPdfGenerator.new(report_data, demo: current_company&.demo?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def payroll_register_xlsx
          report_data, error_response = build_payroll_register_data
          return error_response if error_response

          send_spreadsheet!(
            filename: PayrollRegisterCsvExporter.new(report_data).filename.sub(/\.csv\z/, ".xlsx"),
            sheets: payroll_register_sheets(report_data)
          )
        end

        # GET /api/v1/admin/reports/employee_pay_history
        # Individual employee pay records
        def employee_pay_history
          employee = Employee.find(params[:employee_id])

          unless employee.company_id == current_company_id
            return render json: { error: "Employee not found" }, status: :not_found
          end

          period = employee_pay_history_period
          items = employee_pay_history_items(employee, period)

          render json: {
            report: employee_pay_history_report(employee, items, period: period)
          }
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def employee_pay_history_xlsx
          employee, period, report = employee_pay_history_export_data
          return if performed?

          send_spreadsheet!(
            filename: "employee_pay_history_#{employee.last_name}_#{employee.first_name}_#{period.filename_token}.xlsx",
            sheets: employee_pay_history_sheets(report)
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def employee_pay_history_pdf
          employee, period, report = employee_pay_history_export_data
          return if performed?

          sheets = employee_pay_history_sheets(report)
          sheets.first.merge!(pdf_frozen_columns: 4, pdf_max_columns: 10)
          send_tabular_pdf!(
            title: "Employee Pay History",
            subtitle: "#{employee.full_name} — #{period.label}",
            filename: "employee_pay_history_#{employee.last_name}_#{employee.first_name}_#{period.filename_token}.pdf",
            sheets: sheets
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def employee_pay_history_csv
          employee, period, report = employee_pay_history_export_data
          return if performed?

          send_tabular_csv!(
            filename: "employee_pay_history_#{employee.last_name}_#{employee.first_name}_#{period.filename_token}.csv",
            sheet: employee_pay_history_sheets(report).first
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # GET /api/v1/admin/reports/tax_summary
        # Tax withholding summary (for quarterly filing)
        def tax_summary
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          render json: { report: tax_summary_json(report_data) }
        end

        # GET /api/v1/admin/reports/tax_summary_csv
        # Downloads tax summary as CSV.
        # Params: year (optional, defaults to current year), quarter (optional, 1-4)
        def tax_summary_csv
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          exporter = TaxSummaryCsvExporter.new(report_data)
          send_data exporter.generate,
            filename: exporter.filename,
            type: "text/csv; charset=utf-8",
            disposition: "attachment"
        end

        # GET /api/v1/admin/reports/tax_summary_pdf
        # Downloads tax summary as PDF.
        # Params: year (optional, defaults to current year), quarter (optional, 1-4)
        def tax_summary_pdf
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          generator = TaxSummaryPdfGenerator.new(report_data, demo: current_company&.demo?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def tax_summary_xlsx
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          send_spreadsheet!(
            filename: TaxSummaryCsvExporter.new(report_data).filename.sub(/\.csv\z/, ".xlsx"),
            sheets: tax_summary_sheets(report_data)
          )
        end

        # Employer-only FICA liability is a distinct report surface. It shares
        # the tax-summary source data but exports only the employer obligations
        # shown in the in-app preview.
        def employer_liability
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          render json: { report: tax_summary_json(report_data).merge(type: "employer_liability") }
        end

        def employer_liability_csv
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          send_tabular_csv!(
            filename: "employer_tax_liability_#{report_period_filename_token(report_data)}.csv",
            sheet: employer_liability_sheets(report_data).first
          )
        end

        def employer_liability_pdf
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          send_tabular_pdf!(
            title: "Employer Tax Liability",
            subtitle: "#{report_data.dig(:meta, :company_name)} — #{report_data.dig(:period, :label)}",
            filename: "employer_tax_liability_#{report_period_filename_token(report_data)}.pdf",
            sheets: employer_liability_sheets(report_data)
          )
        end

        def employer_liability_xlsx
          report_data, error_response = build_tax_summary_data
          return error_response if error_response

          send_spreadsheet!(
            filename: "employer_tax_liability_#{report_period_filename_token(report_data)}.xlsx",
            sheets: employer_liability_sheets(report_data)
          )
        end

        # GET /api/v1/admin/reports/form_941_gu
        # Federal Form 941 worksheet. The legacy route name is preserved for
        # frontend/API compatibility while the report output uses current Guam
        # employer handling.
        #
        # Params:
        #   year    [Integer] – tax year (defaults to current year)
        #   quarter [Integer] – 1, 2, 3, or 4 (required)
        #
        # Response: structured JSON mirroring federal Form 941 line items.
        # Placeholders (nil values) indicate fields requiring manual entry before filing.
        def form_941_gu
          raw_year = params[:year]
          year = if raw_year.present?
            Integer(raw_year, exception: false)
          else
            PayrollBusinessClock.today.year
          end
          quarter = params[:quarter]&.to_i

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return render json: {
              error: "year must be a valid 4-digit tax year"
            }, status: :unprocessable_entity
          end

          unless quarter && (1..4).cover?(quarter)
            return render json: {
              error: "quarter is required and must be 1, 2, 3, or 4"
            }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          report  = QuarterlyCompliancePacketBuilder.new(company, year, quarter, pay_period_scope: annual_report_pay_periods).federal_report
          report[:official_form_template] = QuarterlyComplianceOfficialForms::Form941.template_status(year)
          report[:filing_gate] = PayrollFilingResponsibilityGate.new(
            company: company,
            tax_year: year,
            quarter: quarter,
            filing_type: "form_941"
          ).payload unless client_report_view?

          render json: { report: report }
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def form_941_gu_xlsx
          raw_year = params[:year]
          year = raw_year.present? ? Integer(raw_year, exception: false) : PayrollBusinessClock.today.year
          quarter = params[:quarter]&.to_i

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return render json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity
          end

          unless quarter && (1..4).cover?(quarter)
            return render json: { error: "quarter is required and must be 1, 2, 3, or 4" }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          report = QuarterlyCompliancePacketBuilder.new(company, year, quarter, pay_period_scope: annual_report_pay_periods).federal_report
          send_spreadsheet!(
            filename: "federal_form_941_#{year}_q#{quarter}.xlsx",
            sheets: form_941_gu_sheets(report)
          )
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def form_941_gu_pdf
          report_data, error_response = build_quarterly_compliance_packet_data(official_form_941: true)
          return error_response if error_response

          send_data QuarterlyComplianceOfficialForms::Form941.new(report: report_data, demo: current_company&.demo?).generate,
            filename: "federal_form_941_draft_#{report_data.dig(:meta, :year)}_q#{report_data.dig(:meta, :quarter)}.pdf",
            type: "application/pdf",
            disposition: "attachment"
        rescue OfficialPdfOverlay::TemplateUnavailableError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def quarterly_compliance_packet
          report_data, error_response = build_quarterly_compliance_packet_data
          return error_response if error_response

          render json: { report: report_data }
        end

        def federal_deposit_schedule_determination
          determination = FederalDepositScheduleDetermination.for_company_year(
            company: current_company, year: federal_determination_year
          )
          render json: { determination: determination&.staff_payload(actor: current_user) }
        rescue ReportValidationError => e
          render_report_argument_error(e)
        end

        def update_federal_deposit_schedule_determination
          year = federal_determination_year
          raw_evidence = params[:determination]
          basis = raw_evidence[:basis] if raw_evidence.is_a?(ActionController::Parameters)
          lookback_keys = FederalDepositScheduleDetermination.lookback_keys(year, basis: basis)
          override_keys = FederalDepositScheduleDetermination.override_keys(year)
          evidence = params.expect(determination: [
            :basis, :basis_source, :form_944_line9, :employer_started_on, :next_day_trigger_on, :next_day_trigger_source,
            :prior_year_trigger_on, :prior_year_no_trigger, :prior_year_trigger_source,
            { lookback_quarters: lookback_keys.index_with { %i[line12 source] },
              prior_quarter_overrides: override_keys.index_with { %i[line12 source] } }
          ])
          # Serialize initial creation and review changes for this company.
          determination = current_company.with_lock do
            revalidate_current_company_write_access!
            row = FederalDepositScheduleDetermination.find_or_initialize_by(company: current_company, tax_year: year)
            row.update!(evidence.to_h.merge(last_edited_by: current_user, reviewed_by: nil, reviewed_at: nil))
            row
          end
          render json: { determination: determination.staff_payload(actor: current_user) }
        rescue ReportValidationError => e
          render_report_argument_error(e)
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        def confirm_federal_deposit_schedule_determination
          record_deposit_schedule_review do |row|
            unless StaffRolePolicy.allowed?(current_user.reload, :manage_client_administration)
              raise CompanyWriteAccessChanged
            end

            row.confirm!(reviewer: current_user, version: params[:lock_version], override_reason: params[:override_reason])
          end
        end

        def second_review_federal_deposit_schedule_determination
          record_deposit_schedule_review do |row|
            row.second_review!(reviewer: current_user, version: params[:lock_version])
          end
        end

        private def record_deposit_schedule_review
          if impersonated_session?
            return render json: { error: "Exit Sign in as before reviewing deposit evidence" }, status: :forbidden
          end

          year = federal_determination_year
          determination = current_company.with_lock do
            revalidate_current_company_write_access!(capability: :manage_client_administration)

            row = FederalDepositScheduleDetermination.find_by!(company: current_company, tax_year: year)
            yield row
            row
          end
          render json: { determination: determination.staff_payload(actor: current_user) }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Save the deposit evidence before confirming" }, status: :not_found
        rescue ReportValidationError => e
          render_report_argument_error(e)
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        def start_quarterly_compliance_packet_workflow
          year, quarter, company, error_response = quarterly_compliance_packet_context
          return error_response if error_response

          QuarterlyCompliancePacket.find_or_create_for!(
            company: company,
            year: year,
            quarter: quarter,
            user: current_user
          )
          report = QuarterlyCompliancePacketBuilder.new(company, year, quarter, pay_period_scope: annual_report_pay_periods, client_view: client_report_view?).generate
          report[:official_form_template] = QuarterlyComplianceOfficialForms::Form941.template_status(year)
          report[:filing_gate] = PayrollFilingResponsibilityGate.quarterly(
            company: company,
            tax_year: year,
            quarter: quarter
          )
          render json: { report: report }, status: :created
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def quarterly_compliance_packet_xlsx
          report_data, error_response = build_quarterly_compliance_packet_data
          return error_response if error_response

          send_spreadsheet!(
            filename: "quarterly_compliance_packet_#{report_data.dig(:meta, :year)}_q#{report_data.dig(:meta, :quarter)}.xlsx",
            sheets: quarterly_compliance_packet_sheets(report_data)
          )
        end

        def quarterly_compliance_packet_pdf
          report_data, error_response = build_quarterly_compliance_packet_data(official_form_941: true)
          return error_response if error_response

          generator = QuarterlyCompliancePacketPdfGenerator.new(report_data, demo: current_company&.demo?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        rescue OfficialPdfOverlay::TemplateUnavailableError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def quarterly_compliance_packet_form_941_pdf
          send_quarterly_compliance_official_form!(
            generator: QuarterlyComplianceOfficialForms::Form941,
            filename_prefix: "federal_form_941_draft"
          )
        end

        def quarterly_compliance_packet_schedule_b_pdf
          send_quarterly_compliance_official_form!(
            generator: QuarterlyComplianceOfficialForms::ScheduleB,
            filename_prefix: "federal_form_941_schedule_b_draft"
          )
        end

        def quarterly_compliance_packet_w1_pdf
          send_quarterly_compliance_official_form!(
            generator: QuarterlyComplianceOfficialForms::W1,
            filename_prefix: "guam_w1_draft"
          )
        end

        def quarterly_compliance_packet_swica_pdf
          send_quarterly_compliance_official_form!(
            generator: QuarterlyComplianceOfficialForms::Sw2,
            filename_prefix: "guam_sw2_draft"
          )
        end

        def quarterly_compliance_packet_swica_ascii
          # The ASCII wage file is an electronic filing; a demo never produces one outside DEPLOYMENT_ENV=local.
          return render json: { error: Company::DEMO_UNAVAILABLE_MESSAGE, code: Company::CONTAINED_COMPANY_RESTRICTED_CODE }, status: :forbidden if current_company&.demo? && !LocalDeployment.local?

          report_data, error_response = build_quarterly_compliance_packet_data
          return error_response if error_response

          unless report_data.dig(:swica, :wage_record_export_ready)
            return render json: {
              error: report_data.dig(:swica, :wage_record_export_note),
              details: report_data.dig(:swica, :wage_record_validation_errors)
            }, status: :unprocessable_entity
          end

          exporter = SwicaAsciiExporter.new(report_data)
          send_data exporter.generate,
            filename: exporter.filename,
            type: "text/plain; charset=us-ascii",
            disposition: "attachment"
        rescue ArgumentError, KeyError => error
          Rails.logger.warn("Wage record export for company #{current_company_id}: #{error.class}")
          Rails.error.report(error, handled: true, context: { company_id: current_company_id, report: action_name })
          render json: { error: "Could not prepare the wage record file." }, status: :unprocessable_entity
        end

        def update_quarterly_compliance_packet_task
          task = QuarterlyComplianceTask.joins(:quarterly_compliance_packet)
            .where(quarterly_compliance_packets: { company_id: current_company_id })
            .find(params[:id])
          task_payload = params[:task] || {}
          requested_status = task_payload[:status].to_s
          typed_outcome = EXTERNAL_FILING_OUTCOME_FIELDS.any? { |field| task_payload.key?(field) }
          if !task.status.in?(QuarterlyComplianceTask::PREPARATION_STATUSES) &&
              requested_status.present? && requested_status != task.status
            return render json: {
              error: "Legacy status #{task.status.humanize.downcase} is retained read-only; use the filing evidence history"
            }, status: :unprocessable_entity
          end
          if requested_status.present? && !requested_status.in?(QuarterlyComplianceTask::PREPARATION_STATUSES)
            message = if requested_status.in?(QuarterlyComplianceTask::STATUSES)
              "Status #{requested_status.humanize.downcase} is read-only; filing and payment outcomes require retained agency evidence"
            else
              "Unsupported quarterly task status: #{requested_status}"
            end
            return render json: { error: message }, status: :unprocessable_entity
          end
          if typed_outcome
            return render json: {
              error: "Filing and payment outcomes must be recorded with retained agency evidence"
            }, status: :unprocessable_entity
          end
          packet = task.quarterly_compliance_packet
          locking_filing_type = QuarterlyCompliancePacket::TASK_FILING_TYPES[task.task_type] ||
            (task.task_type == "schedule_b" ? "federal_941" : nil)
          if locking_filing_type
            active_original = PayrollFilingRecord.preferred_original_from(
              PayrollFilingRecord.where(
                company_id: packet.company_id,
                tax_year: packet.year,
                quarter: packet.quarter,
                filing_type: locking_filing_type
              ).originals.to_a
            )
            if active_original&.status == "accepted"
              error_message = if active_original.filing_amended?
                "Agency acceptance is recorded for #{active_original.display_name} and an amendment is already on record; make further changes through an amendment."
              else
                "Agency acceptance is recorded for #{active_original.display_name}; record a correction-needed filing event before changing preparation status or worksheet data."
              end
              return render json: {
                error: error_message,
                code: "accepted_filing_locked"
              }, status: :conflict
            end
          end
          updates = quarterly_compliance_task_params
          data_updates = updates.delete(:data)&.to_h || {}
          worksheet_keys = QuarterlyComplianceTask::FEDERAL_WORKSHEET_FIELDS
          data_updates.except!("reviewed_preparation", "final_line16_box")
          data_updates.except!(*worksheet_keys) unless task.task_type == "federal_941"
          task.assign_attributes(updates)
          data = task.data.merge(data_updates)
          if task.task_type == "federal_941" && !data_updates.key?("reconciles_to_line12") &&
              worksheet_keys.excluding("reconciles_to_line12").any? { |key| data[key] != task.data[key] }
            data["reconciles_to_line12"] = false
          end
          task.data = data
          if task.task_type == "federal_941" && task.status_in_database == "ready_to_file"
            if requested_status.blank? && (task.will_save_change_to_notes? || task.will_save_change_to_due_date? || task.will_save_change_to_data?)
              task.status = "needs_review"
            end
            task.assign_attributes(reviewed_by: nil, reviewed_at: nil) if task.status != "ready_to_file"
          end
          if requested_status == "ready_to_file"
            filing_gate = PayrollFilingResponsibilityGate.for_task(task)
            unless filing_gate.dig(:capabilities, :can_mark_filing_ready)
              return render json: {
                error: "Resolve payroll filing responsibility before marking this filing ready",
                filing_gate: filing_gate
              }, status: :unprocessable_entity
            end
          end
          reviewing_federal = task.task_type.in?(%w[federal_941 schedule_b]) && task.status == "ready_to_file"
          saving_worksheet = task.task_type == "federal_941" && (data_updates.keys & worksheet_keys).any?
          if reviewing_federal || saving_worksheet
            raise ActiveRecord::RecordInvalid.new(task) unless task.valid?

            preparation = QuarterlyCompliancePacketBuilder.new(packet.company, packet.year, packet.quarter,
              federal_task_data: task.task_type == "federal_941" ? task.data : nil).federal_filing_preparation
            if reviewing_federal
              error = task.federal_preparation_error(preparation)
              return render json: { error: error }, status: :unprocessable_entity if error

              task.assign_attributes(reviewed_by: current_user, reviewed_at: Time.current)
              task.data = task.data.merge("reviewed_preparation" => task.federal_review_snapshot(preparation))
            end
            if task.task_type == "federal_941"
              task.data = task.data.merge("final_line16_box" => preparation[:line16_box])
            end
          end
          task.save!
          render json: { task: task.workflow_payload }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Task not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def quarterly_compliance_packet_official_form_defaults
          report_data, error_response = build_quarterly_compliance_packet_data(official_form_941: params[:form_type].to_s == "form_941")
          return error_response if error_response

          render json: {
            data: quarterly_compliance_official_form_defaults(report_data, params[:form_type]),
            filing_gate: report_data[:filing_gate]
          }
        rescue OfficialPdfOverlay::TemplateUnavailableError, ArgumentError => e
          render_report_argument_error(e)
        end

        def quarterly_compliance_packet_official_form_preview
          send_quarterly_compliance_official_form_from_params!(disposition: "inline")
        end

        def quarterly_compliance_packet_official_form_download
          send_quarterly_compliance_official_form_from_params!(disposition: "attachment")
        end

        # GET /api/v1/admin/reports/w2_gu
        # Annual W-2GU summary data for filing preparation.
        # Params:
        #   year [Integer] – tax year (defaults to current year)
        def w2_gu
          report_data, error_response = build_w2_gu_report_data
          return error_response if error_response

          render json: { report: report_data }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # GET /api/v1/admin/reports/w2_gu_csv
        # Downloads W-2GU annual summary as CSV.
        # Params:
        #   year [Integer] – tax year (defaults to current year)
        def form_1099_pub1220
          download_1099_filing_file(pdf: false)
        end

        def form_1096_totals
          download_1099_filing_file(pdf: true)
        end

        def w2_gu_efw2
          download_wage_filing_file(pdf: false)
        end

        def w3ss_pdf
          download_wage_filing_file(pdf: true)
        end

        def w2_gu_csv
          report_data, error_response = build_w2_gu_report_data
          return error_response if error_response

          exporter = W2GuCsvExporter.new(report_data)
          send_data exporter.generate,
            filename: exporter.filename,
            type: "text/csv; charset=utf-8",
            disposition: "attachment"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # GET /api/v1/admin/reports/w2_gu_pdf
        # Downloads W-2GU annual summary as PDF.
        # Params:
        #   year [Integer] – tax year (defaults to current year)
        def w2_gu_pdf
          report_data, error_response = build_w2_gu_report_data
          return error_response if error_response

          generator = W2GuPdfGenerator.new(report_data, demo: current_company&.demo?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def w2_gu_xlsx
          report_data, error_response = build_w2_gu_report_data
          return error_response if error_response

          send_spreadsheet!(
            filename: W2GuCsvExporter.new(report_data).filename.sub(/\.csv\z/, ".xlsx"),
            sheets: w2_gu_sheets(report_data)
          )
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # GET /api/v1/admin/reports/w2_gu_employee_copies
        # Official IRS W-2GU Copies B and C for the year's W-2 employees, SSN
        # shown as XXX-XX-1234. Always a draft in a test or practice workspace.
        def w2_gu_employee_copies
          send_w2_gu_official_copies("employee")
        end

        # GET /api/v1/admin/reports/w2_gu_copy_1_drt
        # Official IRS W-2GU Copy 1 for Guam DRT, with full SSNs. Blocked in
        # practice workspaces by TestWorkspaceSafetyPolicy; a demo downloads it
        # for review like a live client.
        def w2_gu_copy_1_drt
          send_w2_gu_official_copies("drt")
        end

        # GET /api/v1/admin/reports/form_1099_nec_recipient_copies
        # Official IRS 1099-NEC Copy B for each contractor, TIN shown as its
        # last four digits. Always a draft in a practice workspace.
        def form_1099_nec_recipient_copies
          send_form_1099_official_copies("recipient")
        end

        # GET /api/v1/admin/reports/form_1099_nec_payer_record
        # The payer's record on the IRS Copy 1 page, with full TINs. Blocked in
        # practice workspaces by TestWorkspaceSafetyPolicy; allowed for a demo.
        def form_1099_nec_payer_record
          send_form_1099_official_copies("payer")
        end

        # GET /api/v1/admin/reports/form_1099_nec
        # Annual 1099-NEC summary for contractor filing preparation.
        def form_1099_nec
          year = parse_tax_year_param
          return if performed?

          company = Company.find(current_company_id)
          report = Form1099NecAggregator.new(company, year).generate
          render json: { report: report }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # GET /api/v1/admin/reports/form_1099_nec_pdf
        # Downloads 1099-NEC annual summary as PDF.
        def form_1099_nec_pdf
          year = parse_tax_year_param
          return if performed?

          company = Company.find(current_company_id)
          report = Form1099NecAggregator.new(company, year).generate
          generator = Form1099NecPdfGenerator.new(report, demo: company.demo?)
          send_data generator.generate,
            filename: "1099-NEC_#{company.name.parameterize}_#{year}.pdf",
            type: "application/pdf",
            disposition: "attachment"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def form_1099_nec_csv
          year = parse_tax_year_param
          return if performed?

          company = Company.find(current_company_id)
          report = Form1099NecAggregator.new(company, year).generate
          send_tabular_csv!(
            filename: "1099-NEC_#{company.name.parameterize}_#{year}.csv",
            sheet: form_1099_nec_sheets(report).first
          )
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def form_1099_nec_xlsx
          year = parse_tax_year_param
          return if performed?

          company = Company.find(current_company_id)
          report = Form1099NecAggregator.new(company, year).generate
          send_spreadsheet!(
            filename: "1099-NEC_#{company.name.parameterize}_#{year}.xlsx",
            sheets: form_1099_nec_sheets(report)
          )
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        # POST /api/v1/admin/reports/w2_gu_preflight
        # Runs preflight checks and persists filing readiness state for a given tax year.
        def w2_gu_preflight
          raw_year = params[:year]
          year = if raw_year.present?
            Integer(raw_year, exception: false)
          else
            PayrollBusinessClock.today.year
          end

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return render json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          company.with_lock do
            preflight = W2GuPreflightValidator.new(company: company, year: year).run
            filing = W2FilingReadiness.find_or_initialize_by(company_id: company.id, year: year)
            fingerprint = W2FilingInputsFingerprint.new(company: company, year: year).call
            apply_preflight_to_filing!(filing, preflight, update_preflight_run_at: true, fingerprint: fingerprint)
            filing.save!
            render json: {
              preflight: preflight,
              filing: filing_readiness_payload(filing, fingerprint: fingerprint),
              filing_gate: PayrollFilingResponsibilityGate.annual(company: company, tax_year: year)
            }
          end
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
          render json: { error: "Unable to persist W-2 preflight readiness state" }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/reports/w2_gu_filing_readiness
        # Returns persisted filing readiness state for the requested year (no side effects).
        def w2_gu_filing_readiness
          raw_year = params[:year]
          year = if raw_year.present?
            Integer(raw_year, exception: false)
          else
            PayrollBusinessClock.today.year
          end

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return render json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          filing = W2FilingReadiness.find_by(company_id: company.id, year: year)
          render json: {
            filing: filing ? filing_readiness_payload(filing) : nil,
            employee_completeness: FilingEmployeeCompleteness.for(W2GuFilingPopulation.employees(company: company, year: year)),
            filing_gate: PayrollFilingResponsibilityGate.annual(company: company, tax_year: year)
          }
        end

        # POST /api/v1/admin/reports/w2_gu_mark_ready
        # Marks a W-2 filing year as filing-ready if no blocking findings remain.
        def w2_gu_mark_ready
          raw_year = params[:year]
          year = if raw_year.present?
            Integer(raw_year, exception: false)
          else
            PayrollBusinessClock.today.year
          end

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return render json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          company.with_lock do
            revalidate_current_company_write_access!(company: company, capability: :manage_client_administration)
            filing = W2FilingReadiness.find_by(company_id: company.id, year: year)
            unless filing
              return render json: { error: "Run W-2 preflight before marking filing ready" }, status: :unprocessable_entity
            end

            fingerprint = W2FilingInputsFingerprint.new(company: company, year: year).call
            filing_gate = PayrollFilingResponsibilityGate.annual(company: company, tax_year: year)
            fresh_preflight = W2GuPreflightValidator.new(company: company, year: year).run
            unless filing_gate.dig(:capabilities, :all_filing_ready_exports_allowed)
              return render json: {
                error: "Resolve payroll filing responsibility before marking W-2GU filing ready",
                filing: filing_readiness_payload(filing, fingerprint: fingerprint), filing_gate: filing_gate
              }, status: :unprocessable_entity
            end

            if fresh_preflight[:blocking_count].positive?
              apply_preflight_to_filing!(filing, fresh_preflight, update_preflight_run_at: false, fingerprint: fingerprint)
              filing.save!
              return render json: {
                error: "Cannot mark filing ready with blocking findings",
                filing: filing_readiness_payload(filing, fingerprint: fingerprint),
                revalidation: revalidation_payload(fresh_preflight)
              }, status: :unprocessable_entity
            end

            if YearEnd::Checklist.applies_to?(year)
              # The clients list shows Ready only at the revision this gate checked.
              year_end_revision = YearEnd::InputRevision.for(company.id, year)[company.id]
              year_end_blockers = begin
                YearEnd::Checklist.new(company: company, year: year, user: current_user).w2_mark_ready_blockers
              rescue StandardError
                YearEnd::ReadyCheck.clear(company.id, year)
                raise
              end
              if year_end_blockers.any?
                YearEnd::ReadyCheck.clear(company.id, year)
                return render json: {
                  error: "Finish the #{year} year-end checklist before marking W-2GU filing ready",
                  year_end_blockers: year_end_blockers,
                  filing: filing_readiness_payload(filing, fingerprint: fingerprint), filing_gate: filing_gate
                }, status: :unprocessable_entity
              end

              # The stored fingerprint must describe the inputs the checklist
              # just evaluated. A write that skipped the company lock while
              # it ran changes the fingerprint or the checklist's input
              # revision (which also covers inputs outside the W-2 fingerprint,
              # such as employer tax), so nothing is marked. Read uncached: the
              # request query cache would replay the first reads.
              current, current_revision = ActiveRecord::Base.uncached do
                [ W2FilingInputsFingerprint.new(company: company, year: year).call, YearEnd::InputRevision.for(company.id, year)[company.id] ]
              end
              unless current == fingerprint && current_revision == year_end_revision
                return render json: {
                  error: "W-2 filing inputs changed while the year-end checklist was checked. Run preflight again, then mark it ready.",
                  filing: filing_readiness_payload(filing, fingerprint: fingerprint), filing_gate: filing_gate
                }, status: :conflict
              end
            end

            unless filing.preflight_current?(fingerprint) &&
                (params[:preflight_fingerprint].blank? || params[:preflight_fingerprint] == fingerprint)
              return render json: {
                error: "W-2 filing inputs changed. Run preflight again, review the current report, then explicitly mark it ready.",
                filing: filing_readiness_payload(filing, fingerprint: fingerprint), filing_gate: filing_gate
              }, status: :conflict
            end
            if filing.current?(fingerprint)
              if year_end_revision
                YearEnd::ReadyCheck.record(company.id, year, year_end_revision)
                YearEnd::EfileCheck.signed_off(company.id, year, year_end_revision, filing)
              end
              return render json: { filing: filing_readiness_payload(filing, fingerprint: fingerprint), filing_gate: filing_gate }
            end

            filing.status = "filing_ready"
            filing.ready_fingerprint = fingerprint
            filing.marked_ready_at = Time.current
            filing.marked_ready_by_id = current_user&.id
            filing.notes = params.key?(:notes) ? params[:notes].presence : filing.notes
            filing.attestation_history += [ {
              "source_fingerprint" => fingerprint, "marked_ready_at" => filing.marked_ready_at.iso8601,
              "marked_ready_by_id" => filing.marked_ready_by_id, "notes" => filing.notes
            } ]
            filing.save!
            PortalNotifications.w2_ready_to_post!(filing, actor: current_user)
            if year_end_revision
              YearEnd::ReadyCheck.record(company.id, year, year_end_revision)
              YearEnd::EfileCheck.signed_off(company.id, year, year_end_revision, filing)
            end
            render json: {
              filing: filing_readiness_payload(filing, fingerprint: fingerprint),
              revalidation: revalidation_payload(fresh_preflight), filing_gate: filing_gate
            }
          end
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid
          render json: { error: "Unable to persist W-2 filing readiness state" }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/reports/payroll_summary_by_employee_pdf
        def payroll_summary_by_employee_pdf
          pp = find_pay_period_for_report
          return unless pp

          generator = PayrollSummaryByEmployeePdfGenerator.new(pp, client_view: client_report_view?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def payroll_summary_by_employee_xlsx
          pp = find_pay_period_for_report
          return unless pp

          report_data = build_pay_period_payroll_items_report(pp)
          send_spreadsheet!(
            filename: "payroll_summary_by_employee_#{pp.start_date}_to_#{pp.end_date}.xlsx",
            sheets: payroll_summary_by_employee_sheets(report_data, pp)
          )
        end

        # GET /api/v1/admin/reports/deductions_contributions_pdf
        def deductions_contributions_pdf
          pp = find_pay_period_for_report
          return unless pp

          generator = DeductionsContributionsReportPdfGenerator.new(pp, client_view: client_report_view?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def deductions_contributions_xlsx
          pp = find_pay_period_for_report
          return unless pp

          send_spreadsheet!(
            filename: "deductions_contributions_#{pp.start_date}_to_#{pp.end_date}.xlsx",
            sheets: deductions_contributions_sheets(pp)
          )
        end

        # GET /api/v1/admin/reports/paycheck_history_pdf
        def paycheck_history_pdf
          pp = find_pay_period_for_report
          return unless pp

          generator = PaycheckHistoryPdfGenerator.new(pp, client_view: client_report_view?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def paycheck_history_xlsx
          pp = find_pay_period_for_report
          return unless pp

          send_spreadsheet!(
            filename: "paycheck_history_#{pp.start_date}_to_#{pp.end_date}.xlsx",
            sheets: paycheck_history_sheets(pp)
          )
        end

        # GET /api/v1/admin/reports/retirement_plans_pdf
        def retirement_plans_pdf
          pp = find_pay_period_for_report
          return unless pp

          generator = RetirementPlansReportPdfGenerator.new(pp, client_view: client_report_view?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def retirement_plans_xlsx
          pp = find_pay_period_for_report
          return unless pp

          send_spreadsheet!(
            filename: "retirement_plans_report_#{pp.start_date}_to_#{pp.end_date}.xlsx",
            sheets: retirement_plans_sheets(pp)
          )
        end

        # GET /api/v1/admin/reports/installment_loans_pdf
        def installment_loans_pdf
          return if params[:pay_period_id].present? && !find_pay_period_for_report(drawn: false)

          company = Company.find(current_company_id)
          as_of = parse_optional_iso_date(params[:as_of_date], param_name: "as_of_date")
          return if performed?

          generator = InstallmentLoanReportPdfGenerator.new(company, as_of_date: as_of, pay_period_scope: loan_report_pay_periods)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def installment_loans_xlsx
          return if params[:pay_period_id].present? && !find_pay_period_for_report(drawn: false)

          company = Company.find(current_company_id)
          as_of = parse_optional_iso_date(params[:as_of_date], param_name: "as_of_date")
          return if performed?

          send_spreadsheet!(
            filename: "employee_installment_loans_#{as_of || PayrollBusinessClock.today}.xlsx",
            sheets: installment_loans_sheets(company, as_of_date: as_of)
          )
        end

        # GET /api/v1/admin/reports/saved_documents
        # When the transmittal and check sign-off sheet were last saved, for the
        # report panel's labels. It carries no report contents, so loading the
        # panel is not recorded as anyone viewing a report.
        def saved_documents
          pp = find_pay_period_for_report
          return unless pp

          transmittal = pp.transmittal
          signoff = CheckSignoffSheet.find_by(pay_period_id: pp.id)
          render json: {
            transmittal: transmittal && { generated_at: transmittal.generated_at&.iso8601 },
            check_signoff: signoff && { generated_at: signoff.generated_at&.iso8601 }
          }
        end

        # GET /api/v1/admin/reports/transmittal_preview
        def transmittal_preview
          pp = find_pay_period_for_report
          return unless pp

          items = pp.payroll_items.financially_reportable.reportable
          saved = pp.transmittal
          live_check_numbers = items.not_voided.where.not(check_number: nil).pluck(:check_number).map(&:to_s).sort_by { |number| [ number.match?(/\A\d+\z/) ? 0 : 1, number.to_i, number ] }
          check_numbers = saved&.payroll_check_numbers.nil? ? live_check_numbers : Array(saved&.payroll_check_numbers)
          # The same checks the transmittal PDF lists (TransmittalLogPdfGenerator):
          # a paper draft with no number isn't handed over, so it isn't offered here;
          # neither is a check recorded through the paper-check catch-up.
          ne_checks = pp.non_employee_checks.active.without_unnumbered_drafts.without_catch_ups.order(:id)

          total_fit  = items.sum { |item| item.total_income_tax_withheld }
          emp_ss     = items.sum(:social_security_tax)
          er_ss      = items.sum(:employer_social_security_tax)
          emp_med    = items.sum(:medicare_tax)
          er_med     = items.sum(:employer_medicare_tax)
          total_fica = emp_ss + er_ss + emp_med + er_med

          render json: {
            payroll_checks: {
              count: check_numbers.size,
              first: check_numbers.first,
              last: check_numbers.last,
              numbers: check_numbers,
              ranges: CheckNumberRangeFormatter.format(check_numbers)
            },
            non_employee_checks: ne_checks.map { |c|
              {
                id: c.id,
                check_number: c.check_number,
                # Listed with a blank number that can't be overridden.
                paid_without_number: c.paid_without_number?,
                payable_to: c.payable_to,
                amount: c.amount.to_f,
                check_type: c.check_type,
                memo: c.memo,
                description: c.description
              }
            },
            tax_totals: {
              fit: total_fit.to_f,
              employee_ss: emp_ss.to_f,
              employer_ss: er_ss.to_f,
              employee_medicare: emp_med.to_f,
              employer_medicare: er_med.to_f,
              total_fica: total_fica.to_f,
              total_drt_deposit: total_fit.to_f
            },
            saved_transmittal: saved ? {
              preparer_name: saved.preparer_name,
              notes: resolved_transmittal_notes(pp, saved.notes),
              report_list: saved.report_list,
              transmittal_date: saved.transmittal_date&.iso8601,
              check_number_first: saved.check_number_first,
              check_number_last: saved.check_number_last,
              payroll_check_numbers: saved.payroll_check_numbers,
              non_employee_check_numbers: saved.non_employee_check_numbers,
              custom_entries: saved.custom_entries || [],
              generated_at: saved.generated_at&.iso8601,
              updated_by_id: saved.updated_by_id,
              created_at: saved.created_at.iso8601,
              updated_at: saved.updated_at.iso8601
            } : nil
          }
        end

        # GET /api/v1/admin/reports/transmittal_log_pdf
        def transmittal_log_pdf
          pp = find_pay_period_for_report
          return unless pp

          options = transmittal_options
          return if performed?

          options = resolve_transmittal_defaults(pp, options)
          save_transmittal_state!(pp, options)
          generator = TransmittalLogPdfGenerator.new(pp, options)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        # GET /api/v1/admin/reports/full_print_package_pdf
        # Combines all reports for a pay period into a single PDF download
        def full_print_package_pdf
          pp = find_pay_period_for_report
          return unless pp

          pdf = CombinePDF.new
          company = pp.company
          t_options = transmittal_options
          return if performed?

          t_options = resolve_transmittal_defaults(pp, t_options)
          # This cover describes the reports actually attached by this endpoint.
          t_options[:report_list] = TransmittalLogPdfGenerator::REPORT_LIST
          save_transmittal_state!(pp, t_options)

          generators = [
            TransmittalLogPdfGenerator.new(pp, t_options),
            PayrollSummaryByEmployeePdfGenerator.new(pp),
            DeductionsContributionsReportPdfGenerator.new(pp),
            PaycheckHistoryPdfGenerator.new(pp),
            RetirementPlansReportPdfGenerator.new(pp),
            InstallmentLoanReportPdfGenerator.new(company, as_of_date: pp.pay_date)
          ]

          generators.each do |gen|
            individual_pdf = CombinePDF.parse(gen.generate)
            pdf << individual_pdf
          end

          send_data pdf.to_pdf,
            filename: "print_package_#{pp.start_date}_to_#{pp.end_date}.pdf",
            type: "application/pdf",
            disposition: "attachment"
        rescue StandardError => e
          render_report_argument_error(e, fallback: "Could not generate the full print package.")
        end

        # POST /api/v1/admin/reports/check_signoff_sheet
        def check_signoff_sheet
          pp = find_pay_period_for_report
          return unless pp

          custom_entries, notes = resolve_signoff_params(pp)
          save_signoff_state!(pp, custom_entries, notes) if params[:entries].present?

          generator = CheckSignoffSheetGenerator.new(pp, notes: notes, custom_entries: custom_entries, preview: preview_download?)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            disposition: "attachment"
        end

        # POST /api/v1/admin/reports/check_signoff_pdf
        def check_signoff_pdf
          pp = find_pay_period_for_report
          return unless pp

          custom_entries, notes = resolve_signoff_params(pp)
          save_signoff_state!(pp, custom_entries, notes) if params[:entries].present?

          generator = CheckSignoffPdfGenerator.new(pp, notes: notes, custom_entries: custom_entries)
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "inline"
        end

        # GET /api/v1/admin/reports/check_signoff_preview
        def check_signoff_preview
          pp = find_pay_period_for_report
          return unless pp

          saved = CheckSignoffSheet.find_by(pay_period_id: pp.id)

          items = pp.payroll_items
            .not_voided.reportable
            .joins("INNER JOIN employees ON employees.id = payroll_items.employee_id")
            .select("payroll_items.id, payroll_items.employee_id, payroll_items.check_number, employees.first_name, employees.last_name")
            .order(Arel.sql("LOWER(employees.last_name), LOWER(employees.first_name), payroll_items.id"))

          payroll_entries = items.map { |item|
            {
              id: item.id,
              employee_id: item.employee_id,
              name: "#{item.last_name}, #{item.first_name}",
              check_number: item.check_number.presence || ""
            }
          }

          render json: {
            company_name: pp.company.name,
            period_start: pp.start_date,
            period_end: pp.end_date,
            entries: payroll_entries,
            saved_signoff: saved ? {
              entries: saved.entries,
              notes: saved.notes,
              generated_at: saved.generated_at,
              updated_at: saved.updated_at
            } : nil
          }
        end

        # GET /api/v1/admin/reports/ytd_summary
        # Payroll summary for all employees. The legacy route name remains for
        # compatibility; callers may request either a calendar year or an exact
        # pay-date range.
        def ytd_summary
          render json: { report: build_period_summary_report(payroll_reporting_period) }
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def ytd_summary_xlsx
          period = payroll_reporting_period
          report = build_period_summary_report(period)

          send_spreadsheet!(
            filename: "#{report.dig(:meta, :provisional) ? 'test_only_' : ''}payroll_summary_#{period.filename_token}#{period_summary_visibility_suffix}.xlsx",
            sheets: ytd_summary_sheets(report)
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def ytd_summary_pdf
          period = payroll_reporting_period
          report = build_period_summary_report(period)
          send_tabular_pdf!(
            title: report.dig(:meta, :provisional) ? "TEST ONLY — Payroll Summary by Pay Date" : "Payroll Summary by Pay Date",
            subtitle: "#{report.dig(:meta, :company_name)} — #{period.label}#{report.dig(:meta, :provisional) ? ' — calculated, not paid' : ''}",
            filename: "#{report.dig(:meta, :provisional) ? 'test_only_' : ''}payroll_summary_#{period.filename_token}#{period_summary_visibility_suffix}.pdf",
            sheets: ytd_summary_pdf_sheets(report).each_with_index.map do |sheet, index|
              index.zero? ? sheet.merge(pdf_frozen_columns: 3, pdf_max_columns: 9) : sheet
            end
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def ytd_summary_csv
          period = payroll_reporting_period
          report = build_period_summary_report(period)
          send_tabular_csv!(
            filename: "#{report.dig(:meta, :provisional) ? 'test_only_' : ''}payroll_summary_#{period.filename_token}#{period_summary_visibility_suffix}.csv",
            sheet: ytd_summary_sheets(report).first
          )
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def annual_payroll_summary
          # current_year picks "this year" by the payroll business clock, as the home page does.
          render json: { report: build_annual_payroll_summary, current_year: PayrollBusinessClock.today.year }
        end

        def annual_payroll_summary_xlsx
          report = build_annual_payroll_summary
          send_spreadsheet!(
            filename: "annual_payroll_summary.xlsx",
            sheets: annual_payroll_summary_sheets(report)
          )
        end

        def annual_payroll_summary_pdf
          report = build_annual_payroll_summary
          send_tabular_pdf!(
            title: "Annual Payroll Totals",
            subtitle: "#{report.dig(:meta, :company_name)} — all available payroll years",
            filename: "annual_payroll_summary.pdf",
            sheets: annual_payroll_summary_pdf_sheets(report)
          )
        end

        def annual_payroll_summary_csv
          report = build_annual_payroll_summary
          send_tabular_csv!(
            filename: "annual_payroll_summary.csv",
            sheet: annual_payroll_summary_sheets(report).first
          )
        end

        private

        def pause_persisted_reports
          render_write_maintenance if WriteMaintenance.enabled?
        end

        def render_report_argument_error(error, fallback: DEFAULT_REPORT_ERROR_MESSAGE)
          case error
          when PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError
            render_component_history_error(error)
          when Efw2W2GuGenerator::InvalidFile, Form1099Pub1220Generator::InvalidFile
            render json: { error: error.message, problems: error.problems }, status: :unprocessable_entity
          when FilingValidationError
            render json: { error: error.message, problems: [ error.message ] }, status: :unprocessable_entity
          when HistoricalPayrollFilingSource::BridgeValidationError
            render json: {
              error: error.message,
              code: error.code,
              historical_import_batch_ids: error.historical_import_batch_ids
            }, status: :unprocessable_entity
          when ReportValidationError, PayrollReportingPeriod::InvalidPeriod, Form941GuAggregator::MissingWageBase, W2GuAggregator::MissingWageBase,
            PdfUnicodeFont::UnprintableName, OfficialPdfOverlay::TemplateUnavailableError
            render json: { error: error.message }, status: :unprocessable_entity
          else
            Rails.logger.error("Report #{action_name} for company #{current_company_id}: #{error.class}")
            Rails.error.report(error, handled: true, context: { company_id: current_company_id, report: action_name })
            render json: { error: fallback || DEFAULT_REPORT_ERROR_MESSAGE }, status: :unprocessable_entity
          end
        end

        def render_component_history_error(error)
          Rails.logger.warn("Report #{action_name} for company #{current_company_id}: #{error.class}: #{error.message}")
          Rails.error.report(error, handled: true, context: { company_id: current_company_id, report: action_name })
          render json: { error: "This report is unavailable until the payroll details are reviewed." }, status: :unprocessable_entity
        end

        # Report routes use several target contracts, including pay_period_id
        # and pay_run_key. Builders retain the resolved target so document
        # access stays understandable without trusting a raw numeric :id. Only
        # the run a report was drawn from is its target: a date-range report
        # ignores pay_period_id, so the request can't name one for it.
        def audit_record
          @audit_report_record
        end

        def audit_record_metadata(record)
          return {} unless %w[document_access export].include?(audit_event_category)

          action_key = action_name.to_s
          format = {
            "application/pdf" => "PDF",
            "text/csv" => "CSV",
            "text/plain" => "TXT",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" => "XLSX"
          }[response.media_type]
          format ||= %w[pdf csv xlsx ascii].find { |candidate| action_key.end_with?("_#{candidate}") }&.upcase
          report_key = action_key.sub(/_(pdf|csv|xlsx|ascii)\z/, "").sub(/_preview\z/, "").sub(/_print\z/, "")
          disposition = response.headers["Content-Disposition"].to_s
          access_type = if disposition.match?(/attachment/i)
            "download"
          elsif action_key.include?("preview")
            "preview"
          else
            "view"
          end
          pay_period_id = record.id if record.is_a?(PayPeriod)
          target_key = @audit_report_target_key.presence || ("native:#{pay_period_id}" if pay_period_id)
          period_subject = @audit_report_period_subject.presence || AuditRecordSnapshot.subject_name(record)

          {
            report_key: report_key,
            report_format: format,
            access_type: access_type,
            report_target_key: target_key,
            report_period_subject: period_subject,
            pay_period_id: pay_period_id,
            PrintHistory::RUN_DRAWN => (true if pay_period_id)
          }.compact
        end

        def remember_audit_report_target!(report, record: nil)
          pay_period = report.fetch(:pay_period)
          @audit_report_record = record
          @audit_report_target_key = pay_period.fetch(:key)
          @audit_report_period_subject = [ pay_period[:start_date], pay_period[:end_date] ]
            .map { |date| date&.to_date&.strftime("%b %-d, %Y") }
            .compact
            .join(" – ")
        end

        YTD_SORT_FIELDS = %w[
          name employment_type status gross_pay withholding_tax social_security_tax
          medicare_tax retirement total_deductions custom_earnings_total custom_deductions_total net_pay
        ].freeze

        def filtered_ytd_employees
          employees = Employee.where(company_id: current_company_id)
                              .includes(:employee_ytd_totals)

          employees = employees.where(employment_type: params[:employment_type]) if params[:employment_type].present?
          employees = employees.where(status: params[:status]) if params[:status].present?

          if params[:search].present?
            query = "%#{ActiveRecord::Base.sanitize_sql_like(params[:search].to_s.strip)}%"
            employees = employees.where(
              "first_name ILIKE :query OR last_name ILIKE :query OR CONCAT(first_name, ' ', last_name) ILIKE :query",
              query: query
            )
          end

          employees.order(:last_name, :first_name)
        end

        def sort_ytd_rows(rows)
          sort_by = YTD_SORT_FIELDS.include?(params[:sort_by].to_s) ? params[:sort_by].to_s : "name"
          direction = params[:sort_direction].to_s == "desc" ? "desc" : "asc"

          sorted = rows.sort_by do |row|
            case sort_by
            when "name"
              [ row[:last_name].to_s.downcase, row[:first_name].to_s.downcase ]
            when "employment_type", "status"
              [ row[sort_by.to_sym].to_s.downcase, row[:last_name].to_s.downcase, row[:first_name].to_s.downcase ]
            else
              [ row[sort_by.to_sym].to_d, row[:last_name].to_s.downcase, row[:first_name].to_s.downcase ]
            end
          end

          direction == "desc" ? sorted.reverse : sorted
        end

        def include_zero_pay_employees?
          !params.key?(:include_zero_pay) || ActiveModel::Type::Boolean.new.cast(params[:include_zero_pay])
        end

        def period_summary_visibility_suffix
          include_zero_pay_employees? ? "" : "_exclude_zero_pay"
        end

        def active_zero_pay_employee?(row)
          row[:status] == "active" && row[:gross_pay].to_d.zero? && row[:net_pay].to_d.zero?
        end

        def transmittal_options
          opts = {}
          opts[:preparer_name] = params[:preparer_name] if params[:preparer_name].present?
          opts[:notes] = Array(params[:notes]) if params.key?(:notes)
          opts[:report_list] = Array(params[:report_list]) if params.key?(:report_list)
          if params[:transmittal_date].present?
            opts[:transmittal_date] = parse_optional_iso_date(params[:transmittal_date], param_name: "transmittal_date")
            return opts if performed?
          end
          if params.key?(:payroll_check_numbers)
            opts[:payroll_check_numbers] = Array(params[:payroll_check_numbers]).map(&:to_s).map(&:strip).reject(&:blank?)
          end
          opts[:check_number_first] = params[:check_number_first] if params[:check_number_first].present?
          opts[:check_number_last] = params[:check_number_last] if params[:check_number_last].present?
          if params.key?(:non_employee_check_numbers)
            opts[:non_employee_check_numbers] = (params[:non_employee_check_numbers]&.to_unsafe_h || {}).transform_keys(&:to_i)
          end
          if params.key?(:custom_entries)
            opts[:custom_entries] = Array(params[:custom_entries]).map { |e| e.permit(:title, details: []).to_h }
          end
          opts
        end

        def resolve_transmittal_defaults(pay_period, options)
          transmittal = pay_period.transmittal
          options = options.dup
          # Omitted fields reuse the saved cover; explicit empty arrays clear edits.
          %i[preparer_name notes report_list check_number_first check_number_last non_employee_check_numbers custom_entries].each do |key|
            next if options.key?(key) || transmittal.nil?

            saved_value = transmittal.public_send(key)
            options[key] = saved_value unless saved_value.nil?
          end
          if options[:non_employee_check_numbers]
            options[:non_employee_check_numbers] = options[:non_employee_check_numbers].transform_keys(&:to_i)
          end
          options[:notes] = if options.key?(:notes)
            resolved_transmittal_notes(pay_period, options[:notes])
          else
            TransmittalLogPdfGenerator.default_notes(pay_period)
          end
          options[:report_list] = TransmittalLogPdfGenerator::REPORT_LIST unless options.key?(:report_list)
          options[:transmittal_date] = if options.key?(:transmittal_date)
            options[:transmittal_date]
          else
            transmittal&.transmittal_date || Date.current
          end
          options[:payroll_check_numbers] = if options.key?(:payroll_check_numbers)
            options[:payroll_check_numbers]
          else
            transmittal&.payroll_check_numbers.nil? ? pay_period.payroll_items.not_voided.reportable.where.not(check_number: nil).pluck(:check_number).map(&:to_s).sort_by { |number| [ number.match?(/\A\d+\z/) ? 0 : 1, number.to_i, number ] } : Array(transmittal.payroll_check_numbers)
          end
          options
        end

        def resolved_transmittal_notes(pay_period, notes)
          # Upgrade only an exact match for the old app-generated defaults.
          # Custom wording, amounts, extra notes, and deliberately empty lists stay intact.
          return notes if notes.blank?

          generated_variants = [
            TransmittalLogPdfGenerator.default_notes(pay_period, include_additional: false, legacy_label: true),
            TransmittalLogPdfGenerator.default_notes(pay_period, legacy_label: true)
          ]
          generated_variants.include?(notes) ? TransmittalLogPdfGenerator.default_notes(pay_period) : notes
        end

        def save_transmittal_state!(pay_period, options)
          transmittal = pay_period.transmittal || pay_period.build_transmittal(
            company_id: pay_period.company_id,
            created_by_id: current_user&.id
          )
          transmittal.assign_attributes(
            preparer_name: options[:preparer_name],
            transmittal_date: options.key?(:transmittal_date) ? options[:transmittal_date] : (transmittal.transmittal_date || Date.current),
            notes: options[:notes] || [],
            report_list: options.key?(:report_list) ? options[:report_list] : [],
            payroll_check_numbers: options.key?(:payroll_check_numbers) ? options[:payroll_check_numbers] : transmittal.payroll_check_numbers,
            check_number_first: options[:check_number_first],
            check_number_last: options[:check_number_last],
            non_employee_check_numbers: options[:non_employee_check_numbers] || {},
            custom_entries: options[:custom_entries] || [],
            generated_at: Time.current,
            updated_by_id: current_user&.id
          )
          transmittal.save!
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
          Rails.logger.warn("[Transmittal] Failed to save state for pay_period=#{pay_period.id}: #{e.message}")
        end

        def resolve_signoff_params(pay_period)
          if params[:entries].present?
            entries = Array(params[:entries]).map { |e| e.permit(:name, :check_number).to_h }
            notes = params[:notes].present? ? Array(params[:notes]) : []
          else
            saved = CheckSignoffSheet.find_by(pay_period_id: pay_period.id)
            if saved
              entries = saved.entries.map { |e| e.stringify_keys }
              notes = saved.notes || []
            else
              entries = nil
              notes = []
            end
          end
          [ entries, notes ]
        end

        def save_signoff_state!(pay_period, entries, notes)
          sheet = CheckSignoffSheet.find_or_initialize_by(pay_period_id: pay_period.id)
          sheet.assign_attributes(
            company_id: pay_period.company_id,
            entries: entries || [],
            notes: notes || [],
            generated_at: Time.current,
            updated_by_id: current_user&.id
          )
          sheet.save!
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
          Rails.logger.warn("[CheckSignoffSheet] Failed to save state for pay_period=#{pay_period.id}: #{e.message}")
        end

        # drawn: false when the report only checks the run and shows every loan.
        def find_pay_period_for_report(drawn: true)
          pay_period_id = params[:pay_period_id]
          if pay_period_id.blank?
            render json: { error: "pay_period_id is required" }, status: :unprocessable_entity
            return nil
          end

          pp = PayPeriod.find_by(id: pay_period_id)
          unless pp && pp.company_id == current_company_id
            render json: { error: "Pay period not found" }, status: :not_found
            return nil
          end

          if pp.paid_prior_provider_source?
            render json: { error: "Prior-provider source payroll is already paid history; use its historical record instead of live payroll reports" }, status: :unprocessable_entity
            return nil
          end

          @download_pay_period = pp
          @audit_report_record = pp if drawn
          pp
        end

        # Shared data builder for payroll register (JSON + CSV + PDF).
        # Returns [report_data, nil] on success or [nil, rendered_response] on error.
        # pay_run_key accepts native:<id> or imported:<id>. pay_period_id remains
        # supported for older native-payroll clients.
        def build_payroll_register_data(raw_key_override = nil)
          raw_key = raw_key_override.presence || params[:pay_run_key].presence
          raw_key ||= "native:#{params[:pay_period_id]}" if params[:pay_period_id].present?

          if raw_key.blank?
            return [ nil, render(json: { error: "pay_period_id is required" }, status: :unprocessable_entity) ]
          end

          match = raw_key.to_s.match(/\A(native|imported):(\d+)\z/)
          unless match
            return [ nil, render(json: { error: "pay_run_key must use native:<id> or imported:<id>" }, status: :unprocessable_entity) ]
          end

          source_type = match[1]
          record_id = match[2].to_i
          if source_type == "imported"
            report = ImportedPayrollRegister.new(
              company_id: current_company_id,
              historical_pay_period_id: record_id
            ).call
            report[:register_review] = PayrollRegisterReconciliation.review_rows(report)
            remember_audit_report_target!(report)
            return [ report, nil ]
          end

          pay_period = PayPeriod.find_by(id: record_id, company_id: current_company_id)

          # Calculated and approved periods remain available from the pay-period
          # review screen, but drafts and voided runs cannot be exported as a
          # payroll register even when someone supplies a native key directly.
          unless pay_period && !pay_period.draft? && !pay_period.voided?
            return [ nil, render(json: { error: "Pay period not found" }, status: :not_found) ]
          end
          if pay_period.paid_prior_provider_source?
            return [ nil, render(json: { error: "The previous provider already paid this payroll; use its recorded history instead of a live payroll register" }, status: :unprocessable_entity) ]
          end

          @download_pay_period = pay_period
          @audit_report_record = pay_period
          @audit_report_target_key = "native:#{pay_period.id}"
          @audit_report_period_subject = AuditRecordSnapshot.subject_name(pay_period)

          [ native_payroll_register_report(pay_period), nil ]
        rescue ActiveRecord::RecordNotFound
          [ nil, render(json: { error: "Pay period not found" }, status: :not_found) ]
        end

        def native_payroll_register_report(pay_period)
          items = sorted_payroll_items(
            pay_period.payroll_items.financially_reportable.reportable.includes(
              :payroll_item_earnings,
              { payroll_item_field_entries: :payroll_field_definition },
              { payroll_item_deductions: :deduction_type, employee: :department }
            )
          )
          contractor_items, w2_items = items.partition { |item| item.employment_type == "contractor" }

          company = pay_period.company
          simple_register_enabled = !client_report_view? && company.simple_payroll_register_enabled?
          intake_tip_components = simple_register_enabled ? intake_tip_components_by_item_id(items) : {}
          meta = report_meta(company, :payroll_register)
          source_statement = if company.practice_copy?
            if client_report_view?
              meta[:payroll_status_note]
            else
              "TEST ONLY — calculated rehearsal payroll, not committed or paid. Values may change if recalculated."
            end
          else
            "This payroll was calculated in Cornerstone. Committed payroll is an immutable payroll record."
          end
          meta = meta.slice(:company_name, :generated_at) if client_report_view?
          report_data = {
            type: "payroll_register",
            meta: meta,
            source: {
              system: "cornerstone",
              label: company.practice_copy? ? "Cornerstone test payroll" : "Cornerstone",
              locked: client_report_view? ? pay_period.client_finished? : pay_period.committed?,
              statement: source_statement
            },
            pay_period: {
              id: pay_period.id,
              start_date: pay_period.start_date,
              end_date: pay_period.end_date,
              pay_date: pay_period.pay_date,
              status: pay_period.status
            },
            summary: payroll_register_summary(w2_items, contractor_items),
            employees: w2_items.map { |item| payroll_item_detail(item, fallback_tip_components: intake_tip_components[item.id]) },
            contractors: contractor_items.map { |item| payroll_item_detail(item, fallback_tip_components: intake_tip_components[item.id]) }
          }
          if pay_period.payroll_review_packages.current.exists?(approval_method: "cornerstone_override", status: "approved")
            report_data[:pay_period][:approval_marker] = "Override"
          end
          if client_report_view?
            %i[employees contractors].each do |key|
              report_data[key].each { |row| row.delete(:check_number) }
            end
          end
          report_data[:register_review] = PayrollRegisterReconciliation.review_rows(report_data)
          return report_data if client_report_view?

          adjustment_disclosure = PayrollAdjustmentDisclosure.new(items)
          report_data[:pay_period].merge!(key: "native:#{pay_period.id}", record_type: "native")
          report_data.merge!(
            review_warnings: report_component_review_warnings(items),
            simple_payroll_register_enabled: simple_register_enabled,
            lifecycle: pay_period_lifecycle_report(pay_period),
            payroll_adjustments: {
              totals: adjustment_disclosure.totals,
              entries: adjustment_disclosure.rows,
              treatment_totals: adjustment_disclosure.treatment_totals
            }
          )
          report_data[:simple_register] = simple_payroll_register_payload(report_data) if simple_register_enabled
          report_data
        end

        def payroll_register_summary(w2_items, contractor_items)
          retirement_totals = payroll_summary_retirement_totals(w2_items)
          field_totals = PayrollFieldDisclosure.new(w2_items).treatment_totals
          {
            employee_count: w2_items.size,
            contractor_count: contractor_items.size,
            # As in ytd_summary: total_hours is combined hours, worked_hours regular hours.
            total_hours: w2_items.sum(0.to_d, &:combined_hours).to_f,
            worked_hours: w2_items.sum(0.to_d) { |item| item.hours_worked.to_d }.to_f,
            combined_hours: w2_items.sum(0.to_d, &:combined_hours).to_f,
            total_overtime_hours: w2_items.sum(0.to_d) { |item| item.overtime_hours.to_d }.to_f,
            total_gross: w2_items.sum { |item| item.gross_pay.to_d },
            total_non_taxable_additions: w2_items.sum(0.to_d) { |item| non_taxable_additions_total(item) },
            total_reported_tips: w2_items.sum { |item| item.reported_tips.to_d },
            total_tips_paid_out: w2_items.sum { |item| item.tips_paid_out.to_d },
            total_bonus: w2_items.sum { |item| item.bonus.to_d },
            total_non_taxable_pay: w2_items.sum { |item| item.non_taxable_pay.to_d },
            total_custom_earnings: w2_items.sum(0.to_d) { |item| custom_payroll_amount_total(item.custom_earnings) }.to_f,
            total_custom_deductions: w2_items.sum(0.to_d) { |item| custom_payroll_amount_total(item.custom_deductions) }.to_f,
            total_payroll_adjustment_taxable_additions: w2_items.sum { |item| item.taxable_payroll_adjustments_total.to_d },
            total_payroll_adjustment_non_taxable_additions: w2_items.sum { |item| item.non_taxable_payroll_adjustments_total.to_d },
            total_payroll_adjustment_pre_tax_deductions: w2_items.sum { |item| item.pre_tax_payroll_adjustments_total.to_d },
            total_payroll_adjustment_post_tax_deductions: w2_items.sum { |item| item.post_tax_payroll_adjustments_total.to_d },
            total_payroll_field_taxable_additions: field_totals.fetch("taxable_addition").to_f,
            total_payroll_field_non_taxable_additions: field_totals.fetch("non_taxable_addition").to_f,
            total_payroll_field_pre_tax_deductions: field_totals.fetch("pre_tax_deduction").to_f,
            total_payroll_field_post_tax_deductions: field_totals.fetch("post_tax_deduction").to_f,
            total_payroll_field_employer_contributions: field_totals.fetch("employer_contribution").to_f,
            total_withholding: w2_items.sum { |item| item.withholding_tax.to_d },
            total_additional_withholding: w2_items.sum { |item| item.additional_withholding.to_d },
            total_social_security: w2_items.sum { |item| item.social_security_tax.to_d },
            total_medicare: w2_items.sum { |item| item.medicare_tax.to_d },
            total_employer_social_security: w2_items.sum { |item| item.employer_social_security_tax.to_d },
            total_employer_medicare: w2_items.sum { |item| item.employer_medicare_tax.to_d },
            total_traditional_retirement: retirement_totals[:retirement],
            total_roth_retirement: retirement_totals[:roth_retirement],
            total_retirement: retirement_totals.values.sum,
            total_employer_traditional_retirement: w2_items.sum { |item| item.employer_retirement_match.to_d },
            total_employer_roth_retirement: w2_items.sum { |item| item.employer_roth_retirement_match.to_d },
            total_employer_retirement: w2_items.sum(0.to_d) { |item| item.employer_retirement_match.to_d + item.employer_roth_retirement_match.to_d }.to_f,
            total_straight_loan_deductions: money(w2_items.sum(BigDecimal("0")) { |item| straight_loan_amount(item) }),
            total_installment_loan_payments: money(w2_items.sum(BigDecimal("0")) { |item| installment_loan_amount(item) }),
            total_loan_payments: money(w2_items.sum(BigDecimal("0")) { |item| straight_loan_amount(item) + installment_loan_amount(item) }),
            total_employer_contributions: w2_items.sum(0.to_d) { |item| employer_contributions_total(item) }.to_f,
            total_employer_payroll_cost: w2_items.sum(0.to_d) { |item| employer_payroll_cost(item) }.to_f,
            total_deductions: w2_items.sum { |item| item.total_deductions.to_d },
            total_net: w2_items.sum { |item| item.net_pay.to_d },
            contractor_total_gross: contractor_items.sum { |item| item.gross_pay.to_d },
            contractor_total_net: contractor_items.sum { |item| item.net_pay.to_d }
          }
        end

        def tax_summary_json(report_data)
          report_data.merge(totals: report_data.fetch(:totals).transform_values(&:to_f))
        end

        # Shared data builder for tax summary (JSON + CSV + PDF + XLSX).
        # Returns [report_data, nil] on success or [nil, rendered_response] on error.
        # year defaults to current year; quarter is optional (1-4). Exact
        # start_date/end_date parameters override the calendar selectors.
        def build_tax_summary_data
          year    = params[:year]&.to_i || PayrollBusinessClock.today.year
          quarter = params[:quarter].present? ? params[:quarter].to_i : nil

          if quarter && !(1..4).cover?(quarter)
            return [ nil, render(json: { error: "quarter must be 1, 2, 3, or 4" }, status: :unprocessable_entity) ]
          end

          period = if params[:start_date].present? || params[:end_date].present?
            payroll_reporting_period
          elsif quarter
            start_month = ((quarter - 1) * 3) + 1
            end_month   = start_month + 2
            start_date  = Date.new(year, start_month, 1)
            end_date    = Date.new(year, end_month, -1)
            PayrollReportingPeriod.new(start_date: start_date, end_date: end_date)
          else
            PayrollReportingPeriod.from_params(params, default_year: year)
          end

          pay_periods = reportable_pay_periods(period)

          items                   = reportable_payroll_items(period).where.not(employment_type: "contractor")
          item_rows               = items.to_a
          field_disclosure        = PayrollFieldDisclosure.new(item_rows)
          employee_ss_total       = item_rows.sum(0.to_d) { |item| item.social_security_tax.to_d }
          employee_medicare_total = item_rows.sum(0.to_d) { |item| item.medicare_tax.to_d }
          employer_ss_total       = item_rows.sum(0.to_d) { |item| item.employer_social_security_tax.to_d }
          employer_medicare_total = item_rows.sum(0.to_d) { |item| item.employer_medicare_tax.to_d }
          withholding_total       = item_rows.sum(0.to_d, &:total_income_tax_withheld)

          company = Company.find(current_company_id)
          report_data = {
            type: "tax_summary",
            meta: report_meta(company, :tax_summary),
            period: period.payload.merge(
              year: period.year || year,
              quarter: params[:start_date].present? ? nil : quarter,
              custom: params[:start_date].present?,
              label: quarter ? "Q#{quarter} #{year}" : period.label
            ),
            source: {
              label: "Cornerstone",
              statement: UnifiedPayrollReporting.new(company_id: company.id, period: period).historical_tax_exclusion_note
            },
            totals: {
              gross_wages: item_rows.sum(0.to_d) { |item| item.gross_pay.to_d },
              base_withholding_tax: item_rows.sum(0.to_d) { |item| item.withholding_tax.to_d },
              additional_withholding: item_rows.sum(0.to_d) { |item| item.additional_withholding.to_d },
              withholding_tax: withholding_total,
              social_security_employee: employee_ss_total,
              social_security_employer: employer_ss_total,
              medicare_employee: employee_medicare_total,
              medicare_employer: employer_medicare_total,
              total_employment_taxes: employee_ss_total + employer_ss_total + employee_medicare_total + employer_medicare_total + withholding_total
            },
            payroll_fields: {
              totals: field_disclosure.totals,
              treatment_totals: field_disclosure.treatment_totals
            },
            pay_periods_included: pay_periods.count,
            employee_count:       item_rows.map(&:employee_id).uniq.length
          }

          [ report_data, nil ]
        rescue ArgumentError => e
          [ nil, render_report_argument_error(e, fallback: "Could not prepare the tax summary.") ]
        end

        def build_quarterly_compliance_packet_data(official_form_941: false, federal_line12_override: nil)
          raw_year = params[:year]
          year = raw_year.present? ? Integer(raw_year, exception: false) : PayrollBusinessClock.today.year
          quarter = params[:quarter]&.to_i

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return [ nil, render(json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity) ]
          end

          unless quarter && (1..4).cover?(quarter)
            return [ nil, render(json: { error: "quarter is required and must be 1, 2, 3, or 4" }, status: :unprocessable_entity) ]
          end

          if official_form_941
            template_status = QuarterlyComplianceOfficialForms::Form941.template_status(raw_year.presence || year)
            unless template_status[:available]
              return [ nil, render(json: { error: template_status[:message], official_form_template: template_status }, status: :unprocessable_entity) ]
            end
          end

          company = Company.find(current_company_id)
          report = QuarterlyCompliancePacketBuilder.new(company, year, quarter, pay_period_scope: annual_report_pay_periods, client_view: client_report_view?, federal_line12_override: federal_line12_override).generate
          report[:official_form_template] = QuarterlyComplianceOfficialForms::Form941.template_status(year)
          report[:filing_gate] = PayrollFilingResponsibilityGate.quarterly(
            company: company,
            tax_year: year,
            quarter: quarter
          ) unless client_report_view?
          [ report, nil ]
        rescue ActiveRecord::RecordNotFound
          [ nil, render(json: { error: "Company not found" }, status: :not_found) ]
        rescue HistoricalPayrollFilingSource::BridgeValidationError => e
          [ nil, render(
            json: {
              error: e.message,
              error_code: e.code,
              historical_import_batch_ids: e.historical_import_batch_ids,
              recovery_path: "/historical-payroll"
            },
            status: :unprocessable_entity
          ) ]
        rescue ArgumentError => e
          [ nil, render_report_argument_error(e, fallback: "Could not prepare the quarterly compliance packet.") ]
        end

        def lock_quarterly_preparation(&action)
          current_company.with_lock(&action)
        end

        def quarterly_compliance_task_params
          params.require(:task).permit(
            :status,
            :due_date,
            :internal_target_date,
            :notes,
            data: {}
          )
        end

        def federal_determination_year
          year = Integer(params[:year].to_s, exception: false)
          return year if year && year.between?(2001, PayrollBusinessClock.today.year + 1)

          raise ReportValidationError, "year must be a valid effective tax year"
        end

        def quarterly_compliance_packet_context
          raw_year = params[:year]
          year = raw_year.present? ? Integer(raw_year, exception: false) : PayrollBusinessClock.today.year
          quarter = params[:quarter]&.to_i

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return [ nil, nil, nil, render(json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity) ]
          end

          unless quarter && (1..4).cover?(quarter)
            return [ nil, nil, nil, render(json: { error: "quarter is required and must be 1, 2, 3, or 4" }, status: :unprocessable_entity) ]
          end

          [ year, quarter, Company.find(current_company_id), nil ]
        end

        def send_quarterly_compliance_official_form!(generator:, filename_prefix:)
          report_data, error_response = build_quarterly_compliance_packet_data(official_form_941: generator == QuarterlyComplianceOfficialForms::Form941)
          return error_response if error_response

          if generator == QuarterlyComplianceOfficialForms::ScheduleB
            require_schedule_b!(report_data)
          end
          send_data generator.new(report: report_data, demo: current_company&.demo?).generate,
            filename: "#{filename_prefix}_#{report_data.dig(:meta, :year)}_q#{report_data.dig(:meta, :quarter)}.pdf",
            type: "application/pdf",
            disposition: "attachment"
        rescue OfficialPdfOverlay::TemplateUnavailableError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def require_schedule_b!(report)
          return if report.dig(:federal_941, :deposit_schedule, :line16_box) == 3

          raise ReportValidationError, "Schedule B is required only for Form 941 line 16 box 3"
        end

        def send_quarterly_compliance_official_form_from_params!(disposition:)
          form_type = params[:form_type].to_s
          config = quarterly_compliance_official_form_config(form_type)
          fields = quarterly_compliance_official_form_fields(form_type)
          line12 = fields.dig("lines", "line12_total_after_credits")
          if !line12.nil? && !line12.to_s.match?(/\A\d+(?:\.\d{1,2})?\z/)
            raise ReportValidationError, "Form 941 line 12 must be a nonnegative dollar amount"
          end
          report_data, error_response = build_quarterly_compliance_packet_data(
            official_form_941: form_type == "form_941", federal_line12_override: disposition == "inline" ? line12 : nil
          )
          return error_response if error_response

          require_schedule_b!(report_data) if form_type == "schedule_b"
          if disposition == "attachment"
            filing_type = PayrollFilingResponsibilityGate::OFFICIAL_FORM_FILING_TYPES.fetch(params[:form_type].to_s)
            filing_gate = report_data.dig(:filing_gate, :filings, filing_type)
            unless filing_gate.dig(:capabilities, :can_export_filing_ready)
              return render json: {
                error: "Resolve payroll filing responsibility before downloading an official filing output",
                filing_gate: filing_gate
              }, status: :unprocessable_entity
            end
          end
          if disposition == "attachment" && form_type.in?(%w[form_941 schedule_b])
            preparation = report_data.dig(:federal_941, :deposit_schedule)
            unless preparation[:confirmed] && preparation[:line16_box] &&
                !preparation[:negative_deposit_period_needs_review] && !preparation[:prior_year_trigger_needs_review]
              raise ReportValidationError, "Confirm the deposit schedule and review line 16 before downloading filing output"
            end
            stored_box = preparation[:stored_line16_box]
            if stored_box && stored_box != preparation[:line16_box]
              raise ReportValidationError, "Line 16 differs from the stored box. Review and save the federal task again."
            end
            stored_line12 = preparation[:stored_line12]
            if line12 && (stored_line12 || preparation[:final_line12]).to_d != line12.to_d
              raise ReportValidationError, "Save the final line 12 on the federal task before downloading"
            end
            if form_type == "form_941" && report_data.dig(:meta, :quarter) == 4 && !preparation[:worksheet_reconciled]
              raise ReportValidationError, "Record the signed Q4 worksheet and its line 12 reconciliation before downloading"
            end
            if form_type == "schedule_b"
              config.fetch(:generator).new(report: report_data, fields: fields).ensure_tied_out!(preparation[:final_line12].to_d)
            elsif preparation[:line16_box] != 1 && !preparation[:liability_ties_out] &&
                !(preparation[:line16_box] == 3 && preparation[:worksheet_reconciled])
              raise ReportValidationError, "Reconcile liabilities to Form 941 line 12 before downloading"
            end
          end
          send_data config.fetch(:generator).new(report: report_data, fields: fields, demo: current_company&.demo?).generate,
            filename: "#{config.fetch(:filename_prefix)}_#{report_data.dig(:meta, :year)}_q#{report_data.dig(:meta, :quarter)}.pdf",
            type: "application/pdf",
            disposition: disposition
        rescue OfficialPdfOverlay::TemplateUnavailableError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ArgumentError => e
          render_report_argument_error(e)
        end

        def quarterly_compliance_official_form_config(form_type)
          {
            "form_941" => { generator: QuarterlyComplianceOfficialForms::Form941, filename_prefix: "federal_form_941_draft" },
            "schedule_b" => { generator: QuarterlyComplianceOfficialForms::ScheduleB, filename_prefix: "federal_form_941_schedule_b_draft" },
            "w1" => { generator: QuarterlyComplianceOfficialForms::W1, filename_prefix: "guam_w1_draft" },
            "swica" => { generator: QuarterlyComplianceOfficialForms::Sw2, filename_prefix: "guam_sw2_draft" }
          }.fetch(form_type.to_s) { raise ReportValidationError, "form_type must be form_941, schedule_b, w1, or swica" }
        end

        def quarterly_compliance_official_form_fields(form_type)
          raw_fields = params[:fields]
          return {} if raw_fields.blank?
          raise ReportValidationError, "fields must be an object" unless raw_fields.respond_to?(:permit)

          fields = case form_type.to_s
          when "form_941"
            raw_fields.permit(*OFFICIAL_FORM_COMPANY_FIELDS, lines: OFFICIAL_FORM_941_LINE_FIELDS).to_h
          when "schedule_b"
            raw_fields.permit(*OFFICIAL_FORM_COMPANY_FIELDS, daily_liabilities: [ :pay_date, :amount ]).to_h
          when "w1"
            raw_fields.permit(*OFFICIAL_FORM_COMPANY_FIELDS, :total_guam_withholding, daily_liabilities: [ :pay_date, :amount ]).to_h
          when "swica"
            raw_fields.permit(
              *OFFICIAL_FORM_COMPANY_FIELDS,
              employees: [
                :employee_id, :name, :ssn_last_four, :status, :termination_date,
                :gross_pay, :net_pay, :deductions, :swica_wages, :reported_tips,
                :non_taxable_pay, :guam_withholding, :social_security_tax,
                :employer_social_security_tax, :medicare_tax, :employer_medicare_tax,
                :federal_941_liability, :social_security_wages, :social_security_tips,
                :medicare_wages_tips, { pay_dates: [] }
              ]
            ).to_h
          else
            raise ReportValidationError, "form_type must be form_941, schedule_b, w1, or swica"
          end

          validate_official_form_fields!(fields)
          validate_official_form_row_limits!(fields)
          fields
        end

        def validate_official_form_fields!(value)
          case value
          when Hash
            value.each_value { |child| validate_official_form_fields!(child) }
          when Array
            value.each { |child| validate_official_form_fields!(child) }
          when String
            raise ReportValidationError, "fields contain a value longer than #{OFFICIAL_FORM_STRING_LIMIT} characters" if value.length > OFFICIAL_FORM_STRING_LIMIT
          when Numeric, NilClass, TrueClass, FalseClass
            true
          else
            raise ReportValidationError, "fields contain an unsupported value type"
          end
        end

        def validate_official_form_row_limits!(fields)
          daily_count = Array(fields["daily_liabilities"]).length
          if daily_count > OFFICIAL_FORM_DAILY_LIABILITY_LIMIT
            raise ReportValidationError, "daily_liabilities cannot include more than #{OFFICIAL_FORM_DAILY_LIABILITY_LIMIT} rows"
          end

          employee_count = Array(fields["employees"]).length
          if employee_count > OFFICIAL_FORM_SWICA_EMPLOYEE_LIMIT
            raise ReportValidationError, "employees cannot include more than #{OFFICIAL_FORM_SWICA_EMPLOYEE_LIMIT} rows"
          end
        end

        def quarterly_compliance_official_form_defaults(report, form_type)
          case form_type.to_s
          when "form_941"
            {
              form_type: "form_941",
              title: "Federal Form 941",
              **quarterly_compliance_company_fields(report),
              lines: report.dig(:federal_941, :report, :lines)
            }
          when "schedule_b"
            require_schedule_b!(report)
            {
              form_type: "schedule_b",
              title: "Federal Form 941 Schedule B",
              **quarterly_compliance_company_fields(report),
              daily_liabilities: report.dig(:federal_941, :deposit_schedule, :daily_liabilities)
            }
          when "w1"
            {
              form_type: "w1",
              title: "Guam W-1",
              **quarterly_compliance_company_fields(report),
              daily_liabilities: report.dig(:w1, :daily_liabilities),
              total_guam_withholding: report.dig(:w1, :total_guam_withholding)
            }
          when "swica"
            {
              form_type: "swica",
              title: "Guam SW-2",
              **quarterly_compliance_company_fields(report),
              employees: report.dig(:swica, :employees)
            }
          else
            raise ReportValidationError, "form_type must be form_941, schedule_b, w1, or swica"
          end
        end

        def quarterly_compliance_company_fields(report)
          {
            company_name: report.dig(:meta, :company_name),
            ein: report.dig(:meta, :ein),
            company_address: report.dig(:federal_941, :report, :employer_info, :address),
            company_address_line1: report.dig(:meta, :company_address_line1),
            company_address_line2: report.dig(:meta, :company_address_line2),
            company_city: report.dig(:meta, :company_city),
            company_state: report.dig(:meta, :company_state),
            company_zip: report.dig(:meta, :company_zip)
          }
        end

        # Shared year validation + aggregation for W-2GU exports (CSV/PDF).
        # Returns [report_data, nil] on success or [nil, rendered_response] on error.
        def download_1099_filing_file(pdf:)
          response.set_header("Cache-Control", "no-store")
          year = Integer(params[:year], exception: false)
          raise FilingValidationError, "Only tax year 2026 is supported" unless year == 2026
          raise FilingValidationError, "Choose draft or final" unless params[:mode].in?(%w[draft final])

          company = Company.find(current_company_id)
          company.with_lock do
            revalidate_current_company_write_access!(company: company, capability: :manage_client_administration)
            raise FilingValidationError, "Not available in a practice copy" if company.practice_copy?
            # The Pub 1220 file is the GuamTax e-file; a demo never produces one outside DEPLOYMENT_ENV=local.
            raise FilingValidationError, Company::DEMO_UNAVAILABLE_MESSAGE if company.demo? && !pdf && !LocalDeployment.local?

            final = params[:mode] == "final"
            decision = company.payroll_filing_responsibilities.find_by(tax_year: year, quarter: nil, filing_type: "form_1099")
            raise FilingValidationError, "Record that your firm files this client's 1099s before downloading" unless decision&.responsible_party == "cornerstone"

            gate = PayrollFilingResponsibilityGate.new(company: company, tax_year: year, filing_type: "form_1099").payload
            raise FilingValidationError, gate[:blockers].map { |b| b.is_a?(Hash) ? b[:message] : b }.join("; ") if gate[:blockers].any?

            if final && !Form1099Readiness.final?(company: company, year: year)
              return render json: { error: "Mark the 1099s ready first" }, status: :conflict
            end

            # A demo's 1096 totals PDF comes straight from signed-off payees rather
            # than Pub 1220 bytes. Local demo text downloads run the official Pub
            # 1220 generator and validator so fictional inputs surface real errors.
            demo_totals_pdf = company.demo? && pdf
            generate_file = lambda do
              generator = Form1099Pub1220Generator.new(company: company.reload, year: year,
                submitter: FilingSubmitter.find_by(organization_id: company.organization_id), draft: !final)
              demo_totals_pdf ? generator.payee_totals : generator.generate
            end
            file = generate_file.call
            content = if demo_totals_pdf
              Form1096TotalsPdfGenerator.new(company: company, totals: file, draft: !final).generate
            elsif pdf
              Form1096TotalsPdfGenerator.new(company: company, file: file, draft: !final).generate
            else
              file
            end
            current = ActiveRecord::Base.uncached { generate_file.call }
            raise FilingValidationError, "Filing inputs changed during generation; refresh and try again" unless current == file

            revalidate_current_company_write_access!(company: company, capability: :manage_client_administration)
            current_decision = company.payroll_filing_responsibilities.find_by(tax_year: year, quarter: nil, filing_type: "form_1099")
            raise FilingValidationError, "Filing responsibility changed during generation" unless current_decision&.responsible_party == "cornerstone"
            # A locked history batch can add a gate blocker without the company lock.
            current_gate = PayrollFilingResponsibilityGate.new(company: company, tax_year: year, filing_type: "form_1099").payload
            raise FilingValidationError, "Filing blockers changed during generation; refresh and try again" if current_gate[:blockers].any?
            raise FilingValidationError, "Filing readiness changed during generation" if final && !Form1099Readiness.final?(company: company, year: year)

            AuditLog.record!(user: current_user, company_id: company.id, action: pdf ? "form1096#download" : "pub1220#download",
              record_type: "Company", record_id: company.id,
              metadata: { year: year, mode: params[:mode], readiness_fingerprint: Form1099InputsFingerprint.new(company: company, year: year).call }.merge(FilingFileDigest.audit_metadata(content)))
            send_data content, filename: "#{company.name.parameterize}-#{year}-#{final ? 'FINAL' : 'DRAFT'}-#{pdf ? '1096-totals.pdf' : '1099-PUB1220.txt'}",
              type: pdf ? "application/pdf" : "text/plain; charset=us-ascii", disposition: "attachment"
          end
        rescue ArgumentError => e
          render_report_argument_error(e, fallback: "Could not prepare the 1099 filing file.")
        end

        def download_wage_filing_file(pdf:)
          response.set_header("Cache-Control", "no-store")
          year = Integer(params[:year], exception: false)
          raise FilingValidationError, "Only tax year 2026 is supported" unless year == 2026
          raise FilingValidationError, "Choose draft or final" unless params[:mode].in?(%w[draft final])

          company = Company.find(current_company_id)
          company.with_lock do
            revalidate_current_company_write_access!(company: company, capability: pdf ? nil : :manage_client_administration)
            # The EFW2 file is the SSA/GuamTax e-file; a demo never produces one outside DEPLOYMENT_ENV=local.
            raise FilingValidationError, Company::DEMO_UNAVAILABLE_MESSAGE if company.demo? && !pdf && !LocalDeployment.local?
            final = params[:mode] == "final"
            gate = PayrollFilingResponsibilityGate.annual(company: company, tax_year: year).dig(:filings, "w2_gu")
            decision = company.payroll_filing_responsibilities.find_by(tax_year: year, quarter: nil, filing_type: "w2_gu")
            raise FilingValidationError, "Record that your firm files this client's W-2s before downloading" unless decision&.responsible_party == "cornerstone"
            raise FilingValidationError, gate[:blockers].map { |b| b.is_a?(Hash) ? b[:message] : b }.join("; ") if gate[:blockers].any?

            report = W2GuAggregator.new(company, year).generate
            fingerprint = W2FilingInputsFingerprint.new(company: company, year: year, report: report).call
            readiness = W2FilingReadiness.find_by(company: company, year: year)
            raise FilingValidationError, "Mark W-2s ready on the current inputs before downloading a final file" if final && !readiness&.current?(fingerprint)

            submitter = FilingSubmitter.find_by(organization_id: company.organization_id)
            generator = Efw2W2GuGenerator.new(company: company, year: year, submitter: submitter, report: report)
            # The W-3SS shares the e-file's validation, except at a demo's PDF
            # download, where fictional SSNs still produce a records-only W-3SS.
            # Local demo EFW2 text downloads run the official generator/validator.
            wage_file = generator.generate unless company.demo? && pdf
            content = pdf ? W3ssPdfGenerator.new(company: company, report: report, draft: !final).generate : wage_file
            # The W-2GU report still reuses request-cached duplicate IDs inside
            # `uncached`. The fingerprint reads active decisions directly, and
            # PayrollBridgeOverlapRecorder takes the same Company lock.
            current = ActiveRecord::Base.uncached { W2FilingInputsFingerprint.new(company: company.reload, year: year).call }
            raise FilingValidationError, "Filing inputs changed during generation; refresh and try again" unless current == fingerprint

            AuditLog.record!(user: current_user, company_id: company.id, action: pdf ? "w3ss#download" : "efw2#download",
              record_type: "Company", record_id: company.id,
              metadata: { year: year, mode: params[:mode], readiness_fingerprint: fingerprint }.merge(FilingFileDigest.audit_metadata(content)))
            send_data content, filename: "#{company.name.parameterize}-#{year}-#{final ? 'FINAL' : 'DRAFT'}-#{pdf ? 'W3SS.pdf' : 'EFW2.txt'}",
              type: pdf ? "application/pdf" : "text/plain; charset=us-ascii", disposition: "attachment"
          end
        rescue ArgumentError => e
          render_report_argument_error(e, fallback: "Could not prepare the wage filing file.")
        end

        def build_w2_gu_report_data
          raw_year = params[:year]
          year = if raw_year.present?
            Integer(raw_year, exception: false)
          else
            PayrollBusinessClock.today.year
          end

          unless year && year > 2000 && year <= PayrollBusinessClock.today.year + 1
            return [ nil, render(json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity) ]
          end

          company     = Company.find(current_company_id)
          company.with_lock do
            report_data = W2GuAggregator.new(company, year).generate
            report_data[:filing_gate] = PayrollFilingResponsibilityGate.annual(company: company, tax_year: year)
            readiness = W2FilingReadiness.find_by(company_id: company.id, year: year)
            fingerprint = W2FilingInputsFingerprint.new(company: company, year: year).call if readiness
            report_data[:filing_readiness] = readiness ? filing_readiness_payload(readiness, fingerprint: fingerprint) : nil
            [ report_data, nil ]
          end
        end

        def current_pay_period_summary
          pp = PayPeriod.where(company_id: current_company_id)
                       .where(status: %w[draft calculated approved])
                       .order(Arel.sql("CASE WHEN run_purpose = 'regular' THEN 0 ELSE 1 END"), :pay_date, :id)
                       .first

          return nil unless pp

          {
            id: pp.id,
            period_description: pp.period_description,
            pay_date: pp.pay_date,
            status: pp.status,
            run_purpose: pp.run_purpose,
            next_action: dashboard_next_action(pp),
            blocker: dashboard_source_blocker(pp),
            employee_count: pp.payroll_items.financially_reportable.reportable.count,
            total_gross: pp.payroll_items.financially_reportable.reportable.sum(:gross_pay),
            total_net: pp.payroll_items.financially_reportable.reportable.sum(:net_pay)
          }
        end

        def dashboard_source_blocker(period)
          return unless dashboard_source_missing?(period)
          return "Time tracking hours have not been added. Review and add hours before calculating, or explain a manual or salary-only run." if period.draft?

          "No time tracking hours were imported for this run. Review the selected employees and manual hours."
        end

        def dashboard_source_missing?(period)
          return false unless period.run_purpose == "regular"

          calendar = AirePayrollCalendar::Presenter.call(period)
          calendar.present? && calendar[:cutoff_at].present? &&
            !period.time_tracking_imports.where(status: "applied").where.not(external_batch_id: nil).exists?
        end

        def dashboard_next_action(period)
          return "Review & add hours" if period.draft? && dashboard_source_missing?(period)
          return "Enter hours and pay" if period.draft? && period.payroll_items.empty?
          return "Calculate payroll" if period.draft?
          return "Review calculated payroll" if period.calculated?

          # An approved run follows the client's answer, the same answer the
          # run board and the client portal read.
          package = PayrollReview::ClientDecisionStage.current_package(period)
          case PayrollReview::ClientDecisionStage.call(period, package)
          in [ "changes_requested", _ ] then "Unapprove to make changes"
          in [ "awaiting_approval", "approver" ] then "Waiting on client approval"
          in [ "awaiting_approval", _ ]
            case PayrollReview::ClientDecisionStage.staff_step(period, package)
            when :time_changed then "Recheck the changed time before the client approves"
            when :payroll_changed then "Unapprove and recalculate before the client approves"
            when :details_unavailable then "Fix the pay lines the client can't see before they approve"
            when :portal_off then "Record the client's approval"
            else "Get client approval before commit"
            end
          else "Commit approved payroll"
          end
        end

        def last_payroll_summary(regular:)
          scope = report_pay_periods.where(status: "committed")
          scope = regular ? scope.where(run_purpose: "regular") : scope.where.not(run_purpose: "regular")
          period = scope.order(pay_date: :desc, id: :desc).first
          native = if period
            { id: period.id, key: "native:#{period.id}", record_type: "native", run_purpose: period.run_purpose,
              period_description: period.period_description, pay_date: period.pay_date,
              total_net: period.payroll_items.financially_reportable.reportable.sum(:net_pay) }
          end
          imported = if regular
            PayrollHistoryQuery.new(company_id: current_company_id,
              params: { per_page: 1, source: "quickbooks", status: "locked", sort: "pay_date", direction: "desc" }).call.data.first
          end
          [ native, imported ].compact.max_by { |row| row[:pay_date].to_date }
        end

        def payroll_reporting_period
          PayrollReportingPeriod.from_params(params)
        end

        def employee_pay_history_period
          return PayrollReportingPeriod.all_time if ActiveModel::Type::Boolean.new.cast(params[:all_time])

          payroll_reporting_period
        end

        def report_pay_periods
          PayPeriod.reportable_for_company(current_company)
        end

        def reportable_pay_periods(period, pay_run: nil)
          scope = report_pay_periods
                           .where(pay_date: period.range)
          return scope unless pay_run
          return scope.none if pay_run.fetch(:record_type) == "imported"

          scope.where(id: pay_run.fetch(:id))
        end

        # Earnings and field entries are preloaded because the period and
        # year-to-date totals read both for every paycheck (non-taxable lines,
        # bonuses); loading them one paycheck at a time cost two queries each.
        # preload, not includes: with the pay_periods join, includes turned
        # every association into one LEFT JOIN that repeated each paycheck per
        # earning, field and deduction row and selected every column of every
        # table (2.8 s for a 100-person year). Separate queries return the same
        # records. Nothing below filters or sorts on a preloaded table.
        def reportable_payroll_items(period, pay_run: nil)
          PayrollItem.joins(:pay_period)
                     .preload(:employee, :pay_period, :payroll_item_earnings, { payroll_item_field_entries: :payroll_field_definition }, payroll_item_deductions: :deduction_type)
                     .financially_reportable.reportable
                     .where(pay_periods: { id: reportable_pay_periods(period, pay_run: pay_run).select(:id) })
        end

        def employee_pay_history_items(employee, period)
          scope = employee.payroll_items
                          .joins(:pay_period)
                          .includes(:pay_period, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type }, :check_events, :direct_deposit_payment_confirmation)
                          .financially_reportable.reportable
                          .where(pay_periods: { id: reportable_pay_periods(period).select(:id) })
                          .order("pay_periods.pay_date DESC, payroll_items.id DESC")
          scope
        end

        def build_period_summary_report(period)
          pay_run = selected_summary_pay_run(period)
          employees = filtered_ytd_employees
          items = reportable_payroll_items(period, pay_run: pay_run).to_a
          items_by_employee = items.group_by(&:employee_id)
          unified = UnifiedPayrollReporting.new(company_id: current_company_id, period: period)
          historical_paychecks = filter_summary_historical_records(unified.historical_paychecks, pay_run)
          historical_by_employee = historical_paychecks.group_by(&:employee_id)
          historical_adjustments = filter_summary_historical_adjustments(unified.historical_adjustments, pay_run)
          adjustments_by_employee = historical_adjustments.group_by { |adjustment| adjustment.historical_paycheck.employee_id }
          disclosure = PayrollFieldDisclosure.new(items)
          adjustment_disclosure = PayrollAdjustmentDisclosure.new(items)
          historical_deductions = unified.historical_deduction_entries(historical_paychecks, historical_adjustments)
          employee_rows = sort_ytd_rows(employees.map do |employee|
            payroll_period_employee_row(
              employee,
              items_by_employee[employee.id] || [],
              historical_by_employee[employee.id] || [],
              adjustments_by_employee[employee.id] || [],
              unified: unified
            )
          end)
          zero_pay_count = employee_rows.count { |row| active_zero_pay_employee?(row) }
          employee_rows.reject! { |row| active_zero_pay_employee?(row) } unless include_zero_pay_employees?
          visible_employee_ids = employee_rows.map { |row| row[:employee_id] }
          component_columns = period_summary_component_columns(
            disclosure.rows + adjustment_disclosure.rows + historical_deductions,
            visible_employee_ids
          )
          employee_rows.each do |row|
            row[:component_values] = period_summary_component_values(component_columns, row[:employee_id])
          end
          company_totals = payroll_period_company_totals(
            items, period, historical_paychecks, historical_adjustments, unified: unified
          )

          {
            type: "ytd_summary",
            review_warnings: report_component_review_warnings(items),
            meta: report_meta(Company.find(current_company_id), :ytd_summary),
            year: period.year,
            period: period.payload,
            included_payroll_runs: included_payroll_runs(period, historical_paychecks, pay_run: pay_run),
            employees: employee_rows,
            employee_visibility: {
              include_zero_pay: include_zero_pay_employees?,
              active_zero_pay_count: zero_pay_count,
              displayed_count: employee_rows.length
            },
            component_columns: component_columns.map { |column| column.except(:entries) },
            historical_deductions: {
              source_bucket_totals: historical_deductions.group_by { |entry| [ entry[:source], entry[:treatment] ] }.map do |(source, treatment), entries|
                { source: source, treatment: treatment, amount: entries.sum(BigDecimal("0")) { |entry| entry[:amount] } }
              end,
              classification_note: "Imported deduction labels keep their original tax buckets. Imported loan repayments do not show whether they were one-time or installment loans. Any 401(k) after-tax item imported in a pre-tax bucket is shown separately, not reclassified."
            },
            company_totals: company_totals,
            source_summary: unified.source_summary(
              native_items: items,
              historical_paychecks: historical_paychecks,
              historical_adjustments: historical_adjustments,
              excluded_unlinked_paychecks: filter_summary_historical_records(unified.unlinked_historical_paychecks, pay_run),
              totals_basis: company_totals[:imported_basis]
            ),
            payroll_fields: {
              totals: disclosure.totals,
              entries: disclosure.rows.select { |entry| visible_employee_ids.include?(entry[:employee_id]) },
              treatment_totals: disclosure.treatment_totals
            },
            payroll_adjustments: {
              totals: adjustment_disclosure.totals,
              entries: adjustment_disclosure.rows.select { |entry| visible_employee_ids.include?(entry[:employee_id]) },
              treatment_totals: adjustment_disclosure.treatment_totals
            }
          }
        end

        def included_payroll_runs(period, historical_paychecks, pay_run: nil)
          native = reportable_pay_periods(period, pay_run: pay_run).order(:pay_date, :start_date, :id).map do |pay_period|
            {
              key: "native:#{pay_period.id}", source: "Cornerstone", status: pay_period.status,
              work_period_start: pay_period.start_date, work_period_end: pay_period.end_date, pay_date: pay_period.pay_date
            }
          end
          imported = historical_paychecks
            .select { |paycheck| paycheck.historical_pay_period.period_type == "regular" }
            .uniq(&:historical_pay_period_id)
            .map do |paycheck|
              historical_period = paycheck.historical_pay_period
              source = paycheck.historical_import_batch.source_system == "prior_provider" ? "Prior-provider history" : "QuickBooks import"
              {
                key: "imported:#{historical_period.id}", source: source, status: "locked",
                work_period_start: historical_period.start_date, work_period_end: historical_period.end_date, pay_date: historical_period.pay_date
              }
            end

          (native + imported).sort_by { |pay_run| [ pay_run[:pay_date], pay_run[:work_period_start], pay_run[:key] ] }
        end

        def selected_summary_pay_run(period)
          raw_key = params[:pay_run_key].presence
          return nil unless raw_key

          match = raw_key.to_s.match(/\A(native|imported):(\d+)\z/)
          raise ReportValidationError, "pay_run_key must use native:<id> or imported:<id>" unless match

          record_type = match[1]
          record_id = match[2].to_i
          pay_date = if record_type == "native"
            report_pay_periods.where(id: record_id).pick(:pay_date)
          else
            HistoricalPayPeriod
              .joins(:historical_import_batch)
              .where(id: record_id, company_id: current_company_id, period_type: "regular")
              .where(historical_import_batches: { company_id: current_company_id, status: "locked" })
              .pick(:pay_date)
          end
          raise ReportValidationError, "Pay run not found" unless pay_date && period.range.cover?(pay_date)

          { key: raw_key.to_s, record_type: record_type, id: record_id }
        end

        def filter_summary_historical_records(records, pay_run)
          return records unless pay_run
          return [] if pay_run.fetch(:record_type) == "native"

          records.select { |record| record.historical_pay_period_id == pay_run.fetch(:id) }
        end

        def filter_summary_historical_adjustments(adjustments, pay_run)
          return adjustments unless pay_run
          return [] if pay_run.fetch(:record_type) == "native"

          adjustments.select do |adjustment|
            adjustment.historical_paycheck.historical_pay_period_id == pay_run.fetch(:id)
          end
        end

        def period_summary_component_columns(entries, employee_ids)
          entries.select { |entry| employee_ids.include?(entry[:employee_id]) }
            .group_by do |entry|
              if entry.key?(:historical_source) || entry[:source].in?(HISTORICAL_COMPONENT_SOURCES)
                "historical:#{entry[:source]}:#{entry[:treatment]}:#{entry[:label]}"
              elsif entry.key?(:tax_treatment)
                entry[:payroll_field_definition_id] ? "field:definition:#{entry[:payroll_field_definition_id]}" : "field:entry:#{entry[:payroll_item_field_entry_id]}"
              else
                "adjustment:item:#{entry[:payroll_item_id]}:#{entry[:position]}"
              end
            end
            .map do |key, grouped|
              first = grouped.first
              historical = first[:source].in?(HISTORICAL_COMPONENT_SOURCES)
              field = first.key?(:tax_treatment)
              treatment = field ? first[:tax_treatment] : first[:treatment]
              identity = if historical
                { "quickbooks" => "QuickBooks source", "prior_provider" => "Prior-provider source" }.fetch(first[:source], "Historical adjustment")
              elsif field
                first[:payroll_field_definition_id] ? "field ##{first[:payroll_field_definition_id]}" : "entry ##{first[:payroll_item_field_entry_id]}"
              else
                "#{first[:employee_name]}, item ##{first[:payroll_item_id]}/#{first[:position].to_i + 1}"
              end
              source_group = if first[:source] == "quickbooks"
                "quickbooks_history"
              elsif first[:source] == "prior_provider"
                "prior_provider_history"
              elsif first[:source] == "historical_adjustment"
                "historical_adjustment"
              elsif field
                "cornerstone_field"
              else
                "cornerstone_adjustment"
              end
              {
                key: key,
                label: "#{historical ? identity : (field ? 'Payroll Field' : 'Payroll Adjustment')} - #{first[:label]} (#{treatment.to_s.humanize}; #{identity})",
                short_label: first[:label],
                identity_label: identity,
                source_group: source_group,
                treatment: treatment,
                entries: grouped
              }
            end
            .sort_by { |column| [ column[:source_group], column[:treatment].to_s, column[:short_label].to_s, column[:key] ] }
        end

        def period_summary_component_values(columns, employee_id)
          columns.each_with_object({}) do |column, values|
            matches = column[:entries].select { |entry| entry[:employee_id] == employee_id }
            values[column[:key]] = matches.sum(BigDecimal("0")) do |entry|
              BigDecimal(entry[:amount].to_s.presence || "0")
            end if matches.any?
          end
        end

        def payroll_period_employee_row(employee, items, historical_paychecks = [], historical_adjustments = [], unified: nil)
          custom_totals = custom_ytd_totals_for_items(items)
          # One disclosure: its rows are built once and shared by both totals.
          field_disclosure = PayrollFieldDisclosure.new(items)
          treatment_totals = field_disclosure.treatment_totals
          retirement_totals = payroll_summary_retirement_totals(items)
          employer_cost_totals = payroll_summary_employer_cost_totals(items)

          row = {
            employee_id: employee.id,
            first_name: employee.first_name,
            last_name: employee.last_name,
            name: employee.full_name,
            employment_type: employee.employment_type,
            status: employee.status,
            payroll_count: items.map(&:pay_period_id).uniq.length,
            imported_payroll_count: 0,
            imported_opening_summary_count: 0,
            gross_pay: items.sum(0.to_d) { |item| item.gross_pay.to_d },
            non_taxable_additions_total: items.sum(0.to_d) { |item| non_taxable_additions_total(item) },
            worked_hours: items.sum(0.to_d) { |item| item.hours_worked.to_d },
            total_overtime_hours: items.sum(0.to_d) { |item| item.overtime_hours.to_d },
            custom_earnings_total: custom_totals[:custom_earnings_total],
            payroll_field_taxable_additions_total: treatment_totals["taxable_addition"],
            payroll_field_non_taxable_additions_total: treatment_totals["non_taxable_addition"],
            payroll_field_pre_tax_deductions_total: treatment_totals["pre_tax_deduction"],
            payroll_field_post_tax_deductions_total: treatment_totals["post_tax_deduction"],
            health_insurance_deductions: field_disclosure.rows.select { |entry| entry[:label].to_s.match?(/\AHealth Insurance\z/i) && entry[:employee_paid] }.sum(BigDecimal("0")) { |entry| entry[:amount] },
            payroll_field_employer_contributions_total: treatment_totals["employer_contribution"],
            withholding_tax: items.sum(0.to_d, &:total_income_tax_withheld),
            base_withholding_tax: items.sum(0.to_d) { |item| item.withholding_tax.to_d },
            additional_withholding: items.sum(0.to_d) { |item| item.additional_withholding.to_d },
            social_security_tax: items.sum(0.to_d) { |item| item.social_security_tax.to_d },
            medicare_tax: items.sum(0.to_d) { |item| item.medicare_tax.to_d },
            retirement: retirement_totals[:retirement].to_d,
            roth_retirement: retirement_totals[:roth_retirement].to_d,
            tips: items.sum(0.to_d) { |item| item.reported_tips.to_d },
            tips_paid_out: items.sum(0.to_d) { |item| item.tips_paid_out.to_d },
            bonus: items.sum(0.to_d) { |item| payroll_summary_bonus_amount(item).to_d },
            straight_loan_deductions: money(items.sum(BigDecimal("0")) { |item| straight_loan_amount(item) }),
            installment_loan_payments: money(items.sum(BigDecimal("0")) { |item| installment_loan_amount(item) }),
            historical_loan_deductions_unclassified: 0,
            source_labeled_after_tax_401k_in_pretax_bucket: 0,
            **employer_cost_totals,
            total_deductions: custom_totals[:total_deductions],
            custom_deductions_total: custom_totals[:custom_deductions_total],
            net_pay: items.sum(0.to_d) { |item| item.net_pay.to_d },
            combined_hours: items.sum(0.to_d, &:combined_hours)
          }
          if historical_paychecks.any? || historical_adjustments.any?
            row = (unified || UnifiedPayrollReporting.new(company_id: current_company_id, period: payroll_reporting_period))
              .add_historical_to_employee_row(row, historical_paychecks, historical_adjustments)
          end
          payroll_period_summary_numbers(row)
        end

        def payroll_period_company_totals(items, period, historical_paychecks = [], historical_adjustments = [], unified: nil)
          # One disclosure: its rows are built once and shared by both totals.
          field_disclosure = PayrollFieldDisclosure.new(items)
          treatment_totals = field_disclosure.treatment_totals
          retirement_totals = payroll_summary_retirement_totals(items)
          employer_cost_totals = payroll_summary_employer_cost_totals(items)

          row = {
            year: period.year,
            start_date: period.start_date,
            end_date: period.end_date,
            period_basis: "pay_date",
            gross_pay: items.sum(0.to_d) { |item| item.gross_pay.to_d },
            non_taxable_additions_total: items.sum(0.to_d) { |item| non_taxable_additions_total(item) },
            worked_hours: items.sum(0.to_d) { |item| item.hours_worked.to_d },
            total_overtime_hours: items.sum(0.to_d) { |item| item.overtime_hours.to_d },
            bonus: items.sum(0.to_d) { |item| payroll_summary_bonus_amount(item).to_d },
            straight_loan_deductions: money(items.sum(BigDecimal("0")) { |item| straight_loan_amount(item) }),
            installment_loan_payments: money(items.sum(BigDecimal("0")) { |item| installment_loan_amount(item) }),
            historical_loan_deductions_unclassified: 0,
            source_labeled_after_tax_401k_in_pretax_bucket: 0,
            **employer_cost_totals,
            custom_earnings_total: items.sum { |item| custom_earnings_total(item) },
            payroll_field_taxable_additions_total: treatment_totals["taxable_addition"],
            payroll_field_non_taxable_additions_total: treatment_totals["non_taxable_addition"],
            payroll_field_pre_tax_deductions_total: treatment_totals["pre_tax_deduction"],
            payroll_field_post_tax_deductions_total: treatment_totals["post_tax_deduction"],
            health_insurance_deductions: field_disclosure.rows.select { |entry| entry[:label].to_s.match?(/\AHealth Insurance\z/i) && entry[:employee_paid] }.sum(BigDecimal("0")) { |entry| entry[:amount] },
            payroll_field_employer_contributions_total: treatment_totals["employer_contribution"],
            withholding_tax: items.sum(0.to_d, &:total_income_tax_withheld),
            base_withholding_tax: items.sum(0.to_d) { |item| item.withholding_tax.to_d },
            additional_withholding: items.sum(0.to_d) { |item| item.additional_withholding.to_d },
            social_security_tax: items.sum(0.to_d) { |item| item.social_security_tax.to_d },
            medicare_tax: items.sum(0.to_d) { |item| item.medicare_tax.to_d },
            retirement: retirement_totals[:retirement].to_d,
            roth_retirement: retirement_totals[:roth_retirement].to_d,
            total_deductions: items.sum(0.to_d) { |item| item.total_deductions.to_d },
            custom_deductions_total: items.sum { |item| custom_deductions_total(item) },
            net_pay: items.sum(0.to_d) { |item| item.net_pay.to_d },
            payroll_count: items.map(&:pay_period_id).uniq.length,
            employee_count: items.map(&:employee_id).uniq.length,
            imported_payroll_count: 0,
            imported_opening_summary_count: 0,
            combined_hours: items.sum(0.to_d, &:combined_hours)
          }
          if historical_paychecks.any? || historical_adjustments.any?
            row = (unified || UnifiedPayrollReporting.new(company_id: current_company_id, period: period))
              .add_historical_to_company_totals(
                row, historical_paychecks, historical_adjustments, native_employee_ids: items.map(&:employee_id)
              )
          end
          payroll_period_summary_numbers(row)
        end

        # Sums stay BigDecimal; the response keeps its numeric (Float) fields.
        SUMMARY_FLOAT_FIELDS = %i[
          gross_pay social_security_tax medicare_tax retirement roth_retirement tips tips_paid_out bonus net_pay total_deductions
        ].freeze

        # total_hours means combined hours, as on pay stubs and pay history
        # rows; regular hours alone are worked_hours.
        def payroll_period_summary_numbers(row)
          SUMMARY_FLOAT_FIELDS.each { |key| row[key] = row[key].to_f if row.key?(key) }
          row[:total_hours] = row.fetch(:combined_hours)
          %i[total_hours worked_hours total_overtime_hours withholding_tax base_withholding_tax additional_withholding combined_hours].each { |key| row[key] = row.fetch(key).to_f }
          row
        end

        # The year's paychecks and every line on them are summed in Ruby (about
        # 1.2 s for 2,400 paychecks), and the answer only changes when payroll
        # data does, so it is cached under a digest of the rows it reads. The
        # key also carries what else shapes the answer: this controller (the
        # client portal reports a narrower set of runs), the year, and the
        # release, so a deploy that changes the arithmetic never reads an
        # older build's numbers (Render sets RENDER_GIT_COMMIT on every deploy; a
        # host without it must bump the version below when the arithmetic changes).
        # The TTL only bounds how long unused entries live.
        YTD_COMPANY_TOTALS_CACHE_VERSION = "v4"
        YTD_COMPANY_TOTALS_CACHE_TTL = 1.hour

        def ytd_company_totals(year = PayrollBusinessClock.today.year)
          Rails.cache.fetch(ytd_company_totals_cache_key(year), expires_in: YTD_COMPANY_TOTALS_CACHE_TTL) do
            compute_ytd_company_totals(year)
          end
        end

        def ytd_company_totals_cache_key(year)
          release = ENV["RENDER_GIT_COMMIT"].presence || ENV["GIT_COMMIT"].presence || "unknown"
          [ "reports/ytd_company_totals", YTD_COMPANY_TOTALS_CACHE_VERSION, release, self.class.name,
            current_company_id, year, PayrollTotalsFingerprint.for_company(current_company_id) ].join("/")
        end

        def compute_ytd_company_totals(year)
          period = PayrollReportingPeriod.new(
            start_date: Date.new(year, 1, 1),
            end_date: Date.new(year, 12, 31),
            year: year
          )
          # In id order, as AnnualPayrollSummary reads the same paychecks, so the
          # query cache answers its lines instead of reading the year twice.
          items = reportable_payroll_items(period).reorder(:id).to_a
          unified = UnifiedPayrollReporting.new(company_id: current_company_id, period: period)
          historical_paychecks = unified.historical_paychecks
          historical_adjustments = unified.historical_adjustments

          payroll_period_company_totals(
            items,
            period,
            historical_paychecks,
            historical_adjustments,
            unified: unified
          ).merge(total_payroll_cost: year_payroll_cost(period))
        end

        # This year's payroll cost is the year's row of the annual payroll
        # summary (the same runs and imported history), so the home page and
        # Reports always show one number.
        def year_payroll_cost(period)
          AnnualPayrollSummary.new(company: Company.find(current_company_id), pay_period_scope: annual_report_pay_periods)
            .period_row(period).fetch(:total_payroll_cost)
        end

        def recent_payroll_summary
          rows = %w[cornerstone quickbooks].flat_map do |source|
            PayrollHistoryQuery.new(
              company_id: current_company_id,
              params: {
                page: 1,
                per_page: 5,
                source: source,
                status: source == "cornerstone" ? "committed" : "locked",
                sort: "pay_date",
                direction: "desc"
              }
            ).call.data
          end

          rows.sort_by { |row| [ row.fetch(:pay_date).to_date, row.fetch(:key) ] }
              .reverse
              .first(5)
              .map do |row|
            row.slice(:key, :record_type, :id, :start_date, :end_date, :pay_date, :employee_count, :total_net, :source, :run_purpose).merge(
              period_description: payroll_history_period_description(row)
            )
          end
        end

        def payroll_history_period_description(row)
          start_date = row.fetch(:start_date).to_date
          end_date = row.fetch(:end_date).to_date

          DateRangeLabel.join(start_date.strftime("%b %-d, %Y"), end_date.strftime("%b %-d, %Y"))
        end

        def payroll_item_detail(item, fallback_tip_components: nil)
          retirement = PayrollRetirementTotals.for_item(item, for_reporting: true)
          {
            employee_id: item.employee_id,
            employee_first_name: item.employee&.first_name,
            employee_last_name: item.employee&.last_name,
            employee_name: item.employee.full_name,
            department_name: item.employee&.department&.name,
            employment_type: item.employment_type,
            worker_classification: employment_type_label(item.employment_type),
            pay_rate: item.pay_rate,
            salary_type: item.calculation_context_snapshot.to_h.dig("employee", "salary_type") || item.timekeeping_context_snapshot.to_h["salary_type"],
            contractor_pay_type: item.calculation_context_snapshot.to_h.dig("employee", "contractor_pay_type"),
            scheduled_hours: item.scheduled_hours&.to_f,
            hours_worked: item.hours_worked&.to_f,
            overtime_hours: item.overtime_hours&.to_f,
            holiday_hours: item.holiday_hours&.to_f,
            pto_hours: item.pto_hours&.to_f,
            reported_tips: item.reported_tips.to_f,
            tips_paid_out: item.tips_paid_out.to_f,
            bonus: item.bonus.to_f,
            non_taxable_pay: item.non_taxable_pay,
            non_taxable_additions_total: non_taxable_additions_total(item),
            total_additions: item.total_additions,
            custom_earnings: item.custom_earnings || [],
            custom_earnings_total: custom_earnings_total(item),
            custom_deductions: item.custom_deductions || [],
            custom_deductions_total: custom_deductions_total(item),
            payroll_adjustments: payroll_adjustment_rows(item),
            payroll_adjustment_totals: payroll_adjustment_totals(item),
            payroll_adjustment_taxable_additions_total: item.taxable_payroll_adjustments_total,
            payroll_adjustment_non_taxable_additions_total: item.non_taxable_payroll_adjustments_total,
            payroll_adjustment_pre_tax_deductions_total: item.pre_tax_payroll_adjustments_total,
            payroll_adjustment_post_tax_deductions_total: item.post_tax_payroll_adjustments_total,
            payroll_field_entries: payroll_field_entry_rows(item),
            payroll_field_totals: payroll_field_totals(item),
            payroll_field_taxable_additions_total: payroll_field_total(item, "taxable_addition"),
            payroll_field_non_taxable_additions_total: payroll_field_total(item, "non_taxable_addition"),
            payroll_field_pre_tax_deductions_total: payroll_field_total(item, "pre_tax_deduction"),
            payroll_field_post_tax_deductions_total: payroll_field_total(item, "post_tax_deduction"),
            payroll_field_employer_contributions_total: payroll_field_total(item, "employer_contribution"),
            gross_pay: item.gross_pay,
            withholding_tax: item.withholding_tax,
            additional_withholding: item.additional_withholding.to_f,
            additional_withholding_override: item.additional_withholding_override,
            withholding_tax_adjustment: item.withholding_tax_adjustment.to_f,
            withholding_tax_override: item.withholding_tax_override,
            social_security_tax: item.social_security_tax,
            medicare_tax: item.medicare_tax,
            employer_social_security_tax: item.employer_social_security_tax,
            employer_medicare_tax: item.employer_medicare_tax,
            retirement_payment: item.retirement_payment.to_f,
            roth_retirement_payment: item.roth_retirement_payment.to_f,
            traditional_retirement_total: retirement[:retirement].to_f,
            roth_retirement_total: retirement[:roth_retirement].to_f,
            total_retirement_payment: retirement.values.sum.to_f,
            employer_retirement_match: item.employer_retirement_match.to_f,
            employer_roth_retirement_match: item.employer_roth_retirement_match.to_f,
            total_employer_retirement_match: (item.employer_retirement_match.to_d + item.employer_roth_retirement_match.to_d).to_f,
            loan_deduction: item.loan_deduction.to_f,
            loan_payment: item.loan_payment.to_f,
            straight_loan_deduction: money(straight_loan_amount(item)),
            installment_loan_payment: money(installment_loan_amount(item)),
            employer_contributions_total: employer_contributions_total(item).to_f,
            employer_payroll_cost: employer_payroll_cost(item).to_f,
            insurance_payment: item.insurance_payment.to_f,
            total_deductions: item.total_deductions,
            net_pay: item.net_pay,
            check_number: item.check_number,
            check_date: item.check_date,
            tip_components: tip_component_rows(item, fallback_components: fallback_tip_components),
            earnings_breakdown: item.earnings_in_entry_order.map { |earning| earning_row(earning) },
            deductions_breakdown: deductions_breakdown(item),
            employer_contributions_breakdown: employer_contributions_breakdown(item)
          }
        end

        def pay_history_item(item)
          {
            key: "native:#{item.id}",
            record_type: "native",
            payroll_item_id: item.id,
            pay_period_id: item.pay_period_id,
            historical_pay_period_id: nil,
            # The date the check and its stub print. Reports still select and
            # total rows by the run's pay date (period_pay_date).
            pay_date: item.check_date || item.pay_period.pay_date,
            period_pay_date: item.pay_period.pay_date,
            period_description: item.pay_period.period_description,
            scheduled_hours: item.scheduled_hours&.to_f,
            hours_worked: item.hours_worked&.to_f,
            overtime_hours: item.overtime_hours&.to_f,
            holiday_hours: item.holiday_hours&.to_f,
            pto_hours: item.pto_hours&.to_f,
            reported_tips: item.reported_tips.to_f,
            tips_paid_out: item.tips_paid_out.to_f,
            bonus: item.bonus.to_f,
            custom_earnings_total: custom_earnings_total(item),
            custom_deductions_total: custom_deductions_total(item),
            gross_pay: item.gross_pay.to_f,
            # Split as the pay stub prints it: income tax, then W-4 4c. Floats
            # at the response, as every amount in this row.
            withholding_tax: item.withholding_tax.to_f,
            additional_withholding: item.additional_withholding.to_f,
            total_income_tax_withheld: item.total_income_tax_withheld.to_f,
            social_security_tax: item.social_security_tax.to_f,
            medicare_tax: item.medicare_tax.to_f,
            total_deductions: item.total_deductions.to_f,
            net_pay: item.net_pay.to_f,
            check_number: item.check_number,
            payment_delivery_method: item.effective_payment_delivery_method,
            payment_evidence: EmployeePayrollPaymentEvidence.new(item).call,
            period_start: item.pay_period.start_date,
            period_end: item.pay_period.end_date,
            total_hours: item.total_hours,
            hours_basis: item.correction_entry? ? "signed_payroll_correction" : "saved_payroll_item",
            payment_method_label: PayrollPaymentLabel.for(item),
            payroll_field_entries: payroll_field_entry_rows(item),
            payroll_field_totals: payroll_field_totals(item),
            source: {
              system: "cornerstone",
              label: "Cornerstone",
              locked: true
            },
            capabilities: { view: true, edit: false }
          }
        end

        def employee_pay_history_report(employee, items, period:)
          unified = UnifiedPayrollReporting.new(company_id: current_company_id, period: period)
          item_rows = items.to_a
          historical_paychecks = unified.historical_paychecks(employee_id: employee.id)
          historical_adjustments = unified.historical_adjustments(employee_id: employee.id)
          entries = item_rows.map do |item|
            # Sorted by the date the row shows: the check's own date, else the run's.
            { type: :native, record: item, pay_date: item.check_date || item.pay_period.pay_date, id: item.id }
          end + historical_paychecks.map do |paycheck|
            { type: :imported, record: paycheck, pay_date: paycheck.pay_date, id: paycheck.id }
          end + historical_adjustments.map do |adjustment|
            { type: :adjustment, record: adjustment, pay_date: adjustment.effective_pay_date, id: adjustment.id }
          end
          entries.sort_by! { |entry| [ entry.fetch(:pay_date), entry.fetch(:type).to_s, entry.fetch(:id) ] }
          entries.reverse!
          limit = employee_pay_history_limit
          entries = entries.first(limit) if limit
          selected_items = entries.filter_map { |entry| entry.fetch(:record) if entry.fetch(:type) == :native }
          selected_historical = entries.filter_map { |entry| entry.fetch(:record) if entry.fetch(:type) == :imported }
          selected_adjustments = entries.filter_map { |entry| entry.fetch(:record) if entry.fetch(:type) == :adjustment }
          documents = EmployeeDocument.posted_by_payroll_item(employee.company_id, selected_items.map(&:id))
          history = entries.map do |entry|
            case entry.fetch(:type)
            when :native
              item = entry.fetch(:record)
              pay_history_item(item).merge(stub_corrected: documents[item.id]&.correction_label? || false)
            when :imported then unified.history_row(entry.fetch(:record))
            else unified.adjustment_history_row(entry.fetch(:record))
            end
          end
          disclosure = PayrollFieldDisclosure.new(selected_items)
          summary = payroll_period_employee_row(
            employee, selected_items, selected_historical, selected_adjustments, unified: unified
          )

          basis = employee.payroll_compensation_on([ period.end_date, PayrollBusinessClock.today ].min)
          {
            type: "employee_pay_history",
            review_warnings: report_component_review_warnings(selected_items),
            meta: report_meta(employee.company, :employee_pay_history),
            period: period.payload,
            employee: {
              id: employee.id,
              name: employee.full_name,
              first_name: employee.first_name,
              last_name: employee.last_name,
              employment_type: basis.employment_type,
              pay_rate: basis.pay_rate.to_f
            },
            history: history,
            summary: summary,
            # Kept for older clients while they move from the YTD label to the
            # exact pay-date period summary.
            ytd: summary.merge(year: period.year),
            source_summary: unified.source_summary(
              native_items: selected_items,
              historical_paychecks: selected_historical,
              historical_adjustments: selected_adjustments,
              totals_basis: summary[:imported_basis]
            ),
            payroll_fields: {
              totals: disclosure.totals,
              entries: disclosure.rows,
              treatment_totals: disclosure.treatment_totals
            }
          }
        end

        def employee_pay_history_limit
          return nil if params[:start_date].present? || params[:end_date].present? || params[:year].present? ||
            ActiveModel::Type::Boolean.new.cast(params[:all_time])

          limit = Integer(params[:limit].presence || 12, exception: false)
          raise ReportValidationError, "limit must be between 1 and 120" unless limit&.between?(1, 120)

          limit
        end

        def sorted_payroll_items(items)
          items.to_a.sort_by do |item|
            [
              item.employee&.last_name.to_s.downcase,
              item.employee&.first_name.to_s.downcase,
              item.employee_id.to_i
            ]
          end
        end

        def build_pay_period_payroll_items_report(pay_period)
          items = sorted_payroll_items(
            pay_period.payroll_items.financially_reportable.reportable.includes(
              :payroll_item_earnings,
              :payroll_item_field_entries,
              payroll_item_deductions: :deduction_type,
              employee: :department
            )
          )
          w2_items = items.reject { |i| i.employment_type == "contractor" }
          contractor_items = items.select { |i| i.employment_type == "contractor" }
          employees = w2_items.map { |item| payroll_item_detail(item) }
          adjustment_disclosure = PayrollAdjustmentDisclosure.new(items)
          {
            type: "payroll_summary_by_employee",
            review_warnings: report_component_review_warnings(items),
            meta: report_meta(pay_period.company, :payroll_summary_by_employee),
            pay_period: {
              id: pay_period.id,
              start_date: pay_period.start_date,
              end_date: pay_period.end_date,
              pay_date: pay_period.pay_date,
              status: pay_period.status
            },
            summary: {
              employee_count: w2_items.size,
              total_gross: w2_items.sum(&:gross_pay),
              total_non_taxable_additions: w2_items.sum(0.to_d) { |item| non_taxable_additions_total(item) },
              total_reported_tips: w2_items.sum(&:reported_tips),
              total_tips_paid_out: w2_items.sum(&:tips_paid_out),
              total_bonus: w2_items.sum(&:bonus),
              total_custom_earnings: w2_items.sum { |item| custom_earnings_total(item) },
              total_custom_deductions: w2_items.sum { |item| custom_deductions_total(item) },
              total_payroll_adjustment_taxable_additions: w2_items.sum(&:taxable_payroll_adjustments_total),
              total_payroll_adjustment_non_taxable_additions: w2_items.sum(&:non_taxable_payroll_adjustments_total),
              total_payroll_adjustment_pre_tax_deductions: w2_items.sum(&:pre_tax_payroll_adjustments_total),
              total_payroll_adjustment_post_tax_deductions: w2_items.sum(&:post_tax_payroll_adjustments_total),
              total_payroll_field_taxable_additions: w2_items.sum { |item| payroll_field_total(item, "taxable_addition") },
              total_payroll_field_non_taxable_additions: w2_items.sum { |item| payroll_field_total(item, "non_taxable_addition") },
              total_payroll_field_pre_tax_deductions: w2_items.sum { |item| payroll_field_total(item, "pre_tax_deduction") },
              total_payroll_field_post_tax_deductions: w2_items.sum { |item| payroll_field_total(item, "post_tax_deduction") },
              total_payroll_field_employer_contributions: w2_items.sum { |item| payroll_field_total(item, "employer_contribution") },
              total_withholding: w2_items.sum(&:withholding_tax),
              total_additional_withholding: w2_items.sum(&:additional_withholding),
              total_social_security: w2_items.sum(&:social_security_tax),
              total_medicare: w2_items.sum(&:medicare_tax),
              total_traditional_retirement: payroll_summary_retirement_totals(w2_items)[:retirement],
              total_roth_retirement: payroll_summary_retirement_totals(w2_items)[:roth_retirement],
              total_retirement: payroll_summary_retirement_totals(w2_items).values.sum,
              total_employer_traditional_retirement: w2_items.sum(&:employer_retirement_match),
              total_employer_roth_retirement: w2_items.sum(&:employer_roth_retirement_match),
              total_employer_retirement: w2_items.sum(&:employer_retirement_match).to_f + w2_items.sum(&:employer_roth_retirement_match).to_f,
              total_deductions: w2_items.sum(&:total_deductions),
              total_net: w2_items.sum(&:net_pay),
              total_employer_payroll_cost: employees.sum(0.to_d) { |emp| emp.fetch(:employer_payroll_cost).to_d }
            },
            payroll_adjustments: {
              totals: adjustment_disclosure.totals,
              entries: adjustment_disclosure.rows,
              treatment_totals: adjustment_disclosure.treatment_totals
            },
            employees: employees,
            contractors: contractor_items.map { |item| payroll_item_detail(item) }
          }
        end

        def custom_earnings_total(item)
          custom_payroll_amount_total(item.custom_earnings).to_f
        end

        def custom_deductions_total(item)
          custom_payroll_amount_total(item.custom_deductions).to_f
        end

        def custom_payroll_amount_total(entries)
          Array(entries).sum(0.to_d) { |entry| entry["amount"].to_d }
        end

        # A loan field superseded by a named loan override is reported through
        # its loan's own deduction row, so it is not listed again here.
        def active_payroll_field_entries(item)
          @active_payroll_field_entries ||= {}.compare_by_identity
          @active_payroll_field_entries[item] ||= item.payroll_item_field_entries.select do |entry|
            entry.active? && !QuickbooksPayrollReportData.overridden_loan_field_entry?(item, entry)
          end
        end

        def payroll_adjustment_rows(item)
          PayrollAdjustmentDisclosure.new([ item ]).rows
        end

        def payroll_adjustment_totals(item)
          PayrollAdjustmentDisclosure.new([ item ]).treatment_totals
        end

        def tip_component_rows(item, fallback_components: nil)
          data = item.custom_columns_data.is_a?(Hash) ? item.custom_columns_data : {}
          components = if data.key?("tip_components") || data.key?(:tip_components)
            data["tip_components"] || data[:tip_components]
          else
            fallback_components
          end
          Array(components).filter_map do |component|
            row = component.respond_to?(:to_h) ? component.to_h.with_indifferent_access : {}
            label = row[:label].to_s.strip.presence || "Tips"
            amount = money(row[:amount])
            next unless amount.positive?

            { label: label, amount: amount }
          end
        end

        def intake_tip_components_by_item_id(items)
          item_ids = Array(items).map(&:id).compact
          return {} if item_ids.empty?

          rows = PayrollIntakeRow
            .where(applied_payroll_item_id: item_ids, status: "applied")
            .order(updated_at: :desc, id: :desc)

          rows.each_with_object({}) do |row, components_by_item_id|
            item_id = row.applied_payroll_item_id
            next if components_by_item_id.key?(item_id)

            components_by_item_id[item_id] = [
              { label: "Tips 1", amount: money(row.week1_tips) },
              { label: "Tips 2", amount: money(row.week2_tips) }
            ].select { |component| component[:amount].positive? }
          end
        end

        def payroll_field_entry_rows(item)
          active_payroll_field_entries(item).map do |entry|
            {
              id: entry.id,
              payroll_field_definition_id: entry.payroll_field_definition_id,
              label: entry.label,
              kind: entry.kind,
              tax_treatment: entry.tax_treatment,
              category: entry.category,
              reporting_group: entry.reporting_group,
              source: entry.source,
              employee_paid: entry.employee_paid,
              employer_paid: entry.employer_paid,
              amount: entry.amount.to_f
            }
          end
        end

        def payroll_field_totals(item)
          active_payroll_field_entries(item).group_by(&:tax_treatment).transform_values { |entries| entries.sum { |entry| entry.amount.to_f } }
        end

        def payroll_field_total(item, treatment)
          active_payroll_field_entries(item).sum { |entry| entry.tax_treatment == treatment ? entry.amount.to_f : 0.0 }
        end

        def custom_ytd_totals_for_items(items)
          {
            custom_earnings_total: items.sum { |item| custom_earnings_total(item) },
            custom_deductions_total: items.sum { |item| custom_deductions_total(item) },
            total_deductions: items.sum { |item| item.total_deductions.to_f }
          }
        end

        def earning_row(earning)
          {
            category: earning.category,
            label: earning.label,
            hours: earning.hours,
            rate: earning.rate,
            amount: earning.amount
          }
        end

        def deduction_row(deduction)
          {
            category: deduction.category,
            label: deduction.label,
            deduction_type: deduction.deduction_type&.name,
            amount: deduction.amount
          }
        end

        def custom_deduction_row(deduction)
          {
            category: "post_tax",
            label: deduction["label"].presence || "Other Deduction",
            deduction_type: "One-time deduction",
            amount: deduction["amount"].to_f
          }
        end

        def deductions_breakdown(item)
          item.payroll_item_deductions.map { |deduction| deduction_row(deduction) } +
            Array(item.custom_deductions).filter_map do |deduction|
              amount = deduction["amount"].to_f
              amount.nonzero? ? custom_deduction_row(deduction) : nil
            end
        end

        def employer_contributions_breakdown(item)
          field_contribution_entries = active_payroll_field_entries(item).select(&:employer_contribution?)
          field_contribution_amounts_by_label = field_contribution_entries
            .group_by { |entry| entry.label.to_s }
            .transform_values { |entries| entries.map { |entry| entry.amount.to_f.round(2) } }

          item.payroll_item_deductions
            .select(&:employer_contribution?)
            .reject { |deduction| consume_matching_field_contribution?(field_contribution_amounts_by_label, deduction) }
            .map { |deduction| deduction_row(deduction) } +
            field_contribution_entries.map do |entry|
              {
                category: "employer_contribution",
                label: entry.label,
                deduction_type: "Payroll Field",
                amount: entry.amount.to_f
              }
            end
        end

        def straight_loan_amount(item)
          BigDecimal(item[:loan_deduction].to_s.presence || "0")
        end

        def non_taxable_additions_total(item)
          quickbooks_report_data_for(item).other_pay_lines_for(item).sum(0.to_d) { |line| line.amount.to_d }.round(2)
        end

        def payroll_summary_retirement_totals(items)
          items.each_with_object({ retirement: BigDecimal("0"), roth_retirement: BigDecimal("0") }) do |item, totals|
            PayrollRetirementTotals.for_item(item, for_reporting: true).each { |key, amount| totals[key] += amount }
          end
        end

        def payroll_summary_employer_cost_totals(items)
          employer_social_security_tax = items.sum(0.to_d) { |item| item.employer_social_security_tax.to_d }
          employer_medicare_tax = items.sum(0.to_d) { |item| item.employer_medicare_tax.to_d }
          employer_contributions = items.sum(0.to_d) { |item| employer_contributions_total(item).to_d }
          contribution_entries = items.flat_map do |item|
            quickbooks_report_data_for(item).deduction_contribution_entries_for_item(item)
          end.select { |entry| entry.company_amount.to_f.nonzero? }
          employer_traditional_401k_match = contribution_entries
            .select { |entry| entry.reporting_group == PayrollReportingGroups::GROUP_401K_PRE_TAX }
            .sum(0.to_d) { |entry| entry.company_amount.to_d }
          employer_roth_401k_match = contribution_entries
            .select { |entry| entry.reporting_group == PayrollReportingGroups::GROUP_401K_AFTER_TAX }
            .sum(0.to_d) { |entry| entry.company_amount.to_d }
          employer_taxes_total = employer_social_security_tax + employer_medicare_tax

          {
            employer_social_security_tax: employer_social_security_tax.round(2).to_f,
            employer_medicare_tax: employer_medicare_tax.round(2).to_f,
            other_employer_taxes: 0.0,
            employer_taxes_total: employer_taxes_total.round(2).to_f,
            employer_traditional_401k_match: employer_traditional_401k_match.round(2).to_f,
            employer_roth_401k_match: employer_roth_401k_match.round(2).to_f,
            other_employer_contributions: (employer_contributions - employer_traditional_401k_match - employer_roth_401k_match).round(2).to_f,
            employer_contributions: employer_contributions.round(2).to_f,
            employer_taxes_and_contributions_total: (employer_taxes_total + employer_contributions).round(2).to_f,
            employer_payroll_cost: items.sum(0.to_d) { |item| employer_payroll_cost(item).to_d }.round(2).to_f
          }
        end

        # These saved additions are independent of the one-time bonus column.
        # Do not use payroll_item_earnings here: it can mirror flexible fields.
        def payroll_summary_bonus_amount(item)
          bonus_label = /\bbonus(?:es)?\b/i
          amount = item.bonus.to_d
          amount += Array(item.custom_earnings).sum(BigDecimal("0")) do |entry|
            entry["label"].to_s.match?(bonus_label) ? BigDecimal(entry["amount"].to_s.presence || "0") : BigDecimal("0")
          end
          amount += item.active_payroll_adjustments.sum(BigDecimal("0")) do |entry|
            entry["treatment"] == "taxable_addition" && entry["label"].to_s.match?(bonus_label) ?
              BigDecimal(entry["amount"].to_s.presence || "0") : BigDecimal("0")
          end
          # Filter the loaded entries; the .active scope would query again per paycheck.
          amount + item.payroll_item_field_entries.select(&:active?).sum(BigDecimal("0")) do |entry|
            entry.kind == "addition" && entry.tax_treatment == "taxable_addition" && entry.label.match?(bonus_label) ?
              entry.amount.to_d : BigDecimal("0")
          end
        end

        def installment_loan_amount(item)
          loan_payment = BigDecimal(item[:loan_payment].to_s.presence || "0")
          adjustment = item.active_payroll_adjustments.sum(BigDecimal("0")) do |entry|
            next BigDecimal("0") unless entry["treatment"] == "post_tax_deduction" &&
              entry["label"].to_s.match?(/\A(?:Payroll Adjustment - )?Loan - Installment\z/i)

            BigDecimal(entry["amount"].to_s)
          end
          [ loan_payment - straight_loan_amount(item), BigDecimal("0") ].max + adjustment
        end

        def employer_contributions_total(item)
          quickbooks_report_data_for(item).employer_contribution_total(item)
        end

        def employer_payroll_cost(item)
          quickbooks_report_data_for(item).total_payroll_cost(item)
        end

        def quickbooks_report_data_for(item)
          @quickbooks_report_data_by_pay_period_id ||= {}
          @quickbooks_report_data_by_pay_period_id[item.pay_period_id] ||= QuickbooksPayrollReportData.new(item.pay_period, client_view: client_report_view?)
        end

        def consume_matching_field_contribution?(amounts_by_label, deduction)
          amounts = amounts_by_label[deduction.label.to_s]
          return false unless amounts

          index = amounts.index(deduction.amount.to_f.round(2))
          return false unless index

          amounts.delete_at(index)
          true
        end

        def preview_download?
          @download_pay_period && !@download_pay_period.committed? && !@download_pay_period.company.practice_copy?
        end

        def send_data(data, options = {})
          if preview_download?
            data = PayrollReportPreview.pdf(data) if options[:type] == "application/pdf"
            data = PayrollReportPreview.csv(data) if options[:type].to_s.start_with?("text/csv")
          end
          super(data, options)
        end

        def send_spreadsheet!(filename:, sheets:)
          exporter = SpreadsheetReportExporter.new(filename: filename, sheets: sheets, preview: preview_download?)
          send_data exporter.generate,
            filename: exporter.filename,
            type: SpreadsheetReportExporter::CONTENT_TYPE,
            disposition: "attachment"
        end

        def send_tabular_pdf!(title:, subtitle:, filename:, sheets:)
          generator = TabularReportPdfGenerator.new(
            title: title,
            subtitle: subtitle,
            filename: filename,
            sheets: sheets,
            demo: current_company&.demo?
          )
          send_data generator.generate,
            filename: generator.filename,
            type: "application/pdf",
            disposition: "attachment"
        end

        def send_tabular_csv!(filename:, sheet:)
          exporter = TabularReportCsvExporter.new(filename: filename, sheet: sheet)
          send_data exporter.generate,
            filename: exporter.filename,
            type: "text/csv; charset=utf-8",
            disposition: "attachment"
        end

        def employee_pay_history_export_data
          employee = Employee.find(params[:employee_id])
          unless employee.company_id == current_company_id
            render json: { error: "Employee not found" }, status: :not_found
            return [ nil, nil, nil ]
          end

          period = employee_pay_history_period
          items = employee_pay_history_items(employee, period)
          [ employee, period, employee_pay_history_report(employee, items, period: period) ]
        end

        def report_meta(company, report_key)
          {
            company_id: company&.id,
            company_name: company&.name,
            generated_at: Time.current.iso8601,
            report_description: REPORT_DESCRIPTIONS.fetch(report_key, nil),
            provisional: company&.practice_copy? || false,
            payroll_status_note: company&.practice_copy? ? "TEST ONLY — calculated test payroll, not committed or paid" : nil
          }
        end

        def report_info_sheet(report, title:, description: nil)
          meta = report_value(report, :meta) || {}
          pp = report_value(report, :pay_period) || {}
          source = report_value(report, :source) || {}
          visibility = report_value(report, :employee_visibility)
          rows = [
            [ "Field", "Value" ],
            [ "Report", title ],
            [ "Client", report_value(meta, :company_name) || report_value(report, :company, :name) || report_value(report, :employer, :name) || report_value(report, :payer, :name) ],
            [ "Description", description || report_value(meta, :report_description) ],
            [ "Pay Period", [ report_value(pp, :start_date), report_value(pp, :end_date) ].compact.join(" to ") ],
            [ "Pay Date", report_value(pp, :pay_date) ],
            *([ [ "Client approval", report_value(pp, :approval_marker) ] ] if report_value(pp, :approval_marker)),
            [ "Source", report_value(source, :label) ],
            [ "Source handling", report_value(source, :statement) ],
            [ "Payroll status", report_value(meta, :payroll_status_note) ],
            [ "Active $0-pay employees", visibility.nil? ? nil : (visibility[:include_zero_pay] ? "Included" : "Excluded") ],
            [ "Active $0-pay employees in selection", report_value(report, :employee_visibility, :active_zero_pay_count) ],
            [ "Generated At", report_value(meta, :generated_at) ]
          ].reject { |_, value| value.blank? }

          Array(report_value(report, :review_warnings)).map { |warning| report_value(warning, :message) }.uniq.each do |message|
            rows << [ "Review required", message ]
          end
          { name: "Report Info", rows: rows }
        end

        def report_value(hash, *keys)
          keys.reduce(hash) do |current, key|
            break nil unless current.respond_to?(:[])

            current[key] || current[key.to_s]
          end
        end

        def employment_type_label(type)
          case type.to_s
          when "salary"
            "W-2 Salary"
          when "hourly"
            "W-2 Hourly"
          when "contractor"
            "1099 Contractor"
          else
            type.to_s.titleize
          end
        end

        def report_group_label(group)
          PayrollReportingGroups.label(group) || group.to_s.presence
        end

        def pay_period_lifecycle_report(pay_period)
          user_ids = [ pay_period.calculated_by_id, pay_period.approved_by_id, pay_period.committed_by_id ].compact.uniq
          names_by_id = visible_user_names_for_report(user_ids)

          {
            calculated: lifecycle_report_event(timestamp: pay_period.calculated_at, user_id: pay_period.calculated_by_id, names_by_id: names_by_id),
            approved: lifecycle_report_event(timestamp: pay_period.approved_at, user_id: pay_period.approved_by_id, names_by_id: names_by_id),
            committed: lifecycle_report_event(timestamp: pay_period.committed_at, user_id: pay_period.committed_by_id, names_by_id: names_by_id)
          }
        end

        def lifecycle_report_event(timestamp:, user_id:, names_by_id:)
          {
            timestamp: timestamp,
            actor_name: user_id.present? ? names_by_id[user_id] : nil
          }
        end

        def visible_user_names_for_report(user_ids)
          user_ids = Array(user_ids).compact.uniq
          return {} if user_ids.empty?

          scope = User.left_outer_joins(:company_assignments).where(id: user_ids)
          admin_roles = User.roles.values_at("admin", "org_admin", "super_admin").compact
          organization_id = current_user&.organization_id

          if organization_id.present?
            scope = scope.where(
              "(users.organization_id = :organization_id AND users.role IN (:admin_roles)) OR users.company_id = :company_id OR company_assignments.company_id = :company_id",
              company_id: current_company_id,
              organization_id: organization_id,
              admin_roles: admin_roles
            )
          else
            scope = scope.where("users.company_id = :company_id OR company_assignments.company_id = :company_id", company_id: current_company_id)
          end

          names_by_id = scope.distinct.pluck("users.id", "users.name").to_h
          missing_ids = user_ids - names_by_id.keys
          if missing_ids.any?
            names_by_id.merge!(User.super_admin.where(id: missing_ids).pluck("users.id", "users.name").to_h)
          end
          names_by_id
        end

        PAYROLL_REGISTER_HEADERS = [
          "Last Name", "First Name", "Employee Name", "Department", "Type", "Pay Rate",
          "Regular Hours", "Overtime Hours", "Holiday Hours", "PTO Hours",
          "Reported Tips", "Tips Paid Out", "Bonus", "Custom Earnings", "Non-Taxable Pay",
          "Gross Pay", "Base #{PayrollLabels::INCOME_TAX_WITHHELD}", PayrollLabels::ADDITIONAL_WITHHOLDING, "SS Tax", "Medicare Tax",
          "Employer SS", "Employer Medicare", "401(k)", "Roth 401(k)",
          "Employer Match", "Employer Roth Match", "Straight Loan (One-Time)", "Installment Loan (Recurring)",
          "Employer Contributions", "Employer Payroll Cost", "Insurance", "Custom Deductions", "Total Deductions", "Net Pay", "Check Number", "Check Date", "Rate Basis", "Total #{PayrollLabels::INCOME_TAX_WITHHELD}", "Combined Hours", "Non-Taxable Additions (Total)"
        ].freeze

        CEO_PAYROLL_REGISTER_HINTS = [
          "", "", "", "Hourly rate", "", "",
          "For hourly employees only: Rate × Regular Hours + Rate × OT Hours × 1.5",
          "For salary employees only", "Hourly Pay + Salary", "", "", "Tips 1 + Tips 2",
          "One-time bonus", "Total hourly/salary pay + total tips + bonus", "Tips paid out daily",
          "Stored calculated FIT", "Stored additional withholding", "Stored calculated Social Security", "Stored calculated Medicare",
          "Employee pre-tax and Roth retirement, including saved deduction rows", "One-time loan deduction", "Recurring installment loan deduction",
          "Employer-paid retirement and payroll-field contributions", "Stored total deductions", "Stored net pay",
          "Gross pay + untaxed reimbursements + employer taxes + employer contributions", "", "Non-taxable pay and reimbursements, including saved fields and adjustments"
        ].freeze
        CEO_PAYROLL_REGISTER_HEADERS = [
          "#", "Employee", "Type", "Rate", "Regular Hours", "OT Hours", "Hourly Pay", "Salary",
          "Total Hourly and Salary Pay", "Tips 1", "Tips 2", "Total Tips", "Bonus", "Gross Pay", "Tips Out",
          PayrollLabels::INCOME_TAX_WITHHELD, PayrollLabels::ADDITIONAL_WITHHOLDING, "Social Security", "Medicare", "Retirement (Pre-Tax + Roth)",
          "Straight Loan", "Installment Loan", "Employer Contributions", "Total Deductions", "Net Pay", "Employer Cost", "Check #", "Non-Taxable Additions"
        ].freeze
        CEO_PAYROLL_REGISTER_KEYS = %i[
          count employee type rate regular_hours overtime_hours hourly_pay salary_pay
          total_hourly_salary tips_1 tips_2 total_tips bonus gross_pay tips_out withholding
          additional_withholding social_security medicare retirement straight_loan installment_loan
          employer_contributions total_deductions net_pay employer_cost check_number non_taxable_additions
        ].freeze
        CEO_PAYROLL_REGISTER_WIDTHS = [ 6, 28, 12, 12, 14, 12, 14, 14, 24, 12, 12, 12, 12, 14, 12, 16, 12, 14, 12, 16, 14, 16, 18, 16, 14, 16, 12, 18 ].freeze
        CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS = [ 6, 8, 11, 13, 23, 24, 25 ].freeze

        def payroll_register_sheets(report)
          employees = Array(report[:employees])
          contractors = Array(report[:contractors])
          adjustment_export = PayrollAdjustmentExport.new(employees + contractors)
          field_columns = payroll_field_export_columns(employees + contractors)
          status_note = report.dig(:meta, :payroll_status_note)
          historical_loans = (employees + contractors).any? { |worker| worker.key?(:historical_loan_deductions_unclassified) }
          historical_headers = historical_loans ? [ "Previous Provider Loans (Type Not Recorded)" ] : []
          detail_headers = (status_note ? [ "Payroll Status" ] : []) + PAYROLL_REGISTER_HEADERS + historical_headers + adjustment_export.headers + field_columns.map { |column| payroll_field_export_header(column) }
          employee_rows = employees.map { |emp| (status_note ? [ status_note ] : []) + payroll_export_row(emp) + (historical_loans ? [ emp[:historical_loan_deductions_unclassified] ] : []) + adjustment_export.values_for(emp) + payroll_field_export_values(emp, field_columns) }
          contractor_rows = contractors.map { |emp| (status_note ? [ status_note ] : []) + payroll_export_row(emp) + (historical_loans ? [ emp[:historical_loan_deductions_unclassified] ] : []) + adjustment_export.values_for(emp) + payroll_field_export_values(emp, field_columns) }
          simple_register = report[:simple_register]
          sheets = []
          sheets << cornerstone_payroll_register_sheet(simple_register) if simple_register
          sheets << payroll_register_detail_sheet(report, "Employees", detail_headers, employee_rows)
          sheets << payroll_register_detail_sheet(report, "Contractors", detail_headers, contractor_rows) if contractor_rows.any?
          sheets << earnings_breakdown_sheet(report)
          sheets << deductions_breakdown_sheet(report)
          sheets << payroll_adjustment_breakdown_sheet(report)
          sheets << payroll_adjustment_totals_sheet(report)
          sheets << payroll_field_breakdown_sheet(report)
          sheets << payroll_field_totals_sheet(report)
          sheets << payroll_register_review_sheet(simple_register || { review: report[:register_review].presence || [ { severity: "OK", issue: "No register exceptions detected" } ] })
          sheets << report_info_sheet(report, title: "Payroll Register")
          sheets
        end

        def payroll_register_detail_sheet(report, name, headers, data_rows)
          pp = report[:pay_period] || {}
          context = "Work period: #{pp[:start_date]} to #{pp[:end_date]} | Pay date: #{pp[:pay_date]}"
          # Sum saved numeric amounts, hours, and disclosure columns, never rates/IDs.
          numeric_headers = PAYROLL_REGISTER_HEADERS[6..33] + [ "Total #{PayrollLabels::INCOME_TAX_WITHHELD}", "Combined Hours", "Non-Taxable Additions (Total)", "Previous Provider Loans (Type Not Recorded)" ]
          totals = headers.each_with_index.map do |header, index|
            if header == "Employee Name"
              "TOTALS"
            elsif numeric_headers.include?(header) || header.start_with?("Payroll Field -", "Payroll Adjustment -")
              data_rows.sum(BigDecimal("0")) { |row| row[index].to_d }
            end
          end
          types = headers.map do |header|
            if header.include?("Hours")
              :hours
            elsif numeric_headers.include?(header) || header == "Pay Rate" || header.start_with?("Payroll Field -", "Payroll Adjustment -")
              :money
            else
              :text
            end
          end
          {
            name: name,
            rows: [ [ report.dig(:meta, :company_name), "Payroll Register — #{name}" ], [ context ], [], headers ] + data_rows + [ totals ],
            column_widths: headers.map { |header| header.include?("Name") || header == "Rate Basis" ? 32 : 20 },
            styles: {
              title: { b: true, sz: 12 }, header: { b: true, bg_color: "2B4090", fg_color: "FFFFFF", alignment: { wrap_text: true } },
              text: {}, hours: { format_code: "0.00" }, money: { format_code: "$#,##0.00;[Red]-$#,##0.00" }
            },
            row_style_rules: [ { rows: 0, style: :title }, { rows: 3, style: :header },
              { rows: 4..(4 + data_rows.length), styles: types } ],
            row_heights: { 3 => 42 }, show_grid_lines: false
          }
        end

        def payroll_field_export_columns(workers)
          workers.flat_map { |worker| active_payroll_field_snapshot_entries(worker) }
            .group_by { |entry| payroll_field_export_key(entry) }
            .map do |key, entries|
              entry = entries.first
              {
                key: key,
                label: entry[:label].to_s,
                treatment: entry[:tax_treatment].to_s,
                group: payroll_field_export_group(entry)
              }
            end
            .sort_by { |column| [ payroll_field_export_group_order(column[:group]), column[:treatment], column[:label] ] }
        end

        def active_payroll_field_snapshot_entries(worker)
          Array(worker[:payroll_field_entries]).reject { |entry| entry[:active] == false }
        end

        def payroll_field_export_key(entry)
          if entry[:payroll_field_definition_id].present?
            [ :definition, entry[:payroll_field_definition_id] ]
          else
            [ :entry, entry[:id] || entry[:payroll_item_id], entry[:label], entry[:kind], entry[:tax_treatment] ]
          end
        end

        def payroll_field_export_group(entry)
          treatment = entry[:tax_treatment].to_s
          return :employer if treatment == "employer_contribution" || (entry[:employer_paid] == true && entry[:employee_paid] != true)
          return :deduction if entry[:kind].to_s == "deduction" || %w[pre_tax_deduction post_tax_deduction].include?(treatment)

          :addition
        end

        def payroll_field_export_group_order(group)
          { addition: 0, deduction: 1, employer: 2 }.fetch(group, 3)
        end

        def payroll_field_export_header(column)
          effect = { addition: "in gross", deduction: "in deductions", employer: "employer only" }.fetch(column[:group])
          identity = column[:key][0] == :definition ? "field ##{column[:key][1]}" : "entry ##{column[:key][1]}"
          "Payroll Field - #{column[:label]} (#{column[:treatment].humanize}; #{effect}; #{identity})"
        end

        def payroll_field_export_values(worker, columns)
          columns.map do |column|
            matching = active_payroll_field_snapshot_entries(worker).select do |entry|
              payroll_field_export_key(entry) == column[:key]
            end
            matching.empty? ? nil : matching.sum { |entry| entry[:amount].to_f }
          end
        end

        def cornerstone_payroll_register_sheet(simple_register)
          columns = simple_register[:columns]
          ceo_rows = simple_register[:rows].map { |row| CEO_PAYROLL_REGISTER_KEYS.map { |key| row[key] } }
          total_row = CEO_PAYROLL_REGISTER_KEYS.map { |key| simple_register[:total][key] }
          information_rows = simple_register[:pay_period_information].map { |row| [ nil, row[:label], row[:value] ] }

          rows = []
          information_header_index = rows.length
          rows << [ "Pay Period Information" ]
          information_start_index = rows.length
          rows.concat(information_rows)
          information_end_index = rows.length - 1
          rows << []
          hint_row_index = rows.length
          rows << columns.map { |column| column[:hint] }
          header_row_index = rows.length
          rows << columns.map { |column| column[:label] }
          data_start_index = rows.length
          rows.concat(ceo_rows)
          total_row_index = rows.length
          rows << total_row

          row_style_rules = [
            { rows: information_header_index, style: :section_header },
            { rows: information_start_index..information_end_index, styles: [ nil, :info_label, :info_value ] },
            { rows: hint_row_index, styles: ceo_hint_styles },
            { rows: header_row_index, styles: ceo_header_styles }
          ]
          row_style_rules << { rows: data_start_index...(total_row_index), styles: ceo_body_styles } if ceo_rows.any?
          row_style_rules << { rows: total_row_index, styles: ceo_total_styles }

          {
            name: "Payroll Register",
            rows: rows,
            column_widths: CEO_PAYROLL_REGISTER_WIDTHS,
            styles: ceo_register_style_definitions,
            row_style_rules: row_style_rules,
            row_heights: {
              information_header_index => 24,
              hint_row_index => 72,
              header_row_index => 42,
              total_row_index => 24
            },
            merged_cells: [
              "A#{information_header_index + 1}:AA#{information_header_index + 1}"
            ],
            show_grid_lines: false,
            zoom_scale: 80
          }
        end

        def simple_payroll_register_payload(report)
          ceo_rows = ceo_payroll_register_rows(Array(report[:employees]))
          total_row = ceo_payroll_register_total_row(ceo_rows)
          review_rows = payroll_register_review_rows(report, ceo_rows)
          review_rows << [ "OK", nil, "No register exceptions detected", nil ] if review_rows.empty?

          {
            columns: CEO_PAYROLL_REGISTER_KEYS.each_index.map do |index|
              {
                key: CEO_PAYROLL_REGISTER_KEYS[index],
                label: CEO_PAYROLL_REGISTER_HEADERS[index],
                hint: CEO_PAYROLL_REGISTER_HINTS[index],
                format: ceo_payroll_register_column_format(index),
                calculated: CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS.include?(index)
              }
            end,
            pay_period_information: payroll_register_information_rows(report).map do |row|
              { label: row[1], value: row[2] }
            end,
            rows: ceo_rows.map { |row| CEO_PAYROLL_REGISTER_KEYS.zip(row).to_h },
            total: CEO_PAYROLL_REGISTER_KEYS.zip(total_row).to_h,
            review: review_rows.map do |severity, employee, issue, detail|
              { severity: severity, employee: employee, issue: issue, detail: detail }
            end
          }
        end

        def ceo_payroll_register_column_format(index)
          return :count if index.zero?
          return :text if index.in?([ 1, 2, 26 ])
          return :number if index.in?([ 4, 5 ])

          :currency
        end

        def ceo_payroll_register_rows(employees)
          employees.each_with_index.map { |emp, index| ceo_payroll_register_row(emp, index + 1) }
        end

        def payroll_register_information_rows(report)
          pp = report[:pay_period] || {}
          meta = report[:meta] || {}
          lifecycle = report[:lifecycle] || {}
          [
            [ nil, "Client", meta[:company_name] ],
            [ nil, "Pay Period", [ pp[:start_date], pp[:end_date] ].compact.join(" to ") ],
            [ nil, "Pay Date", pp[:pay_date] ],
            [ nil, "Status", pp[:status].to_s.titleize ],
            *([ [ nil, "Payroll status", meta[:payroll_status_note] ] ] if meta[:payroll_status_note]),
            [ nil, "Processed By", format_lifecycle_event_for_register(lifecycle[:calculated]) ],
            [ nil, "Approved By", format_lifecycle_event_for_register(lifecycle[:approved]) ],
            *([ [ nil, "Client approval", pp[:approval_marker] ] ] if pp[:approval_marker]),
            [ nil, "Committed By", format_lifecycle_event_for_register(lifecycle[:committed]) ]
          ]
        end

        def ceo_register_style_definitions
          base_font = { font_name: "Arial", sz: 10 }
          row_border = { style: :thin, color: "D9E2F3", edges: [ :bottom ] }
          money_format = "$#,##0.00;[Red]-$#,##0.00"

          {
            section_header: base_font.merge(
              sz: 12,
              b: true,
              fg_color: "FFFFFF",
              bg_color: "1F4E78",
              alignment: { vertical: :center }
            ),
            info_label: base_font.merge(b: true, fg_color: "1F4E78", alignment: { vertical: :center }),
            info_value: base_font.merge(alignment: { vertical: :center }),
            hint: base_font.merge(
              sz: 9,
              i: true,
              fg_color: "44546A",
              border: row_border,
              alignment: { horizontal: :center, vertical: :center, wrap_text: true }
            ),
            hint_calculated: base_font.merge(
              sz: 9,
              i: true,
              fg_color: "44546A",
              bg_color: "DDEBF7",
              border: row_border,
              alignment: { horizontal: :center, vertical: :center, wrap_text: true }
            ),
            header: base_font.merge(
              b: true,
              bg_color: "EAF2F8",
              border: { style: :thin, color: "9EADBA" },
              alignment: { horizontal: :center, vertical: :center, wrap_text: true }
            ),
            header_calculated: base_font.merge(
              b: true,
              bg_color: "BDD7EE",
              border: { style: :thin, color: "7F9DB9" },
              alignment: { horizontal: :center, vertical: :center, wrap_text: true }
            ),
            body_count: base_font.merge(border: row_border, alignment: { horizontal: :center, vertical: :center }),
            body_text: base_font.merge(border: row_border, alignment: { vertical: :center }),
            body_center: base_font.merge(border: row_border, alignment: { horizontal: :center, vertical: :center }),
            body_number: base_font.merge(format_code: "0.00", border: row_border, alignment: { horizontal: :right, vertical: :center }),
            body_currency: base_font.merge(format_code: money_format, border: row_border, alignment: { horizontal: :right, vertical: :center }),
            body_calculated_currency: base_font.merge(
              format_code: money_format,
              bg_color: "F2F7FB",
              border: row_border,
              alignment: { horizontal: :right, vertical: :center }
            ),
            total: base_font.merge(b: true, bg_color: "EAF2F8", border: { style: :medium, color: "7F9DB9", edges: [ :top ] }),
            total_text: base_font.merge(b: true, bg_color: "EAF2F8", border: { style: :medium, color: "7F9DB9", edges: [ :top ] }),
            total_number: base_font.merge(
              b: true,
              bg_color: "EAF2F8",
              format_code: "0.00",
              border: { style: :medium, color: "7F9DB9", edges: [ :top ] },
              alignment: { horizontal: :right }
            ),
            total_currency: base_font.merge(
              b: true,
              bg_color: "EAF2F8",
              format_code: money_format,
              border: { style: :medium, color: "7F9DB9", edges: [ :top ] },
              alignment: { horizontal: :right }
            ),
            total_calculated_currency: base_font.merge(
              b: true,
              bg_color: "BDD7EE",
              format_code: money_format,
              border: { style: :medium, color: "5B7C99", edges: [ :top ] },
              alignment: { horizontal: :right }
            )
          }
        end

        def ceo_hint_styles
          CEO_PAYROLL_REGISTER_HEADERS.each_index.map do |index|
            CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS.include?(index) ? :hint_calculated : :hint
          end
        end

        def ceo_header_styles
          CEO_PAYROLL_REGISTER_HEADERS.each_index.map do |index|
            CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS.include?(index) ? :header_calculated : :header
          end
        end

        def ceo_body_styles
          CEO_PAYROLL_REGISTER_HEADERS.each_index.map do |index|
            case index
            when 0 then :body_count
            when 1 then :body_text
            when 2, 26 then :body_center
            when 4, 5 then :body_number
            when *CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS then :body_calculated_currency
            else :body_currency
            end
          end
        end

        def ceo_total_styles
          CEO_PAYROLL_REGISTER_HEADERS.each_index.map do |index|
            case index
            when 1 then :total_text
            when 4, 5 then :total_number
            when *CEO_PAYROLL_REGISTER_CALCULATED_COLUMNS then :total_calculated_currency
            when 6..25 then :total_currency
            else :total
            end
          end
        end

        def format_lifecycle_event_for_register(event)
          event ||= {}
          actor = event[:actor_name].presence || "Not recorded"
          timestamp = format_report_timestamp(event[:timestamp])
          timestamp.present? ? "#{actor} — #{timestamp}" : actor
        end

        def format_report_timestamp(timestamp)
          return nil if timestamp.blank?

          time = if timestamp.respond_to?(:in_time_zone)
            timestamp
          else
            Time.zone.parse(timestamp.to_s)
          end
          time.in_time_zone("Pacific/Guam").strftime("%Y-%m-%d %I:%M %p ChST")
        rescue ArgumentError, TypeError
          timestamp.to_s
        end

        def ceo_payroll_register_row(emp, count)
          hourly_pay = ceo_hourly_pay(emp)
          salary_pay = ceo_salary_pay(emp)
          tips_1, tips_2 = ceo_tip_columns(emp)
          total_tips = money(tips_1.to_f + tips_2.to_f)
          retirement = money(emp[:total_retirement_payment].presence || emp[:retirement_payment].to_f + emp[:roth_retirement_payment].to_f)
          straight_loan = money(emp[:straight_loan_deduction])
          installment_loan = money(emp[:installment_loan_payment])

          [
            count,
            emp[:employee_name],
            ceo_employment_type(emp),
            emp[:employment_type].to_s == "hourly" ? money(emp[:pay_rate]) : nil,
            ceo_regular_hours(emp),
            emp[:overtime_hours].to_f,
            hourly_pay,
            salary_pay,
            money(hourly_pay + salary_pay),
            tips_1,
            tips_2,
            total_tips,
            money(emp[:bonus]),
            money(emp[:gross_pay]),
            money(emp[:tips_paid_out]),
            money(emp[:withholding_tax]),
            money(emp[:additional_withholding]),
            money(emp[:social_security_tax]),
            money(emp[:medicare_tax]),
            retirement,
            straight_loan,
            installment_loan,
            money(emp[:employer_contributions_total]),
            money(emp[:total_deductions]),
            money(emp[:net_pay]),
            money(emp[:employer_payroll_cost]),
            emp[:check_number],
            money(PayrollRegisterReconciliation.non_taxable_additions(emp))
          ]
        end

        def ceo_payroll_register_total_row(rows)
          [
            nil, "TOTAL", nil, nil,
            sum_column(rows, 4),
            sum_column(rows, 5),
            sum_column(rows, 6),
            sum_column(rows, 7),
            sum_column(rows, 8),
            sum_column(rows, 9),
            sum_column(rows, 10),
            sum_column(rows, 11),
            sum_column(rows, 12),
            sum_column(rows, 13),
            sum_column(rows, 14),
            sum_column(rows, 15),
            sum_column(rows, 16),
            sum_column(rows, 17),
            sum_column(rows, 18),
            sum_column(rows, 19),
            sum_column(rows, 20),
            sum_column(rows, 21),
            sum_column(rows, 22),
            sum_column(rows, 23),
            sum_column(rows, 24),
            sum_column(rows, 25),
            nil,
            sum_column(rows, 27)
          ]
        end

        def sum_column(rows, index)
          money(rows.sum { |row| row[index].to_f })
        end

        def money(value)
          BigDecimal(value.to_s.presence || "0").round(2).to_f
        rescue ArgumentError, TypeError
          0.0
        end

        def ceo_employment_type(emp)
          emp[:employment_type].to_s == "salary" ? "Salary" : "Hourly"
        end

        def ceo_regular_hours(emp)
          return emp[:hours_worked].to_f unless emp[:employment_type].to_s == "salary"

          scheduled = emp[:scheduled_hours].to_f
          scheduled.positive? ? scheduled : emp[:hours_worked].to_f
        end

        def ceo_hourly_pay(emp)
          return 0.0 unless emp[:employment_type].to_s == "hourly"

          wage_earnings = Array(emp[:earnings_breakdown]).select do |earning|
            earning[:category].to_s.in?(%w[regular overtime])
          end
          amount = wage_earnings.sum { |earning| earning[:amount].to_f }
          return money(amount) if amount.nonzero?

          rate = emp[:pay_rate].to_f
          money((emp[:hours_worked].to_f * rate) + (emp[:overtime_hours].to_f * rate * 1.5))
        end

        def ceo_salary_pay(emp)
          return 0.0 unless emp[:employment_type].to_s == "salary"

          salary_earnings = Array(emp[:earnings_breakdown]).select do |earning|
            earning[:category].to_s == "salary"
          end
          amount = salary_earnings.sum { |earning| earning[:amount].to_f }
          return money(amount) if amount.nonzero?

          taxable_additions = emp[:bonus].to_f + emp[:reported_tips].to_f + emp[:custom_earnings_total].to_f + emp[:payroll_field_taxable_additions_total].to_f
          money([ emp[:gross_pay].to_f - taxable_additions, 0.0 ].max)
        end

        def ceo_tip_columns(emp)
          components = Array(emp[:tip_components]).filter_map do |component|
            row = component.respond_to?(:to_h) ? component.to_h.with_indifferent_access : {}
            amount = row[:amount].to_f
            next unless amount.positive?

            { bucket: ceo_tip_bucket(row[:label]), amount: amount }
          end
          return [ money(emp[:reported_tips]), 0.0 ] if components.empty?

          if components.any? { |component| component[:bucket] }
            tips_1 = components.select { |component| component[:bucket] == 1 }.sum { |component| component[:amount] }
            tips_2 = components.select { |component| component[:bucket] == 2 }.sum { |component| component[:amount] }
            unassigned = components.reject { |component| component[:bucket] }
            unassigned.each do |component|
              tips_1.zero? ? tips_1 += component[:amount] : tips_2 += component[:amount]
            end
            return [ money(tips_1), money(tips_2) ]
          end

          [ money(components.first[:amount]), money(components.drop(1).sum { |component| component[:amount] }) ]
        end

        def ceo_tip_bucket(label)
          normalized = label.to_s.downcase.gsub(/[^a-z0-9]+/, "")
          return 1 if normalized.in?(%w[tip1 tips1 week1 week1tip week1tips])
          return 2 if normalized.in?(%w[tip2 tips2 week2 week2tip week2tips])

          nil
        end

        def payroll_register_review_sheet(simple_register)
          rows = [ [ "Severity", "Employee", "Issue", "Detail" ] ] + simple_register[:review].map do |row|
            [ row[:severity], row[:employee], row[:issue], row[:detail] ]
          end
          { name: "Register Review", rows: rows }
        end

        def payroll_register_review_rows(report, ceo_rows)
          rows = PayrollRegisterReconciliation.review_rows(report).map { |entry| entry.values_at(:severity, :employee, :issue, :detail) }
          Array(report[:contractors]).each do |contractor|
            rows << [ "Info", contractor[:employee_name], "Contractor shown separately from employee register", "Contractors remain available on the Contractors/detail sheets." ]
          end

          Array(report[:employees]).each_with_index do |emp, index|
            row = ceo_rows[index]
            displayed_gross = row[8].to_f + row[11].to_f + row[12].to_f
            gross_diff = money(emp[:gross_pay].to_f - displayed_gross)
            if gross_diff.nonzero?
              rows << [ "Review", emp[:employee_name], "Gross pay includes components outside hourly/salary/tips columns", "Difference: #{format('$%.2f', gross_diff)}. Review bonus, custom earnings, recurring/manual adjustments, payroll fields, or non-taxable pay on detail sheets." ]
            end

            displayed_deductions = simple_register_deductions_total(emp)
            deduction_diff = money(emp[:total_deductions].to_f - displayed_deductions)
            if deduction_diff.nonzero?
              rows << [ "Review", emp[:employee_name], "Total deductions include components outside the displayed columns", "Difference: #{format('$%.2f', deduction_diff)}. Review insurance, custom deductions, recurring/manual adjustments, payroll fields, Roth, garnishments, or other deductions on detail sheets." ]
            end

            tip_components_total = Array(emp[:tip_components]).sum { |component| component[:amount].to_f }
            if tip_components_total.positive? && money(tip_components_total - emp[:reported_tips].to_f).abs > 0.01
              rows << [ "Review", emp[:employee_name], "Tip components do not tie to reported tips", "Components: #{format('$%.2f', tip_components_total)}; reported tips: #{format('$%.2f', emp[:reported_tips].to_f)}." ]
            end

            if emp[:tips_paid_out].to_f.positive? && money(emp[:reported_tips].to_f - emp[:tips_paid_out].to_f) < -0.01
              rows << [ "Review", emp[:employee_name], "Tips paid out exceed reported taxable tips", "Tips out: #{format('$%.2f', emp[:tips_paid_out].to_f)}; reported tips: #{format('$%.2f', emp[:reported_tips].to_f)}. Confirm paid-out tips are included in taxable gross before filing." ]
            end

            rows << [ "Review", emp[:employee_name], "Holiday/PTO hours present", "The employee register shows regular and OT hours; review detail sheets for holiday/PTO." ] if emp[:holiday_hours].to_f.positive? || emp[:pto_hours].to_f.positive?
            rows << [ "Review", emp[:employee_name], "Roth retirement present", "Retirement column includes Roth and traditional employee retirement." ] if emp[:roth_retirement_payment].to_f.positive?
            rows << [ "Review", emp[:employee_name], "Payroll fields present", "Review Payroll Fields Detail for itemized field treatment." ] if Array(emp[:payroll_field_entries]).any? { |entry| entry[:amount].to_f.positive? }
            rows << [ "Review", emp[:employee_name], "Recurring or manual adjustments present", "Review Payroll Adjustments Detail for the itemized amount, treatment, and saved source." ] if Array(emp[:payroll_adjustments]).any? { |entry| entry[:amount].to_f.positive? }
          end

          rows
        end

        def simple_register_deductions_total(emp)
          money(
            emp[:tips_paid_out].to_f + emp[:withholding_tax].to_f + emp[:additional_withholding].to_f +
              emp[:social_security_tax].to_f + emp[:medicare_tax].to_f +
              emp[:total_retirement_payment].to_f + emp[:straight_loan_deduction].to_f + emp[:installment_loan_payment].to_f
          )
        end

        PAYROLL_SUMMARY_BY_EMPLOYEE_HEADERS = [
          "Last Name", "First Name", "Employee Name", "Type", "Gross Pay",
          "Reported Tips", "Tips Paid Out", "Bonus", "Custom Earnings",
          "Base #{PayrollLabels::INCOME_TAX_WITHHELD}", "SS Tax", "Medicare Tax", "401(k)", "Roth 401(k)",
          "Loan Deduction", "Insurance", "Custom Deductions", "Total Deductions", "Net Pay",
          "Employer SS", "Employer Medicare", "Employer Match",
          "Employer Roth Match", "Total Payroll Cost", PayrollLabels::ADDITIONAL_WITHHOLDING, "Total #{PayrollLabels::INCOME_TAX_WITHHELD}", "Non-Taxable Additions (Total)"
        ].freeze

        def payroll_summary_by_employee_sheets(report, pay_period = nil)
          pay_period ||= PayPeriod.find_by(id: report_value(report, :pay_period, :id))
          employees = Array(report[:employees])
          contractors = Array(report[:contractors])
          summary_rows = employees.map { |emp| payroll_summary_by_employee_row(emp) }
          sheets = []
          sheets << quickbooks_payroll_summary_sheet(pay_period) if pay_period
          sheets += [
            { name: "Employee Summary", rows: [ PAYROLL_SUMMARY_BY_EMPLOYEE_HEADERS ] + summary_rows },
            payroll_summary_totals_sheet(report[:summary] || {}),
            earnings_breakdown_sheet(report),
            deductions_breakdown_sheet(report),
            payroll_adjustment_breakdown_sheet(report),
            payroll_adjustment_totals_sheet(report),
            payroll_field_breakdown_sheet(report),
            payroll_field_totals_sheet(report)
          ]
          if contractors.any?
            sheets << { name: "Contractor Summary", rows: [ PAYROLL_SUMMARY_BY_EMPLOYEE_HEADERS ] + contractors.map { |emp| payroll_summary_by_employee_row(emp) } }
            sheets << payroll_summary_totals_sheet(
              payroll_summary_totals_for_items(contractors),
              name: "Contractor Totals",
              count_label: "Contractors"
            )
          end
          sheets << report_info_sheet(report, title: "Payroll Summary by Employee")
          sheets
        end

        def quickbooks_payroll_summary_sheet(pay_period)
          qb = QuickbooksPayrollReportData.new(pay_period, client_view: client_report_view?)
          items = qb.items
          headers = [ "Item", "Total" ] + items.map { |item| qb.qb_employee_name(item.employee) }
          rows = [ [ pay_period.company.name ], [ "Payroll summary by employee report" ], [ qb.qb_date_range_label ], [], headers ]

          add_qb_matrix_row(rows, "Hours - total", items.sum { |item| item.total_hours.to_f }, items.map { |item| item.total_hours.to_f })
          qb.aggregate_lines(items.flat_map { |item| qb.earnings_lines_for(item) }).select { |line| line.hours.to_f.nonzero? && line.label != "Gross" }.each do |line|
            add_qb_matrix_row(rows, "Hours - #{line.label}", line.hours.to_f, items.map { |item| (qb.earnings_lines_for(item).find { |candidate| candidate.label == line.label }&.hours || 0).to_f })
          end

          add_qb_matrix_row(rows, "Gross pay - total", items.sum { |item| item.gross_pay.to_f }, items.map { |item| item.gross_pay.to_f })
          qb.aggregate_lines(items.flat_map { |item| qb.earnings_lines_for(item).drop(1) }).each do |line|
            add_qb_matrix_row(rows, "Gross pay - #{line.label}", line.amount.to_f, items.map { |item| (qb.earnings_lines_for(item).find { |candidate| candidate.label == line.label }&.amount || 0).to_f })
          end
          pre_tax_labels = qb.aggregate_lines(items.flat_map { |item| qb.pre_tax_retirement_deduction_lines_for(item) }).map(&:label)
          add_qb_matrix_row(rows, "Pre-tax / retirement deductions - total", -items.sum { |item| qb.pre_tax_retirement_deduction_lines_for(item).sum { |line| line.amount.to_f } }, items.map { |item| -qb.pre_tax_retirement_deduction_lines_for(item).sum { |line| line.amount.to_f } })
          pre_tax_labels.each do |label|
            add_qb_matrix_row(rows, "Pre-tax / retirement deductions - #{label}", -items.sum { |item| qb.pre_tax_retirement_deduction_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } }, items.map { |item| -qb.pre_tax_retirement_deduction_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } })
          end
          add_qb_matrix_row(rows, "Adjusted gross", items.sum { |item| qb.employee_adjusted_gross(item) }, items.map { |item| qb.employee_adjusted_gross(item) })

          add_qb_matrix_row(rows, "Other pay - total", items.sum { |item| qb.other_pay_lines_for(item).sum { |line| line.amount.to_f } }, items.map { |item| qb.other_pay_lines_for(item).sum { |line| line.amount.to_f } })
          qb.aggregate_lines(items.flat_map { |item| qb.other_pay_lines_for(item) }).each do |line|
            add_qb_matrix_row(rows, "Other pay - #{line.label}", line.amount.to_f, items.map { |item| (qb.other_pay_lines_for(item).find { |candidate| candidate.label == line.label }&.amount || 0).to_f })
          end

          add_qb_matrix_row(rows, "Employee taxes & deductions - total", -items.sum { |item| qb.employee_tax_total(item) + qb.employee_after_tax_total(item) }, items.map { |item| -(qb.employee_tax_total(item) + qb.employee_after_tax_total(item)) })
          add_qb_matrix_row(rows, "Employee taxes - total", -items.sum { |item| qb.employee_tax_total(item) }, items.map { |item| -qb.employee_tax_total(item) })
          tax_labels = qb.aggregate_lines(items.flat_map { |item| qb.employee_tax_lines_for(item) }).map(&:label)
          tax_labels.each do |label|
            add_qb_matrix_row(rows, "Employee taxes - #{label}", -items.sum { |item| qb.employee_tax_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } }, items.map { |item| -qb.employee_tax_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } })
          end
          after_tax_labels = qb.aggregate_lines(items.flat_map { |item| qb.after_tax_deduction_lines_for(item) }).map(&:label)
          add_qb_matrix_row(rows, "Employee after-tax deductions - total", -items.sum { |item| qb.employee_after_tax_total(item) }, items.map { |item| -qb.employee_after_tax_total(item) })
          after_tax_labels.each do |label|
            add_qb_matrix_row(rows, "Employee after-tax deductions - #{label}", -items.sum { |item| qb.after_tax_deduction_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } }, items.map { |item| -qb.after_tax_deduction_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } })
          end

          add_qb_matrix_row(rows, "Net pay", items.sum { |item| item.net_pay.to_f }, items.map { |item| item.net_pay.to_f })
          add_qb_matrix_row(rows, "Employer taxes & contributions - total", items.sum { |item| qb.employer_tax_total(item) + qb.employer_contribution_total(item) }, items.map { |item| qb.employer_tax_total(item) + qb.employer_contribution_total(item) })
          add_qb_matrix_row(rows, "Employer taxes - total", items.sum { |item| qb.employer_tax_total(item) }, items.map { |item| qb.employer_tax_total(item) })
          add_qb_matrix_row(rows, "Employer taxes - Social Security Employer", items.sum { |item| item.employer_social_security_tax.to_f }, items.map { |item| item.employer_social_security_tax.to_f })
          add_qb_matrix_row(rows, "Employer taxes - Medicare Employer", items.sum { |item| item.employer_medicare_tax.to_f }, items.map { |item| item.employer_medicare_tax.to_f })
          employer_labels = qb.aggregate_lines(items.flat_map { |item| qb.employer_contribution_lines_for(item) }).map(&:label)
          add_qb_matrix_row(rows, "Company contributions - total", items.sum { |item| qb.employer_contribution_total(item) }, items.map { |item| qb.employer_contribution_total(item) })
          employer_labels.each do |label|
            add_qb_matrix_row(rows, "Company contributions - #{label}", items.sum { |item| qb.employer_contribution_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } }, items.map { |item| qb.employer_contribution_lines_for(item).select { |line| line.label == label }.sum { |line| line.amount.to_f } })
          end
          costs = items.map { |item| qb.total_payroll_cost(item) }
          add_qb_matrix_row(rows, "Total payroll cost", costs.sum(0.to_d), costs)

          { name: "QB Summary Matrix", rows: rows }
        end

        def add_qb_matrix_row(rows, label, total, values)
          rows << [ label, total ] + values
        end

        def payroll_summary_by_employee_row(emp)
          [
            emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
            employment_type_label(emp[:employment_type]), emp[:gross_pay], emp[:reported_tips], emp[:tips_paid_out],
            emp[:bonus], emp[:custom_earnings_total], emp[:withholding_tax],
            emp[:social_security_tax], emp[:medicare_tax], PayrollRegisterReconciliation.traditional_retirement(emp),
            PayrollRegisterReconciliation.roth_retirement(emp), emp[:loan_deduction], emp[:insurance_payment],
            emp[:custom_deductions_total], emp[:total_deductions], emp[:net_pay], emp[:employer_social_security_tax],
            emp[:employer_medicare_tax], emp[:employer_retirement_match],
            emp[:employer_roth_retirement_match], emp.fetch(:employer_payroll_cost), emp[:additional_withholding],
            money(emp[:withholding_tax].to_d + emp[:additional_withholding].to_d),
            PayrollRegisterReconciliation.non_taxable_additions(emp)
          ]
        end

        def payroll_summary_totals_sheet(summary, name: "Totals", count_label: "Employees")
          rows = [
            [ "Metric", "Amount" ],
            [ count_label, summary[:employee_count] ],
            [ "Gross Pay", summary[:total_gross] ],
            [ "Non-Taxable Additions (Total)", summary[:total_non_taxable_additions] ],
            [ "Reported Tips", summary[:total_reported_tips] ],
            [ "Tips Paid Out", summary[:total_tips_paid_out] ],
            [ "Bonus", summary[:total_bonus] ],
            [ "Custom Earnings", summary[:total_custom_earnings] ],
            [ "Custom Deductions", summary[:total_custom_deductions] ],
            [ "Payroll Field Taxable Additions", summary[:total_payroll_field_taxable_additions] ],
            [ "Payroll Field Non-Taxable Additions", summary[:total_payroll_field_non_taxable_additions] ],
            [ "Payroll Field Pre-Tax Deductions", summary[:total_payroll_field_pre_tax_deductions] ],
            [ "Payroll Field Post-Tax Deductions", summary[:total_payroll_field_post_tax_deductions] ],
            [ "Payroll Field Employer Contributions", summary[:total_payroll_field_employer_contributions] ],
            [ "Base #{PayrollLabels::INCOME_TAX_WITHHELD}", summary[:total_withholding] ],
            [ PayrollLabels::ADDITIONAL_WITHHOLDING, summary[:total_additional_withholding] ],
            [ "Total #{PayrollLabels::INCOME_TAX_WITHHELD}", money(summary[:total_withholding].to_d + summary[:total_additional_withholding].to_d) ],
            [ "SS Tax", summary[:total_social_security] ],
            [ "Medicare Tax", summary[:total_medicare] ],
            [ "401(k)", summary[:total_traditional_retirement] ],
            [ "Roth 401(k)", summary[:total_roth_retirement] ],
            [ "Employer Match", summary[:total_employer_traditional_retirement] ],
            [ "Employer Roth Match", summary[:total_employer_roth_retirement] ],
            [ "Total Deductions", summary[:total_deductions] ],
            [ "Net Pay", summary[:total_net] ],
            [ "Total Payroll Cost", summary[:total_employer_payroll_cost] ]
          ]
          { name: name, rows: rows }
        end

        def payroll_summary_totals_for_items(items)
          {
            employee_count: items.length,
            total_gross: items.sum { |item| item[:gross_pay].to_f },
            total_non_taxable_additions: items.sum(0.to_d) { |item| PayrollRegisterReconciliation.non_taxable_additions(item) },
            total_reported_tips: items.sum { |item| item[:reported_tips].to_f },
            total_tips_paid_out: items.sum { |item| item[:tips_paid_out].to_f },
            total_bonus: items.sum { |item| item[:bonus].to_f },
            total_custom_earnings: items.sum { |item| item[:custom_earnings_total].to_f },
            total_custom_deductions: items.sum { |item| item[:custom_deductions_total].to_f },
            total_payroll_field_taxable_additions: items.sum { |item| item[:payroll_field_taxable_additions_total].to_f },
            total_payroll_field_non_taxable_additions: items.sum { |item| item[:payroll_field_non_taxable_additions_total].to_f },
            total_payroll_field_pre_tax_deductions: items.sum { |item| item[:payroll_field_pre_tax_deductions_total].to_f },
            total_payroll_field_post_tax_deductions: items.sum { |item| item[:payroll_field_post_tax_deductions_total].to_f },
            total_payroll_field_employer_contributions: items.sum { |item| item[:payroll_field_employer_contributions_total].to_f },
            total_withholding: items.sum { |item| item[:withholding_tax].to_f },
            total_additional_withholding: items.sum { |item| item[:additional_withholding].to_f },
            total_social_security: items.sum { |item| item[:social_security_tax].to_f },
            total_medicare: items.sum { |item| item[:medicare_tax].to_f },
            total_traditional_retirement: items.sum(0.to_d) { |item| PayrollRegisterReconciliation.traditional_retirement(item) },
            total_roth_retirement: items.sum(0.to_d) { |item| PayrollRegisterReconciliation.roth_retirement(item) },
            total_employer_traditional_retirement: items.sum { |item| item[:employer_retirement_match].to_f },
            total_employer_roth_retirement: items.sum { |item| item[:employer_roth_retirement_match].to_f },
            total_deductions: items.sum { |item| item[:total_deductions].to_f },
            total_net: items.sum { |item| item[:net_pay].to_f },
            total_employer_payroll_cost: items.sum(0.to_d) { |item| item.fetch(:employer_payroll_cost).to_d }
          }
        end

        def payroll_export_row(emp)
          [
            emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
            emp[:department_name], employment_type_label(emp[:employment_type]), emp[:pay_rate],
            emp[:hours_worked], emp[:overtime_hours], emp[:holiday_hours], emp[:pto_hours],
            emp[:reported_tips], emp[:tips_paid_out], emp[:bonus], emp[:custom_earnings_total],
            emp[:non_taxable_pay], emp[:gross_pay], emp[:withholding_tax], emp[:additional_withholding],
            emp[:social_security_tax], emp[:medicare_tax], emp[:employer_social_security_tax],
            emp[:employer_medicare_tax], PayrollRegisterReconciliation.traditional_retirement(emp), PayrollRegisterReconciliation.roth_retirement(emp),
            emp[:employer_retirement_match], emp[:employer_roth_retirement_match],
            emp[:straight_loan_deduction], emp[:installment_loan_payment], emp[:employer_contributions_total], emp[:employer_payroll_cost],
            emp[:insurance_payment], emp[:custom_deductions_total], emp[:total_deductions],
            emp[:net_pay], emp[:check_number], emp[:check_date],
            payroll_rate_basis(emp), money(emp[:withholding_tax].to_d + emp[:additional_withholding].to_d),
            emp[:combined_hours].present? ? emp[:combined_hours].to_d : %i[hours_worked overtime_hours holiday_hours pto_hours].sum(0.to_d) { |key| emp[key].to_d },
            PayrollRegisterReconciliation.non_taxable_additions(emp)
          ]
        end

        def payroll_rate_basis(employee)
          PayrollRateBasis.describe(employee)
        end

        def earnings_breakdown_sheet(report)
          rows = [ [ "Last Name", "First Name", "Employee Name", "Category", "Label", "Hours", "Rate", "Amount" ] ]
          (Array(report[:employees]) + Array(report[:contractors])).each do |emp|
            Array(emp[:earnings_breakdown]).each do |earning|
              rows << [
                emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
                earning[:category], earning[:label], earning[:hours], earning[:rate], earning[:amount]
              ]
            end
          end
          { name: "Earnings Detail", rows: rows }
        end

        def deductions_breakdown_sheet(report)
          rows = [ [ "Last Name", "First Name", "Employee Name", "Category", "Label", "Deduction Type", "Amount" ] ]
          (Array(report[:employees]) + Array(report[:contractors])).each do |emp|
            Array(emp[:deductions_breakdown]).each do |deduction|
              rows << [
                emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
                deduction[:category], deduction[:label], deduction[:deduction_type], deduction[:amount]
              ]
            end
          end
          { name: "Deductions Detail", rows: rows }
        end

        def payroll_field_breakdown_sheet(report)
          rows = [ [ "Last Name", "First Name", "Employee Name", "Kind", "Tax Treatment", "Category", "Report Group", "Field", "Source", "Employee Paid", "Employer Paid", "Amount" ] ]
          (Array(report[:employees]) + Array(report[:contractors])).each do |emp|
            Array(emp[:payroll_field_entries]).each do |entry|
              rows << [
                emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
                entry[:kind], entry[:tax_treatment], entry[:category], report_group_label(entry[:reporting_group]), entry[:label], entry[:source],
                entry[:employee_paid], entry[:employer_paid], entry[:amount]
              ]
            end
          end
          { name: "Payroll Fields Detail", rows: rows }
        end

        def payroll_adjustment_breakdown_sheet(report)
          export = payroll_adjustment_export(report)
          rows = [ [ "Last Name", "First Name", "Employee Name", "Kind", "Tax Treatment", "Adjustment", "Source", "Notes", "Amount" ] ]
          (Array(report[:employees]) + Array(report[:contractors])).each do |emp|
            export.entries_for(emp).each do |entry|
              rows << [
                emp[:employee_last_name], emp[:employee_first_name], emp[:employee_name],
                entry[:kind], entry[:treatment], entry[:label], entry[:source], entry[:notes], entry[:amount]
              ]
            end
          end
          { name: "Payroll Adjustments Detail", rows: rows }
        end

        def payroll_adjustment_totals_sheet(report)
          rows = [ [ "Adjustment ID", "Kind", "Tax Treatment", "Adjustment", "Source", "Amount" ] ]
          payroll_adjustment_export(report).grouped_totals.each do |entry|
            rows << [ entry[:identity], entry[:kind], entry[:treatment], entry[:label], entry[:source], entry[:amount] ]
          end
          { name: "Payroll Adjustments Totals", rows: rows }
        end

        def payroll_adjustment_export(report)
          PayrollAdjustmentExport.new(Array(report[:employees]) + Array(report[:contractors]))
        end

        def payroll_field_totals_sheet(report)
          entries = (Array(report[:employees]) + Array(report[:contractors])).flat_map { |emp| Array(emp[:payroll_field_entries]) }
          rows = [ [ "Field ID", "Kind", "Tax Treatment", "Category", "Report Group", "Field", "Employee Paid", "Employer Paid", "Amount" ] ]
          entries.group_by { |entry| payroll_field_export_key(entry) }.sort_by { |key, _| key.map(&:to_s) }.each do |key, grouped|
            entry = grouped.first
            amount = grouped.sum(BigDecimal("0")) { |item| BigDecimal(item[:amount].to_s.presence || "0") }
            rows << [ key.join(":"), entry[:kind], entry[:tax_treatment], entry[:category], report_group_label(entry[:reporting_group]), entry[:label], entry[:employee_paid], entry[:employer_paid], amount ]
          end
          { name: "Payroll Fields Totals", rows: rows }
        end

        def employee_pay_history_field_breakdown_sheet(report)
          rows = [ [ "Pay Date", "Period", "Kind", "Tax Treatment", "Category", "Report Group", "Field", "Employee Paid", "Employer Paid", "Amount" ] ]
          Array(report[:history]).each do |item|
            Array(item[:payroll_field_entries]).each do |entry|
              rows << [ item[:pay_date], item[:period_description], entry[:kind], entry[:tax_treatment], entry[:category], report_group_label(entry[:reporting_group]), entry[:label], entry[:employee_paid], entry[:employer_paid], entry[:amount] ]
            end
          end
          { name: "Payroll Fields", rows: rows }
        end

        def employee_pay_history_sheets(report)
          rows = [ [
            "Source", "Record Type", "Pay Date", "Period", "Regular Hours", "Overtime Hours", "Holiday Hours", "PTO Hours",
            "Reported Tips", "Tips Paid Out", "Bonus", "Custom Earnings", "Custom Deductions", "Gross Pay",
            PayrollLabels::INCOME_TAX, PayrollLabels::ADDITIONAL_WITHHOLDING, PayrollLabels::INCOME_TAX_WITHHELD,
            "SS Tax", "Medicare Tax", "Total Deductions", "Net Pay", "Check Number", "Payment method", "Combined Hours", "Basis"
          ] ]
          Array(report[:history]).each do |item|
            rows << [
              item.dig(:source, :label), item[:record_type], item[:pay_date], item[:period_description], item[:hours_worked], item[:overtime_hours],
              item[:holiday_hours], item[:pto_hours], item[:reported_tips], item[:tips_paid_out],
              item[:bonus], item[:custom_earnings_total], item[:custom_deductions_total], item[:gross_pay], item[:withholding_tax],
              item[:additional_withholding], item[:total_income_tax_withheld],
              item[:social_security_tax], item[:medicare_tax], item[:total_deductions], item[:net_pay],
              item[:check_number], PayrollPaymentLabel.history_row(item), item[:total_hours], item[:basis_label]
            ]
          end
          [
            { name: "Pay History", rows: rows },
            { name: "Period Summary", rows: employee_period_summary_rows(report) },
            payroll_source_summary_sheet(report),
            employee_pay_history_field_breakdown_sheet(report),
            report_info_sheet(report, title: "Employee Pay History")
          ]
        end

        def employee_period_summary_rows(report)
          summary = report[:summary] || report[:ytd] || {}
          period = report[:period] || {}
          [
            [ "Metric", "Amount" ],
            [ "Basis", "Pay date" ],
            [ "Start Date", period[:start_date] ],
            [ "End Date", period[:end_date] ],
            [ "Payroll Count", summary[:payroll_count] ],
            [ "Gross Pay", summary[:gross_pay] ],
            [ "Custom Earnings", summary[:custom_earnings_total] ],
            [ "Payroll Field Taxable Additions", summary[:payroll_field_taxable_additions_total] ],
            [ "Payroll Field Non-Taxable Additions", summary[:payroll_field_non_taxable_additions_total] ],
            [ "Payroll Field Pre-Tax Deductions", summary[:payroll_field_pre_tax_deductions_total] ],
            [ "Payroll Field Post-Tax Deductions", summary[:payroll_field_post_tax_deductions_total] ],
            [ "Payroll Field Employer Contributions", summary[:payroll_field_employer_contributions_total] ],
            [ PayrollLabels::INCOME_TAX, summary[:base_withholding_tax] ],
            [ PayrollLabels::ADDITIONAL_WITHHOLDING, summary[:additional_withholding] ],
            [ PayrollLabels::INCOME_TAX_WITHHELD, summary[:withholding_tax] ],
            [ "SS Tax", summary[:social_security_tax] ],
            [ "Medicare Tax", summary[:medicare_tax] ],
            [ "401(k)", summary[:retirement] ],
            [ "Roth 401(k)", summary[:roth_retirement] ],
            [ "Tips", summary[:tips] ],
            [ "Tips Paid Out", summary[:tips_paid_out] ],
            [ "Bonus", summary[:bonus] ],
            [ "Total Deductions", summary[:total_deductions] ],
            [ "Custom Deductions", summary[:custom_deductions_total] ],
            [ "Net Pay", summary[:net_pay] ],
            [ "Combined Hours", summary[:combined_hours] ]
          ]
        end

        def tax_summary_sheets(report)
          totals = report[:totals] || {}
          rows = [ [ "Category", "Amount" ] ]
          totals.except(:base_withholding_tax, :additional_withholding).each do |key, value|
            rows << [ key == :withholding_tax ? PayrollLabels::INCOME_TAX : key.to_s.humanize, value ]
          end
          rows += [
            [ "Payroll Source", report.dig(:source, :statement) || report.dig(:source, :label) ],
            [ "Base #{PayrollLabels::INCOME_TAX}", totals[:base_withholding_tax] ],
            [ PayrollLabels::ADDITIONAL_WITHHOLDING, totals[:additional_withholding] ]
          ]
          meta = [ [ "Field", "Value" ], [ "Year", report.dig(:period, :year) ], [ "Quarter", report.dig(:period, :quarter) ], [ "Pay Periods", report[:pay_periods_included] ], [ "Employees", report[:employee_count] ] ]
          [
            { name: "Summary", rows: rows },
            { name: "Meta", rows: meta },
            payroll_field_totals_for_report_sheet(report),
            report_info_sheet(report.except(:source), title: "Tax Summary")
          ]
        end

        def employer_liability_sheets(report)
          totals = report[:totals] || {}
          employer_total = totals[:social_security_employer].to_d + totals[:medicare_employer].to_d
          rows = [
            [ "Category", "Amount" ],
            [ "Gross Wages", totals[:gross_wages] ],
            [ "Employer Social Security", totals[:social_security_employer] ],
            [ "Employer Medicare", totals[:medicare_employer] ],
            [ "Total Employer Tax Liability", employer_total ]
          ]
          if (statement = report.dig(:source, :statement))
            rows << [ statement, nil ]
          end
          [
            { name: "Employer Liability", rows: rows },
            {
              name: "Report Details",
              rows: [
                [ "Field", "Value" ],
                [ "Company", report.dig(:meta, :company_name) ],
                [ "Period", report.dig(:period, :label) ],
                [ "Pay-date start", report.dig(:period, :start_date) ],
                [ "Pay-date end", report.dig(:period, :end_date) ],
                [ "Pay periods included", report[:pay_periods_included] ],
                [ "Employees included", report[:employee_count] ],
                [ "Basis", "Committed payroll by pay date" ]
              ]
            },
            report_info_sheet(
              report.except(:source),
              title: "Employer Tax Liability",
              description: "Employer-side Social Security and Medicare obligations for the selected pay-date period."
            )
          ]
        end

        def report_period_filename_token(report)
          year = report.dig(:period, :year)
          quarter = report.dig(:period, :quarter)
          return "#{year}_q#{quarter}" if year.present? && quarter.present?

          start_date = report.dig(:period, :start_date)
          end_date = report.dig(:period, :end_date)
          return "#{start_date}_to_#{end_date}" if start_date.present? && end_date.present?

          year.presence || "report"
        end

        # bridged_fields is a list for the screen (imported_basis names them),
        # and total_hours repeats combined_hours, which is shown instead.
        def company_totals_rows(report)
          (report[:company_totals] || {}).except(:bridged_fields, :total_hours)
        end

        # Presentation only: spreadsheet exports retain their numeric cells.
        def ytd_summary_pdf_sheets(report)
          ytd_summary_sheets(report).map do |sheet|
            next sheet unless sheet[:name] == "Company Totals"

            rows = company_totals_rows(report).map do |key, value|
              label = case key.to_sym
              when :source_labeled_after_tax_401k_in_pretax_bucket
                "401(k) after-tax (imported as pre-tax)"
              when :withholding_tax then PayrollLabels::INCOME_TAX_WITHHELD
              when :base_withholding_tax then PayrollLabels::INCOME_TAX
              when :additional_withholding then PayrollLabels::ADDITIONAL_WITHHOLDING
              when :worked_hours then "Regular hours"
              when :imported_basis then "Imported figures"
              when :social_security_tax then "Social Security tax"
              when :medicare_tax then "Medicare tax"
              when :retirement then "Traditional 401(k)"
              when :roth_retirement then "Roth 401(k)"
              else key.to_s.humanize
              end
              display = case key.to_sym
              when :period_basis then value.to_s.humanize
              when :imported_basis then UnifiedPayrollReporting.basis_label(value)
              when :year, :start_date, :end_date then value
              when :total_hours, :worked_hours, :total_overtime_hours, :combined_hours
                ActiveSupport::NumberHelper.number_to_delimited(format("%.2f", value.to_d))
              else
                key.to_s.end_with?("_count") ? value : ActiveSupport::NumberHelper.number_to_currency(value.to_d, precision: 2)
              end
              [ label, display ]
            end
            sheet.merge(rows: [ [ "Field", "Value" ], *rows ])
          end
        end

        def ytd_summary_sheets(report)
          component_columns = Array(report[:component_columns])
          provisional_column = report.dig(:meta, :provisional) ? [ "Payroll status" ] : []
          rows = [ [
            "Last Name", "First Name", "Employee Name", "Type", "Status", "Regular Hours", "Total OT Hours", "Gross Pay",
            "Custom Earnings", "Payroll Field Taxable Additions", "Payroll Field Non-Taxable Additions",
            "Payroll Field Pre-Tax Deductions", "Payroll Field Post-Tax Deductions", "Payroll Field Employer Contributions",
            "Tips", "Tips Paid Out", "Bonus (Included in Gross)", "Straight Loan (One-Time)", "Other Native Loans (Named/Recurring)",
            "Loan repayments (imported)", "Health Insurance (Native Fields + Historical Source)",
            "401(k) after-tax (imported as pre-tax)",
            "Employer Social Security", "Employer Medicare", "Other Employer Taxes", "Employer Taxes Total",
            "Employer Traditional 401(k) Match", "Employer Roth 401(k) Match", "Other Employer Contributions",
            "Employer Contributions", "Employer Taxes and Contributions Total", "Employer Payroll Cost", PayrollLabels::INCOME_TAX_WITHHELD, "SS Tax", "Medicare Tax",
            "401(k)", "Roth 401(k)", "Total Deductions", "Custom Deductions", "Net Pay", "Non-Taxable Additions (Total)"
          ] + component_columns.map { |column| "Breakdown Already Included - #{column[:label]}" } + provisional_column + [ "Combined Hours" ] ]
          Array(report[:employees]).each do |emp|
            rows << [
              emp[:last_name], emp[:first_name], emp[:name], employment_type_label(emp[:employment_type]), emp[:status],
              emp[:worked_hours], emp[:total_overtime_hours], emp[:gross_pay], emp[:custom_earnings_total], emp[:payroll_field_taxable_additions_total],
              emp[:payroll_field_non_taxable_additions_total], emp[:payroll_field_pre_tax_deductions_total],
              emp[:payroll_field_post_tax_deductions_total], emp[:payroll_field_employer_contributions_total],
              emp[:tips], emp[:tips_paid_out], emp[:bonus], emp[:straight_loan_deductions], emp[:installment_loan_payments],
              emp[:historical_loan_deductions_unclassified], emp[:health_insurance_deductions], emp[:source_labeled_after_tax_401k_in_pretax_bucket],
              emp[:employer_social_security_tax], emp[:employer_medicare_tax], emp[:other_employer_taxes], emp[:employer_taxes_total],
              emp[:employer_traditional_401k_match], emp[:employer_roth_401k_match], emp[:other_employer_contributions],
              emp[:employer_contributions], emp[:employer_taxes_and_contributions_total], emp[:employer_payroll_cost],
              emp[:withholding_tax], emp[:social_security_tax], emp[:medicare_tax],
              emp[:retirement], emp[:roth_retirement], emp[:total_deductions], emp[:custom_deductions_total], emp[:net_pay], emp[:non_taxable_additions_total],
              *component_columns.map { |column| emp.fetch(:component_values, {})[column[:key]] },
              *(provisional_column.empty? ? [] : [ "TEST ONLY — calculated, not paid" ]),
              emp[:combined_hours]
            ]
          end
          [
            { name: "Payroll Summary", rows: rows },
            { name: "Company Totals", rows: company_totals_rows(report).map { |key, value| [ key == :worked_hours ? "Regular hours" : key.to_s.humanize, value ] } },
            payroll_source_summary_sheet(report),
            payroll_field_totals_for_report_sheet(report),
            payroll_field_activity_for_report_sheet(report),
            report_info_sheet(
              report,
              title: "Payroll Summary by Pay Date",
              description: "Bonus is included in gross. Retirement and loan payments are included in deductions. Payroll field and source breakdown columns are views of these totals, not additional money."
            )
          ]
        end

        def report_component_review_warnings(items)
          client_report_view? ? [] : PayrollReportComponentReview.for_items(items)
        end

        def client_report_view?
          false
        end

        def annual_report_pay_periods
          PayPeriod.reportable_committed
        end

        def build_annual_payroll_summary
          AnnualPayrollSummary.new(company: Company.find(current_company_id), pay_period_scope: annual_report_pay_periods).call
        end

        def annual_payroll_summary_sheets(report)
          headers = [
            "Year", "Payrolls", "Paychecks", "Employees", "Hours", "Gross pay", "Non-taxable pay",
            "Adjusted gross", "Pre-tax deductions", "Employee taxes", "After-tax deductions", "Net pay",
            "Employer taxes", "Employer contributions", "Total payroll cost", "Cornerstone payrolls",
            "QuickBooks payrolls", "QuickBooks paychecks", "Opening summaries", "Ledger adjustments",
            "Excluded unlinked paychecks", "Excluded unlinked gross pay", "Excluded unlinked net pay"
          ]
          row_values = lambda do |row|
            [
              row[:year], row[:payroll_count], row[:paycheck_count], row[:employee_count], row[:hours],
              row[:gross_pay], row[:non_taxable_pay], row[:adjusted_gross], row[:pretax_deductions],
              row[:employee_taxes], row[:after_tax_deductions], row[:net_pay], row[:employer_taxes],
              row[:employer_contributions], row[:total_payroll_cost], row[:cornerstone_payroll_count],
              row[:quickbooks_payroll_count], row[:quickbooks_paycheck_count], row[:opening_summary_count],
              row[:adjustment_count], row[:excluded_unlinked_paycheck_count], row[:excluded_unlinked_gross_pay],
              row[:excluded_unlinked_net_pay]
            ]
          end
          annual_rows = [ headers ] + annual_payroll_summary_rows(report).map { |row| row_values.call(row) }
          note = annual_payroll_unconfirmed_note(report)
          annual_rows += [ [], [ note ] ] if note

          [
            { name: "Annual Totals", rows: annual_rows },
            annual_payroll_summary_information_sheet(report)
          ]
        end

        def annual_payroll_summary_pdf_sheets(report)
          rows = annual_payroll_summary_rows(report)
          sheets = [
            {
              name: "Annual Pay Totals",
              rows: [
                [ "Year", "Hours", "Gross pay", "Non-taxable pay", "Adjusted gross", "Pre-tax deductions",
                  "Employee taxes", "After-tax deductions", "Net pay" ],
                *rows.map do |row|
                  [ row[:year], annual_payroll_pdf_number(row[:hours]), annual_payroll_pdf_money(row[:gross_pay]),
                    annual_payroll_pdf_money(row[:non_taxable_pay]), annual_payroll_pdf_money(row[:adjusted_gross]),
                    annual_payroll_pdf_money(row[:pretax_deductions]), annual_payroll_pdf_money(row[:employee_taxes]),
                    annual_payroll_pdf_money(row[:after_tax_deductions]), annual_payroll_pdf_money(row[:net_pay]) ]
                end
              ]
            },
            {
              name: "Employer Cost and Payroll Sources",
              rows: [
                [ "Year", "Employer taxes", "Employer contributions", "Total payroll cost", "Cornerstone payrolls",
                  "QuickBooks payrolls", "QuickBooks paychecks", "Opening summaries", "Ledger adjustments" ],
                *rows.map do |row|
                  [ row[:year], annual_payroll_pdf_money(row[:employer_taxes]),
                    annual_payroll_pdf_money(row[:employer_contributions]), annual_payroll_pdf_money(row[:total_payroll_cost]),
                    row[:cornerstone_payroll_count], row[:quickbooks_payroll_count], row[:quickbooks_paycheck_count],
                    row[:opening_summary_count], row[:adjustment_count] ]
                end
              ]
            }
          ]

          if report.dig(:totals, :excluded_unlinked_paycheck_count).to_i.positive?
            sheets << {
              name: "Excluded Unlinked Imports",
              rows: [
                [ "Year", "Excluded paychecks", "Excluded gross pay", "Excluded net pay" ],
                *rows.map do |row|
                  [ row[:year], row[:excluded_unlinked_paycheck_count],
                    annual_payroll_pdf_money(row[:excluded_unlinked_gross_pay]),
                    annual_payroll_pdf_money(row[:excluded_unlinked_net_pay]) ]
                end
              ]
            }
          end

          sheets << annual_payroll_summary_information_sheet(report, note: annual_payroll_unconfirmed_note(report))
        end

        def annual_payroll_summary_rows(report)
          Array(report[:years]) + [ (report[:totals] || {}).merge(year: "All years") ]
        end

        def annual_payroll_pdf_money(value)
          ActiveSupport::NumberHelper.number_to_currency(value.to_d, precision: 2)
        end

        def annual_payroll_pdf_number(value)
          ActiveSupport::NumberHelper.number_to_rounded(
            value.to_d,
            precision: 4,
            strip_insignificant_zeros: true,
            delimiter: ","
          )
        end

        # note: shown here in the PDF only; the spreadsheet and CSV carry it
        # under their year rows, so each file says it once.
        def annual_payroll_summary_information_sheet(report, note: nil)
          totals = report[:totals] || {}
          rows = [
            [ "Field", "Value" ],
            [ "Company", report.dig(:meta, :company_name) ],
            [ "Period basis", "Pay date" ],
            [ "Generated at", report.dig(:meta, :generated_at) ],
            [ "Source handling", report[:source_statement] ],
            [ "Excluded unlinked gross pay", totals[:excluded_unlinked_gross_pay] ],
            [ "Excluded unlinked net pay", totals[:excluded_unlinked_net_pay] ]
          ]
          rows << [ "Employer amounts", note ] if note
          { name: "Report Information", rows: rows }
        end

        # The paychecks whose employer contributions couldn't be confirmed
        # (AnnualPayrollSummary counts each possible copy once), in the words
        # the client's and the staff screens use; nil when there are none.
        def annual_payroll_unconfirmed_note(report)
          count = report.dig(:totals, :unconfirmed_employer_paycheck_count).to_i
          return nil unless count.positive?

          if client_report_view?
            firm = Company.find_by(id: current_company_id)&.organization&.name.presence || "your payroll firm"
            "#{count == 1 ? '1 older paycheck has' : "#{count} older paychecks have"} employer amounts we couldn't confirm. " \
              "Ask #{firm} before using these totals."
          else
            "#{count == 1 ? '1 legacy paycheck has' : "#{count} legacy paychecks have"} ambiguous employer contribution history: " \
              "each possible copy is counted once. Reconcile #{count == 1 ? 'its' : 'their'} components before relying on these totals."
          end
        end

        def payroll_source_summary_sheet(report)
          summary = report[:source_summary] || {}
          cornerstone = summary[:cornerstone] || {}
          quickbooks = summary[:quickbooks] || {}
          bridge = summary[:historical_ytd_bridge] || {}
          adjustments = summary[:adjustments] || {}
          # Present only when the report includes prior-provider history, so
          # QuickBooks-only and native-only sheets keep their exact rows.
          prior_provider = summary[:prior_provider]
          prior_provider_rows = if prior_provider
            [
              [ "Prior-provider payrolls", prior_provider[:payroll_count] ],
              [ "Prior-provider paychecks", prior_provider[:paycheck_count] ],
              [ "Prior-provider opening summaries", prior_provider[:opening_summary_count] ],
              [ "Excluded unlinked prior-provider paychecks", prior_provider[:excluded_unlinked_paycheck_count] ],
              [ "Excluded unlinked prior-provider gross pay", prior_provider[:excluded_unlinked_gross_pay] ],
              [ "Excluded unlinked prior-provider net pay", prior_provider[:excluded_unlinked_net_pay] ]
            ]
          else
            []
          end
          {
            name: "Payroll Sources",
            rows: [
              [ "Field", "Value" ],
              [ "Basis", summary[:mode] ],
              [ "Cornerstone payrolls", cornerstone[:payroll_count] ],
              [ "Cornerstone paychecks", cornerstone[:paycheck_count] ],
              [ "QuickBooks payrolls", quickbooks[:payroll_count] ],
              [ "QuickBooks paychecks", quickbooks[:paycheck_count] ],
              [ "QuickBooks opening summaries", quickbooks[:opening_summary_count] ],
              [ "Excluded unlinked QuickBooks paychecks", quickbooks[:excluded_unlinked_paycheck_count] ],
              [ "Excluded unlinked QuickBooks gross pay", quickbooks[:excluded_unlinked_gross_pay] ],
              [ "Excluded unlinked QuickBooks net pay", quickbooks[:excluded_unlinked_net_pay] ],
              *prior_provider_rows,
              [ "Historical ledger adjustments", adjustments[:count] ],
              [ "Historical adjustment gross delta", adjustments[:gross_pay_delta] ],
              [ "Historical adjustment net delta", adjustments[:net_pay_delta] ],
              [ "Historical YTD bridge applied", bridge[:applied] ],
              [ "Historical YTD through pay date", bridge[:through_pay_date] ],
              [ "Source handling", summary[:source_statement] ]
            ]
          }
        end

        def payroll_field_totals_for_report_sheet(report)
          rows = [ [ "Field ID", "Field", "Kind", "Tax Treatment", "Category", "Report Group", "Paid By", "Employees", "Pay Periods", "Amount" ] ]
          Array(report.dig(:payroll_fields, :totals)).each do |entry|
            paid_by = entry[:employer_paid] ? "Employer" : "Employee"
            rows << [
              entry[:payroll_field_definition_id] ? "definition:#{entry[:payroll_field_definition_id]}" : "entry:#{entry[:payroll_item_field_entry_id]}",
              entry[:label], entry[:kind], entry[:tax_treatment], entry[:category],
              report_group_label(entry[:reporting_group]), paid_by, entry[:employee_count],
              entry[:pay_period_count], entry[:amount]
            ]
          end
          { name: "Payroll Field Totals", rows: rows }
        end

        def payroll_field_activity_for_report_sheet(report)
          rows = [ [ "Pay Date", "Period", "Employee", "Type", "Field", "Kind", "Tax Treatment", "Category", "Report Group", "Paid By", "Source", "Amount" ] ]
          Array(report.dig(:payroll_fields, :entries)).each do |entry|
            rows << [
              entry[:pay_date], entry[:period_description], entry[:employee_name], entry[:employment_type],
              entry[:label], entry[:kind], entry[:tax_treatment], entry[:category],
              report_group_label(entry[:reporting_group]), entry[:employer_paid] ? "Employer" : "Employee",
              entry[:source], entry[:amount]
            ]
          end
          { name: "Payroll Field Activity", rows: rows }
        end

        def form_941_gu_sheets(report)
          lines = report[:lines] || {}
          tax_detail = report[:tax_detail] || {}
          monthly = Array(report[:monthly_liability])
          [
            {
              name: "Federal 941 Lines",
              rows: [ [ "Line", "Amount" ] ] + lines.map { |key, value| [ key.to_s.humanize, value ] }
            },
            {
              name: "Tax Detail",
              rows: [ [ "Category", "Amount" ] ] + tax_detail.map { |key, value| [ key.to_s.humanize, value ] }
            },
            {
              name: "Monthly Wage Base Reference",
              rows: [ [ "Month", "Guam Withholding For W-1", "SS Wages Combined", "SS Tips Combined", "Medicare Combined", "Additional Medicare", "Tax On Monthly Wage Bases" ] ] +
                monthly.map { |row| [ row[:month], row[:guam_withholding_for_w1], row[:ss_combined], row[:ss_tips_combined], row[:medicare_combined], row[:add_medicare_tax], row[:total_liability] ] }
            },
            {
              name: "Withholding Reconciliation",
              rows: [ [ "Field", "Value" ] ] + (report[:withholding_reconciliation] || {}).map { |key, value| [ key.to_s.humanize, value ] }
            },
            report_info_sheet(report, title: "Federal Form 941", description: REPORT_DESCRIPTIONS[:form_941_gu])
          ]
        end

        def quarterly_compliance_packet_sheets(report)
          form500_deposits = Array(report.dig(:form_500, :deposits))
          w1_daily = Array(report.dig(:w1, :daily_liabilities))
          w1_monthly = Array(report.dig(:w1, :monthly_liabilities))
          swica_employees = Array(report.dig(:swica, :employees))
          component_rows = Array(report[:component_taxability])
          federal_lines = report.dig(:federal_941, :report, :lines) || {}
          checks = Array(report[:review_checks])

          [
            {
              name: "Packet Summary",
              rows: [
                [ "Field", "Value" ],
                [ "Company", report.dig(:meta, :company_name) ],
                [ "EIN", report.dig(:meta, :ein) ],
                [ "Quarter", report.dig(:meta, :quarter_label) ],
                [ "Period Basis", report.dig(:meta, :period_basis) ],
                [ "Official Due Date", report.dig(:due_dates, :official_due_date) ],
                [ "Internal Target Date", report.dig(:due_dates, :internal_target_date) ],
                [ "Pay Periods Included", report.dig(:meta, :pay_periods_included) ]
              ]
            },
            {
              name: "Form 500 Deposits",
              rows: [ [ "Pay Period ID", "Pay Date", "Quarter Ending", "Amount", "Status", "Payment Date", "Confirmation", "Receipt Attached" ] ] +
                form500_deposits.map { |row| [ row[:pay_period_id], row[:pay_date], row[:quarter_ending], row[:amount], row[:status], row[:payment_date], row[:confirmation_number], row[:receipt_attached] ] }
            },
            {
              name: "W-1 Daily",
              rows: [ [ "Pay Date", "Month", "Guam Withholding Liability" ] ] +
                w1_daily.map { |row| [ row[:pay_date], row[:month], row[:amount] ] }
            },
            {
              name: "W-1 Monthly",
              rows: [ [ "Month", "Month Number", "Guam Withholding Liability" ] ] +
                w1_monthly.map { |row| [ row[:month], row[:month_number], row[:amount] ] }
            },
            {
              name: "SWICA Detail",
              rows: [ [ "Employee", "SSN Last 4", "Status", "Termination Date", "SWICA Wages", "Reported Tips", "Non-Taxable Pay", "Guam Withholding", "Pay Dates" ] ] +
                swica_employees.map { |row| [ row[:name], row[:ssn_last_four], row[:status], row[:termination_date], row[:swica_wages], row[:reported_tips], row[:non_taxable_pay], row[:guam_withholding], Array(row[:pay_dates]).join(", ") ] }
            },
            {
              name: "Federal 941",
              rows: [ [ "Line", "Amount" ] ] + federal_lines.map { |key, value| [ key.to_s.humanize, value ] }
            },
            {
              name: "Taxability Map",
              rows: [ [ "Category", "Label", "Amount", "Guam Wages", "SWICA Wages", "SS Wages", "SS Tips", "Medicare Wages", "Non-Taxable" ] ] +
                component_rows.map { |row| [ row[:category], row[:label], row[:amount], row[:guam_withholding_wages], row[:swica_wages], row[:social_security_wages], row[:social_security_tips], row[:medicare_wages_tips], row[:non_taxable] ] }
            },
            {
              name: "Review Checks",
              rows: [ [ "Check", "Status", "Message" ] ] +
                checks.map { |row| [ row[:key], row[:status], row[:message] ] }
            },
            report_info_sheet(report, title: "Quarterly Compliance Packet", description: REPORT_DESCRIPTIONS[:quarterly_compliance_packet])
          ]
        end

        def w2_gu_sheets(report)
          headers = [
            "Employee Name", "SSN Last 4", "Box 1 Wages Tips Other Comp", "Box 2 Guam Income Tax Withheld",
            "Box 3 SS Wages", "Box 4 SS Tax", "Box 5 Medicare Wages Tips",
            "Box 6 Medicare Tax", "Box 7 SS Tips", "Reported Tips", "Non-Taxable Pay"
          ]
          rows = Array(report[:employees]).map do |emp|
            [
              emp[:employee_name], emp[:employee_ssn_last4], emp[:box1_wages_tips_other_comp],
              emp[:box2_federal_income_tax_withheld], emp[:box3_social_security_wages],
              emp[:box4_social_security_tax_withheld], emp[:box5_medicare_wages_tips],
              emp[:box6_medicare_tax_withheld], emp[:box7_social_security_tips],
              emp[:reported_tips_total], emp[:non_taxable_total]
            ]
          end
          [
            { name: "W-2GU", rows: [ headers ] + rows },
            { name: "Totals", rows: (report[:totals] || {}).map { |key, value| [ key.to_s == "box2_federal_income_tax_withheld" ? "Box 2 Guam Income Tax Withheld" : key, value ] } },
            report_info_sheet(report, title: "W-2GU", description: REPORT_DESCRIPTIONS[:w2_gu])
          ]
        end

        def form_1099_nec_sheets(report)
          headers = [
            "Contractor", "Business Name", "Type", "TIN Type", "TIN Last 4",
            "Total Compensation", "Federal Withheld", "Payment Count", "Requires Filing", "W-9 On File", "Compliance Issues"
          ]
          rows = Array(report[:all_contractors]).map do |contractor|
            [
              contractor[:name], contractor[:business_name], contractor[:contractor_type],
              contractor[:tin_type], contractor[:tin_last_four], contractor[:total_compensation],
              contractor[:federal_withheld], contractor[:payment_count], contractor[:requires_filing],
              contractor[:w9_on_file], Array(contractor[:compliance_issues]).join("; ")
            ]
          end
          [
            { name: "1099-NEC", rows: [ headers ] + rows,
              styles: { money: { format_code: "$#,##0.00;[Red]-$#,##0.00" } },
              row_style_rules: [ { rows: 1..rows.length, styles: [ nil, nil, nil, nil, nil, :money, :money ] } ] },
            { name: "Totals", rows: (report[:totals] || {}).to_a,
              styles: { money: { format_code: "$#,##0.00;[Red]-$#,##0.00" } },
              row_style_rules: [ { rows: 0...(report[:totals] || {}).length, styles: [ nil, :money ] } ] },
            report_info_sheet(report, title: "1099-NEC", description: REPORT_DESCRIPTIONS[:form_1099_nec])
          ]
        end

        def deductions_contributions_sheets(pay_period)
          report = build_pay_period_payroll_items_report(pay_period)
          qb = QuickbooksPayrollReportData.new(pay_period, client_view: client_report_view?)
          aggregate_rows = [ [ "Description", "Type", "Employee Deductions", "Company Contributions", "Plan Total" ] ] +
            qb.aggregate_deduction_contribution_rows.map do |entry|
              employee_amount = entry.employee_amount.to_f
              company_amount = entry.company_amount.to_f
              [ entry.description, entry.type, employee_amount, company_amount, employee_amount + company_amount ]
            end
          detail_rows = [ [ "Employee", "Description", "Type", "Employee Deductions", "Company Contributions", "Plan Total", "Source" ] ] +
            qb.deduction_contribution_entries.map do |entry|
              employee_amount = entry.employee_amount.to_f
              company_amount = entry.company_amount.to_f
              [ entry.employee_name, entry.description, entry.type, employee_amount, company_amount, employee_amount + company_amount, entry.source ]
            end
          [
            { name: "QB Ded-Contrib", rows: aggregate_rows },
            { name: "Employee Detail", rows: detail_rows },
            deductions_breakdown_sheet(report),
            payroll_adjustment_breakdown_sheet(report),
            payroll_adjustment_totals_sheet(report),
            payroll_field_breakdown_sheet(report),
            payroll_field_totals_sheet(report),
            { name: "Payroll Rows", rows: [ PAYROLL_REGISTER_HEADERS ] + (Array(report[:employees]) + Array(report[:contractors])).map { |emp| payroll_export_row(emp) } },
            report_info_sheet(report, title: "Deductions & Contributions", description: REPORT_DESCRIPTIONS[:deductions_contributions])
          ]
        end

        def paycheck_history_sheets(pay_period)
          report = build_pay_period_payroll_items_report(pay_period)
          qb = QuickbooksPayrollReportData.new(pay_period, client_view: client_report_view?)
          history_rows = [ [ "Pay Date", "Name", "Total Pay", "Net Pay", "Pay Method", "Check #", "Status" ] ] +
            qb.paycheck_history_rows(include_voided: true).map do |row|
              [ row[:pay_date], row[:employee_name], row[:total_pay], row[:net_pay], row[:pay_method], row[:check_number], row[:status] ]
            end
          detail_rows = [ [ "Pay Date", "Name", "Gross Pay", "Taxes (included in total deductions)", "Total Deductions (includes taxes)", "Net Pay", "Employer Cost", "Check #", "Status" ] ] +
            qb.paycheck_history_rows(include_voided: true).map do |row|
              [ row[:pay_date], row[:employee_name], row[:gross_pay], row[:taxes], row[:deductions], row[:net_pay], row[:employer_cost], row[:check_number], row[:status] ]
            end
          [
            { name: "QB Paycheck History", rows: history_rows },
            { name: "Payroll Detail", rows: detail_rows },
            { name: "Payroll Register Rows", rows: [ PAYROLL_REGISTER_HEADERS ] + (Array(report[:employees]) + Array(report[:contractors])).map { |emp| payroll_export_row(emp) } },
            payroll_adjustment_breakdown_sheet(report),
            payroll_adjustment_totals_sheet(report),
            payroll_field_breakdown_sheet(report),
            report_info_sheet(report, title: "Paycheck History", description: REPORT_DESCRIPTIONS[:paycheck_history])
          ]
        end

        def retirement_plans_sheets(pay_period)
          report = build_pay_period_payroll_items_report(pay_period)
          qb = QuickbooksPayrollReportData.new(pay_period, client_view: client_report_view?)
          retirement_rows = [ [ "Plan Section", "Employee", "Employee Deductions", "Company Contributions", "Plan Total" ] ] +
            qb.retirement_rows.map do |row|
              [ PayrollReportingGroups.label(row.group) || row.group, row.employee_name, row.employee_amount, row.company_amount, row.employee_amount.to_f + row.company_amount.to_f ]
            end
          aggregate_rows = [ [ "Plan Section", "Employee Deductions", "Company Contributions", "Plan Total" ] ] +
            qb.retirement_rows.group_by(&:group).map do |group, grouped|
              employee_amount = grouped.sum { |row| row.employee_amount.to_f }
              company_amount = grouped.sum { |row| row.company_amount.to_f }
              [ PayrollReportingGroups.label(group) || group, employee_amount, company_amount, employee_amount + company_amount ]
            end
          [
            { name: "QB Retirement", rows: retirement_rows },
            { name: "Retirement Totals", rows: aggregate_rows },
            payroll_field_breakdown_sheet(report),
            report_info_sheet(report, title: "Retirement Plans Report", description: REPORT_DESCRIPTIONS[:retirement_plans])
          ]
        end

        def loan_report_pay_periods
          nil
        end

        def installment_loans_sheets(company, as_of_date: nil)
          as_of = as_of_date || PayrollBusinessClock.today
          rows = [ [ "Last Name", "First Name", "Employee Name", "Loan", "Status", "Original Amount", "Balance As Of", "As Of Date", "Date", "Type", "Amount", "Beginning Balance", "Ending Balance" ] ]
          InstallmentLoanReportBuilder.new(company, as_of_date: as_of, pay_period_scope: loan_report_pay_periods).loans.each do |snapshot|
            loan = snapshot[:loan]
            employee = snapshot[:employee]
            if snapshot[:transactions].empty?
              rows << [ employee.last_name, employee.first_name, employee.full_name, loan.name, snapshot[:status_as_of], loan.original_amount, snapshot[:balance_as_of], as_of, nil, nil, nil, nil, nil ]
            else
              snapshot[:transactions].each do |txn|
                rows << [
                  employee.last_name, employee.first_name, employee.full_name, loan.name,
                  snapshot[:status_as_of], loan.original_amount, snapshot[:balance_as_of], as_of, txn.transaction_date,
                  txn.manual_payoff_reversal? ? LoanTransaction::PAYOFF_UNDONE_LABEL : txn.transaction_type,
                  txn.amount, txn.balance_before, txn.balance_after
                ]
              end
            end
          end
          [
            { name: "Installment Loans", rows: rows },
            report_info_sheet(
              { meta: report_meta(company, :installment_loans) },
              title: "Employee Installment Loans",
              description: REPORT_DESCRIPTIONS[:installment_loans]
            )
          ]
        end

        # Params: year [Integer] – tax year (2026 template only).
        # The copies are a watermarked draft until the year's W-2s are marked
        # ready, and again whenever that sign-off no longer matches the inputs.
        # The PDF is drawn outside the company lock. The lock is then taken
        # again, the lock mark-ready and preflight hold to change the
        # sign-off, and the inputs and sign-off are read again and the
        # download audited under it: a file whose data or sign-off changed
        # meanwhile is never sent, and none can change before it is recorded.
        def send_w2_gu_official_copies(kind)
          response.headers["Cache-Control"] = "private, no-store"
          year = parse_tax_year_param
          return if performed?

          unless W2GuOfficialCopies.supported_tax_year?(year)
            return render json: { error: W2GuOfficialCopies.unsupported_message(year) }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          # A consistent snapshot of the report, the sign-off and the
          # employee records; the PDF itself is drawn after the lock.
          copies, audit, snapshot = company.with_lock do
            snapshot = w2_official_copies_snapshot(company, year)
            unless snapshot[:cornerstone_files]
              return render json: {
                error: "#{YearEnd::Checklist.firm_name(company)} does not file #{year} W-2s for this client, so it has no W-2GU copies to print. Change who files in the #{year} year-end checklist."
              }, status: :unprocessable_entity
            end

            # Not even a draft while a native paycheck inside the opening
            # balance may be counted twice or left out (PayrollBridgeOverlap).
            if PayrollBridgeOverlap.new(company_id: company.id, year: year).w2_blocking.any?
              return render json: { error: PayrollBridgeOverlap::FILING_BLOCKED }, status: :unprocessable_entity
            end

            readiness = snapshot[:readiness]
            final = snapshot[:final]
            copies = W2GuOfficialCopies.new(company: company, report: snapshot[:report], kind: kind, draft: !final, practice: company.practice_copy?)
            [ copies, {
              tax_year: year,
              document_kind: kind == "drt" ? "w2_gu_copy_1_drt" : "w2_gu_employee_copies_b_c",
              contains_full_ssn: kind == "drt",
              status: final ? "final" : "draft",
              inputs_fingerprint: snapshot[:fingerprint],
              ready_fingerprint: readiness&.ready_fingerprint,
              readiness_status: readiness&.review_payload(fingerprint: snapshot[:fingerprint])&.fetch(:status),
              employee_count: copies.employee_count
            }, snapshot ]
          end

          pdf = copies.generate
          outcome = company.with_lock do
            # Read uncached: the request's query cache would replay the reads above.
            recheck = ActiveRecord::Base.uncached { w2_official_copies_snapshot(company, year) }
            if w2_official_copies_signature(recheck) != w2_official_copies_signature(snapshot)
              :changed
            elsif record_w2_official_copies_access(company, audit.merge(FilingFileDigest.audit_metadata(pdf)))
              :recorded
            end
          end
          if outcome == :changed
            return render json: {
              error: "This client's W-2 data changed while the file was being made. Download again."
            }, status: :conflict
          end
          return unless outcome == :recorded

          send_data pdf, filename: copies.filename, type: "application/pdf", disposition: "attachment"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue W2GuOfficialCopies::DoesNotFit => e
          render json: { error: e.message, problems: e.problems }, status: :unprocessable_entity
        rescue ArgumentError, PdfUnicodeFont::UnprintableName, OfficialPdfOverlay::TemplateUnavailableError => e
          render_report_argument_error(e, fallback: "Could not prepare the W-2GU copies.")
        end

        # The report, sign-off and filing decision one download is drawn from
        # (W2GuOfficialCopies.snapshot, shared with the employee app's posting).
        def w2_official_copies_snapshot(company, year)
          W2GuOfficialCopies.snapshot(company, year)
        end

        def w2_official_copies_signature(snapshot)
          W2GuOfficialCopies.snapshot_signature(snapshot)
        end

        # Writes the download's audit entry, or refuses the file when it can't:
        # a W-2GU copy with full SSNs is never sent unrecorded. The metadata
        # names the document and sign-off, never an SSN. The savepoint keeps a
        # failed write from aborting the caller's lock transaction.
        def record_w2_official_copies_access(company, audit)
          AuditLog.transaction(requires_new: true) { write_w2_official_copies_audit!(company, audit) }
          true
        rescue StandardError => e
          Rails.error.report(e, handled: true, context: { company_id: company.id, tax_year: audit[:tax_year], source: "w2_gu_official_copies" })
          render json: { error: "The download could not be recorded in the activity log, so the file was not sent. Try again." }, status: :service_unavailable
          false
        end

        def write_w2_official_copies_audit!(company, audit)
          AuditLog.record!(
            user: current_user,
            organization_id: current_user.organization_id,
            company_id: company.id,
            action: "reports##{action_name}",
            record_type: "reports",
            subject_name: "#{audit[:tax_year]} W-2GU #{audit[:contains_full_ssn] ? 'Copy 1 for Guam DRT' : 'employee copies B and C'}",
            metadata: audit.merge(http_method: request.request_method, path: request.path),
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "document_access"
          )
        end

        # The 1099-NEC copies, gated like the W-2GU copies: a watermarked
        # draft until the 1099s are marked ready on these exact inputs
        # (Form1099FilingReadiness.final?), only when Cornerstone files the
        # client's 1099s. The PDF is drawn outside the company lock; the lock
        # is then taken again (the lock mark ready and payee resolution hold),
        # the state is read again uncached, and the download is audited under
        # it. A file whose data or sign-off changed meanwhile is never sent.
        def send_form_1099_official_copies(kind)
          response.headers["Cache-Control"] = "private, no-store"
          year = parse_tax_year_param
          return if performed?

          unless Form1099NecOfficialCopies.supported_tax_year?(year)
            return render json: { error: Form1099NecOfficialCopies.unsupported_message(year) }, status: :unprocessable_entity
          end

          company = Company.find(current_company_id)
          copies, audit, state = company.with_lock do
            state = Form1099NecFilingState.call(company: company, year: year)
            unless state.cornerstone_files
              return render json: {
                error: "#{YearEnd::Checklist.firm_name(company)} does not file #{year} 1099s for this client, so it has no 1099-NEC copies to print. Change who files in the #{year} year-end checklist."
              }, status: :unprocessable_entity
            end
            unless state.report
              message = "The #{year} 1099 payees could not be loaded."
              return render_report_argument_error(state.report_exception, fallback: message) if state.report_exception

              return render json: { error: message }, status: :unprocessable_entity
            end

            copies = Form1099NecOfficialCopies.new(company: company, report: state.report, kind: kind, draft: !state.final, practice: company.practice_copy?)
            [ copies, {
              tax_year: year,
              document_kind: kind == "payer" ? "form_1099_nec_payer_record" : "form_1099_nec_recipient_copies_b",
              contains_full_tin: kind == "payer",
              status: state.final ? "final" : "draft",
              inputs_fingerprint: state.fingerprint,
              ready_fingerprint: state.readiness&.ready_fingerprint,
              payee_count: copies.payee_count
            }, state ]
          end

          pdf = copies.generate
          outcome = company.with_lock do
            # The payer record carries full TINs: confirm the reviewer still
            # holds client-management access after the (slow) drawing, as the
            # e-file and 1096 downloads do. Recipient copies keep the report's access.
            revalidate_current_company_write_access!(company: company, capability: :manage_client_administration) if kind == "payer"
            # Read uncached: the request's query cache would replay the reads above.
            recheck = ActiveRecord::Base.uncached { Form1099NecFilingState.call(company: company, year: year) }
            if recheck.signature != state.signature
              :changed
            elsif record_official_copies_access(company, audit.merge(FilingFileDigest.audit_metadata(pdf)), subject: "#{year} 1099-NEC #{kind == 'payer' ? 'payer record' : 'recipient copies B'}", source: "form_1099_nec_official_copies")
              :recorded
            end
          end
          if outcome == :changed
            return render json: {
              error: "This client's 1099 data changed while the file was being made. Download again."
            }, status: :conflict
          end
          return unless outcome == :recorded

          send_data pdf, filename: copies.filename, type: "application/pdf", disposition: "attachment"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company not found" }, status: :not_found
        rescue Form1099NecOfficialCopies::DoesNotFit => e
          render json: { error: e.message, problems: e.problems }, status: :unprocessable_entity
        rescue ArgumentError, PdfUnicodeFont::UnprintableName, OfficialPdfOverlay::TemplateUnavailableError => e
          render_report_argument_error(e, fallback: "Could not prepare the 1099-NEC copies.")
        end

        # Writes an official-copy download's audit entry, or refuses the file
        # when it can't. The savepoint keeps a failed write from aborting the
        # caller's lock transaction. No TIN or SSN goes in the metadata.
        def record_official_copies_access(company, audit, subject:, source:)
          AuditLog.transaction(requires_new: true) do
            AuditLog.record!(
              user: current_user,
              organization_id: current_user.organization_id,
              company_id: company.id,
              action: "reports##{action_name}",
              record_type: "reports",
              subject_name: subject,
              metadata: audit.merge(http_method: request.request_method, path: request.path),
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              request_id: request.request_id,
              event_category: "document_access"
            )
          end
          true
        rescue StandardError => e
          Rails.error.report(e, handled: true, context: { company_id: company.id, tax_year: audit[:tax_year], source: source })
          render json: { error: "The download could not be recorded in the activity log, so the file was not sent. Try again." }, status: :service_unavailable
          false
        end

        def apply_preflight_to_filing!(filing, preflight, update_preflight_run_at:, fingerprint: nil)
          fingerprint ||= W2FilingInputsFingerprint.new(company: filing.company, year: filing.year).call
          was_filing_ready = !filing.new_record? && filing.current?(fingerprint)

          filing.blocking_count = preflight[:blocking_count]
          if update_preflight_run_at
            filing.warning_count = preflight[:warning_count]
            filing.findings = preflight[:findings]
            filing.preflight_run_at = Time.current
            filing.preflight_fingerprint = fingerprint
          end

          if preflight[:blocking_count].zero?
            filing.status = was_filing_ready ? "filing_ready" : "preflight_passed"
          else
            filing.status = "draft"
            filing.marked_ready_at = nil
            filing.marked_ready_by_id = nil
            filing.notes = nil
          end
        end

        def filing_readiness_payload(filing, fingerprint: nil)
          fingerprint ||= W2FilingInputsFingerprint.new(company: filing.company, year: filing.year).call
          filing.review_payload(fingerprint: fingerprint)
        end

        def revalidation_payload(preflight)
          {
            year: preflight[:year],
            company_id: preflight[:company_id],
            company_name: preflight[:company_name],
            run_at: preflight[:run_at],
            blocking_count: preflight[:blocking_count],
            warning_count: preflight[:warning_count],
            findings: preflight[:findings],
            findings_source: "revalidation"
          }
        end

        def parse_optional_iso_date(value, param_name:)
          return if value.blank?

          Date.iso8601(value)
        rescue ArgumentError, Date::Error
          render json: { error: "Invalid #{param_name} - expected YYYY-MM-DD" }, status: :unprocessable_entity
          nil
        end

        def parse_tax_year_param
          year = params[:year].present? ? Integer(params[:year], exception: false) : PayrollBusinessClock.today.year
          return year if year && year > 2000 && year <= PayrollBusinessClock.today.year + 1

          render json: { error: "year must be a valid 4-digit tax year" }, status: :unprocessable_entity
          nil
        end
      end
    end
  end
end
