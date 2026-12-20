# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Carry AIRE cutoff history and acknowledgments into native timekeeping
      # (p3.15, #888): a dry-run preview, the carry itself and the run history.
      # Firm admins only (never a time supervisor, an employee, View as or
      # Sign in as), and dark unless Timekeeping::Cutoff.controls_enabled? (a demo company,
      # or an opted-in real company, with the phone clock and cutoff controls on).
      class ExternalWorkforceCutoffCarriesController < BaseController
        include RecentVerification

        HISTORY_LIMIT = 20

        # Every response, including 401/403/404, carries no-store.
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from ExternalWorkforceHistory::Error, with: :render_carry_error

        before_action :require_module_enabled!
        before_action :forbid_impersonation!

        def index
          render json: {
            runs: ExternalWorkforceCutoffCarryRun.where(company_id: current_company.id).order(id: :desc).limit(HISTORY_LIMIT)
              .includes(:snapshot).map { |run| run_json(run) },
            totals: ExternalWorkforceCutoffCarryRecord.where(company_id: current_company.id).group(:disposition, :reason_code).count
              .map { |(disposition, reason), count| { disposition: disposition, reason_code: reason, count: count } },
            unresolved: unresolved_json
          }
        end

        def preview
          skip_default_audit_log!
          render json: carry(:preview)
        end

        def create
          skip_default_audit_log!
          render json: carry(:execute), status: :created
        end

        private

        def carry(mode)
          ExternalWorkforceHistory::CutoffCarry.new(
            company: current_company, snapshot_id: params[:id],
            authorize: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
          ).public_send(mode)
        end

        def run_json(run)
          { id: run.id, snapshot_id: run.snapshot_id, snapshot_key: run.snapshot.snapshot_key, actor_user_id: run.actor_user_id,
            input_sha256: run.input_sha256, counts: run.counts, created_at: run.created_at.iso8601 }
        end

        def unresolved_json
          ExternalWorkforceCutoffCarryRecord.where(company_id: current_company.id, disposition: "unresolved")
            .order(:record_type, :source_id).limit(ExternalWorkforceHistory::CutoffCarry::MANIFEST_ITEM_LIMIT)
            .map do |row|
              { record_type: row.record_type, source_id: row.source_id, reason_code: row.reason_code, detail: row.reason_detail,
                attempts: row.attempts, pay_period_id: row.pay_period_id }
            end
        end

        def require_module_enabled!
          render_module_switched_off unless current_company && Timekeeping::Cutoff.controls_enabled?(current_company)
        end

        # Support view sessions and Clerk "act" sessions are someone else's
        # hands; they never preview or run a carry.
        def forbid_impersonation!
          return unless impersonated_session?

          render json: { code: "view_as_forbidden", error: "Exit View as or Sign in as before carrying cutoff history." },
            status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Cutoff controls are switched off for this company." }, status: :not_found
        end

        def render_carry_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
