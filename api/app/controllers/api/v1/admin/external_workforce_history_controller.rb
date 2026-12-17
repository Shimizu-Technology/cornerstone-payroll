# frozen_string_literal: true

module Api
  module V1
    module Admin
      # External workforce history (p3.12, #885): inspect snapshots, verify
      # checksums, retrieve original source records and decide worker
      # mappings. Firm admins only; a company ExternalWorkforceHistory::Gate
      # doesn't open for (a demo without the phone clock, a real company with
      # neither an active AIRE source nor the phone clock and cutoff notices
      # on, a practice copy) gets 404.
      class ExternalWorkforceHistoryController < BaseController
        include RecentVerification

        # Every response, including 401/403/404, carries no-store.
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from ExternalWorkforceHistory::Error, with: :render_history_error
        rescue_from ActiveRecord::StaleObjectError do
          render json: { code: "mapping_changed", error: "Someone else changed this worker mapping. Reload and try again." },
            status: :conflict
        end

        before_action :require_module_enabled!
        before_action :forbid_impersonated_sessions!

        def index
          render json: workspace.index(company: current_company)
        end

        def show_snapshot
          render json: workspace.snapshot(company: current_company, snapshot_id: params[:id])
        end

        def verify_snapshot
          skip_default_audit_log!
          render json: ExternalWorkforceHistory::SnapshotVerifier.new.verify!(
            company: current_company, snapshot_id: params[:id], authorize: write_authorizer
          )
        end

        def records
          render json: workspace.records(company: current_company, snapshot_id: params[:id],
            record_type: params[:record_type], source_id: params[:source_id], page: params[:page])
        end

        # Original evidence retrieval is recorded like any other document access.
        def show_record
          skip_default_audit_log!
          payload = workspace.record(company: current_company, record_id: params[:id])
          AuditLog.record!(
            user: current_user, organization_id: current_company.organization_id, company_id: current_company.id,
            action: "external_workforce_history#record_retrieved",
            record_type: "ExternalWorkforceSnapshotRecord", record_id: payload[:record_id], event_category: "document_access",
            metadata: { record_type: payload[:record_type], source_id: payload[:source_id], verified: payload[:verified] }
          )
          render json: payload
        end

        def identity_mappings
          render json: workspace.mappings(company: current_company, filter: params[:filter], query: params[:q], page: params[:page])
        end

        def record_disposition
          skip_default_audit_log!
          input = request.request_parameters
          mapping = mapper.record_disposition!(
            company: current_company, mapping_id: params[:id], disposition: input["disposition"],
            employee_id: input["employee_id"], reason: input["reason"], lock_version: input["lock_version"],
            authorize: write_authorizer
          )
          render json: { mapping: workspace.mapping(company: current_company, mapping: mapping) }
        end

        def record_login_link
          skip_default_audit_log!
          input = request.request_parameters
          mapping = mapper.record_login_link!(
            company: current_company, mapping_id: params[:id], status: input["status"], note: input["note"],
            lock_version: input["lock_version"], authorize: write_authorizer
          )
          render json: { mapping: workspace.mapping(company: current_company, mapping: mapping) }
        end

        def preview_statement_obligation_conversion
          render json: statement_obligation_converter.preview(company: current_company, snapshot_id: params[:id])
        end

        def convert_statements_obligations
          skip_default_audit_log!
          render json: statement_obligation_converter.convert!(
            company: current_company,
            snapshot_id: params[:id],
            authorize: write_authorizer
          )
        end

        def statements_obligations
          render json: statement_obligation_evidence.index(
            company: current_company,
            filters: {
              snapshot_id: params[:snapshot_id],
              employee_id: params[:employee_id],
              pay_period_id: params[:pay_period_id],
              record_kind: params[:record_kind],
              obligation_kind: params[:obligation_kind],
              disposition: params[:disposition],
              checksum_status: params[:checksum_status],
              open_only: params[:open_only],
              page: params[:page]
            }
          )
        end

        def employee_period_evidence
          skip_default_audit_log!
          payload = statement_obligation_evidence.employee_period_evidence(
            company: current_company,
            employee_id: params[:employee_id],
            pay_period_id: params[:pay_period_id],
            period_start: params[:period_start],
            period_end: params[:period_end]
          )
          AuditLog.record!(
            user: current_user,
            organization_id: current_company.organization_id,
            company_id: current_company.id,
            action: "external_workforce_history#employee_period_evidence_retrieved",
            record_type: "Employee",
            record_id: payload.dig(:employee, :id),
            event_category: "document_access",
            metadata: {
              pay_period_id: payload.dig(:pay_period, :id),
              total_records: payload.dig(:reconciliation_summary, :total_records),
              open_obligation_count: payload.dig(:reconciliation_summary, :open_obligation_count),
              payment_authority: false
            }
          )
          render json: payload
        end

        private

        def workspace
          @workspace ||= ExternalWorkforceHistory::Workspace.new
        end

        def mapper
          @mapper ||= ExternalWorkforceHistory::IdentityMapper.new
        end

        def statement_obligation_converter
          @statement_obligation_converter ||= ExternalWorkforceHistory::StatementObligationConverter.new
        end

        def statement_obligation_evidence
          @statement_obligation_evidence ||= ExternalWorkforceHistory::StatementObligationEvidence.new
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def require_module_enabled!
          render_module_switched_off unless ExternalWorkforceHistory::Gate.enabled?(current_company)
        end

        # Support sessions never see or change original pay evidence: neither
        # View As (a grant) nor Sign in as (a Clerk `act` token).
        def forbid_impersonated_sessions!
          return unless impersonated_session?

          render json: {
            code: "view_as_forbidden",
            error: "External workforce history is not available while viewing as or signed in as another user."
          }, status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Workforce history isn't available for this company." }, status: :not_found
        end

        def render_history_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
