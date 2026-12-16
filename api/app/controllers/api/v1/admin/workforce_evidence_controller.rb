# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Retained workforce evidence after the prior timekeeping service is
      # retired (p5.01, #897): restore and check a snapshot, search and open
      # original evidence, and place, release and check legal or retention
      # holds. Records owners only (firm admins with external workforce
      # history access, assigned to the company). Dark: 404 unless
      # Timekeeping::Retirement::WorkforceEvidenceGate opens for the company.
      class WorkforceEvidenceController < BaseController
        include RecentVerification

        # The closed flag answers 404 before sign-in or any inherited role
        # check can answer 401 or 403, and every response, those included,
        # carries no-store. (Prepended callbacks run last-declared first.)
        prepend_before_action :require_archive_flag!
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ExternalWorkforceHistory::Error, with: :render_evidence_error

        before_action :forbid_impersonated_sessions!

        def restore
          skip_default_audit_log!
          Timekeeping::Retirement::WorkforceEvidenceOwner.require!(current_user, current_company)
          render json: restorer.restore(snapshot_id: params[:id])
        end

        def search
          skip_default_audit_log!
          render json: evidence_search.search(actor: current_user, filters: params.permit(
            :employee_id, :pay_period_id, :work_from, :work_through, :record_type, :source_id, :snapshot_id, :page
          ).to_h)
        end

        def show_record
          skip_default_audit_log!
          render json: evidence_search.retrieve(actor: current_user, record_id: params[:id])
        end

        def holds
          Timekeeping::Retirement::WorkforceEvidenceOwner.require!(current_user, current_company)
          render json: { holds: retention.holds(include_released: params[:include_released] == "true") }
        end

        def create_hold
          skip_default_audit_log!
          input = request.request_parameters
          hold = retention.place_hold!(
            authorize: write_authorizer, scope_kind: input["scope_kind"], reason: input["reason"], snapshot_id: input["snapshot_id"],
            employee_id: input["employee_id"], covers_from: input["covers_from"], covers_through: input["covers_through"]
          )
          render json: { hold: hold }, status: :created
        end

        def release_hold
          skip_default_audit_log!
          hold = retention.release_hold!(authorize: write_authorizer, hold_id: params[:id], reason: request.request_parameters["reason"])
          render json: { hold: hold }
        end

        def retention_status
          Timekeeping::Retirement::WorkforceEvidenceOwner.require!(current_user, current_company)
          render json: retention.status(snapshot_id: params[:id])
        end

        def expire
          skip_default_audit_log!
          render json: retention.expire!(authorize: write_authorizer, snapshot_id: params[:id])
        end

        private

        def restorer
          Timekeeping::Retirement::WorkforceEvidenceRestorer.new(company: current_company)
        end

        def evidence_search
          Timekeeping::Retirement::WorkforceEvidenceSearch.new(company: current_company)
        end

        def retention
          @retention ||= Timekeeping::Retirement::WorkforceEvidenceRetention.new(company: current_company)
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def require_archive_flag!
          render_not_found unless Timekeeping::Retirement::WorkforceEvidenceGate.flag_on?
        end

        # The company half of the gate needs the signed-in user and the
        # company they may open, so it runs after sign-in and company access
        # and before the inherited capability checks (test workspace, then
        # the archive's own role policy): a closed gate answers 404 before a
        # role without access could answer 403, and an open one leaves those
        # checks as they are.
        def enforce_test_workspace_access!
          return render_not_found unless archive_enabled?

          super
        end

        def enforce_high_impact_role_policy!
          return render_not_found unless archive_enabled?

          super
        end

        def archive_enabled?
          Timekeeping::Retirement::WorkforceEvidenceGate.enabled?(current_company)
        end

        # Support sessions never see original pay evidence: neither View As
        # (a grant) nor Sign in as (a Clerk `act` token).
        def forbid_impersonated_sessions!
          return unless impersonated_session?

          render json: {
            code: "view_as_forbidden",
            error: "Retained workforce evidence is not available while viewing as or signed in as another user."
          }, status: :forbidden
        end

        def render_not_found
          render json: { code: "not_found", error: "Not found." }, status: :not_found
        end

        def render_evidence_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
