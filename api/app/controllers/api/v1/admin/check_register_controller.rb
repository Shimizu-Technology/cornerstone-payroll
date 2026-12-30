# frozen_string_literal: true

require "csv"

module Api
  module V1
    module Admin
      class CheckRegisterController < BaseController
        # The words the register shows for each check's type (web:
        # sourceLabel in CheckRegister.tsx, PAYMENT_TYPE_LABELS), so the CSV
        # says "GRT" or "Paycheck" rather than the internal source name.
        PAYMENT_TYPE_LABELS = {
          "tax_deposit" => "FIT / Tax deposit",
          "grt" => "GRT",
          "estimated_tax" => "Estimated tax",
          "w1_balance" => "W-1 balance",
          "swica" => "SWICA",
          "child_support" => "Child support",
          "garnishment" => "Garnishment",
          "vendor" => "Vendor",
          "reimbursement" => "Reimbursement",
          "contractor" => "Contractor",
          "other" => "Other"
        }.freeze

        def index
          render json: { check_register: register }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def create_event
          event = ActiveRecord::Base.transaction do
            created_event = CheckReconciliationEventService.new(
              company: current_company,
              actor: current_user,
              attributes: event_params
            ).call
            record_event_audit!(created_event)
            created_event
          end
          skip_default_audit_log!

          render json: { event: event_payload(event) }, status: :created
        rescue CheckReconciliationEventService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def export
          payload = register
          response.headers["Cache-Control"] = "no-store"
          send_data generate_csv(payload),
                    filename: "check_register_#{payload[:from]}_through_#{payload[:to]}.csv",
                    type: "text/csv; charset=utf-8",
                    disposition: "attachment"
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        # The export reads every row the filters match; the list reads a page.
        def register(paged: action_name == "index")
          CheckRegisterService.new(
            company: current_company,
            from: params[:from].presence || PayrollBusinessClock.today.beginning_of_year.iso8601,
            to: params[:to].presence || PayrollBusinessClock.today.iso8601,
            status: params[:status],
            q: params[:q],
            source: params[:source],
            page: (params[:page] if paged),
            per_page: params[:per_page]
          ).call
        end

        def event_params
          params.require(:event).permit(
            :source_type,
            :source_id,
            :event_type,
            :effective_on,
            :evidence_type,
            :evidence_reference,
            :reason,
            :idempotency_key,
            :instrument_check_number
          )
        end

        def event_payload(event)
          {
            id: event.id,
            source_type: event.payroll_item_id ? "payroll_item" : "non_employee_check",
            source_id: event.payroll_item_id || event.non_employee_check_id,
            event_type: event.event_type,
            check_number: event.check_number,
            amount: event.amount.to_s("F"),
            effective_on: event.effective_on,
            evidence_type: event.evidence_type,
            evidence_reference: event.evidence_reference,
            reason: event.reason,
            recorded_by: event.recorded_by.name,
            created_at: event.created_at
          }
        end

        def record_event_audit!(event)
          AuditLog.record!(
            user: current_user,
            organization_id: current_company.organization_id,
            company_id: current_company.id,
            action: "check_register##{event.event_type}",
            record_type: "check_reconciliation_events",
            record_id: event.id,
            subject_name: "Check ##{event.check_number}",
            metadata: {
              source_type: event.payroll_item_id ? "payroll_item" : "non_employee_check",
              source_id: event.payroll_item_id || event.non_employee_check_id,
              amount: event.amount.to_s,
              effective_on: event.effective_on,
              evidence_type: event.evidence_type,
              evidence_reference: event.evidence_reference,
              reason: event.reason
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end

        def released_number_status(row)
          history = row[:number_release]
          return unless history

          history[:reused_path] ? "voided (number reused)" : "voided (number released)"
        end

        def generate_csv(payload)
          includes_release = payload[:rows].any? { |row| row[:number_release] }
          CSV.generate do |csv|
            headings = [
              "Register Date", "Check Number", "Payee", "Amount", "Type", "Payment Status",
              "Reconciliation", "Issue Status", "Issued On", "Issued By", "Issuance Method", "Issuance Reference",
              "Evidence Date", "Evidence Type", "Evidence Reference", "Reason", "Previous Check Numbers"
            ]
            headings << "Reused by" if includes_release
            csv << headings
            payload[:rows].each do |row|
              event = row[:latest_reconciliation_event]
              cells = [
                row[:register_date], row.dig(:number_release, :number) || row[:check_number], row[:payee], format("%.2f", row[:amount]),
                type_label(row), released_number_status(row) || row[:status], row[:reconciliation_status], issue_state_label(row), row[:issued_on], row[:issued_by],
                row[:issuance_method], row[:issuance_reference], event&.dig(:effective_on), event&.dig(:evidence_type),
                event&.dig(:evidence_reference), event&.dig(:reason), row[:previous_check_numbers].join("; ")
              ]
              cells << row.dig(:number_release, :reused_path) if includes_release
              csv << sanitize_csv_row(cells)
            end
          end
        end

        def type_label(row)
          return "Paycheck" if row[:source_type] == "payroll_item"

          PAYMENT_TYPE_LABELS.fetch(row[:check_type].to_s, "Other payment")
        end

        # "Planned 2026-12-18", "Printed 2026-12-18" or "Issued 2026-12-18".
        def issue_state_label(row)
          [ row[:issue_state].to_s.capitalize, row[:issue_state_on] ].compact_blank.join(" ")
        end

        def sanitize_csv_row(row)
          row.map do |value|
            value.is_a?(String) && value.match?(/\A[=+\-@\t\r]/) ? "'#{value}" : value
          end
        end
      end
    end
  end
end
