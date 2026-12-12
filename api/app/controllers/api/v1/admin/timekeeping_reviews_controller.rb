# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingReviewsController < BaseController
        include RecentVerification
        include TimekeepingReviewActions

        prepend_before_action :set_no_store_cache_headers
        before_action :forbid_impersonated_writes!, only: %i[create_decision bulk_decisions create_correction attest_exception]

        # Bulk approve (or send back) selected shifts with one reason (p2.09).
        # Always 200 with an outcome per shift; a refused row names its code.
        def bulk_decisions
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          render json: review_service.bulk_decide!(
            company: current_company,
            actor: current_user,
            action_key: extract_action_key!,
            review_status: input["review_status"],
            reason: input["reason"],
            items: input["items"]
          )
        end

        def attest_exception
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          result = review_service.attest_exception!(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id],
            exception_type: input["exception_type"],
            action_key: extract_action_key!,
            reason: input["reason"],
            evidence_summary: input["evidence_summary"],
            work_date: input["work_date"],
            related_shift_id: input["related_shift_id"],
            expected_revision_token: input["expected_revision_token"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def set_no_store_cache_headers
          response.headers["Cache-Control"] = "private, no-store"
        end

        # View As keeps its own refusal; a Clerk "Sign in as" (an "act" claim)
        # session is read-only here, like locking and unlocking periods.
        def forbid_impersonated_writes!
          return unless impersonated_session?
          return render_view_as_forbidden if Current.view_as_grant.present?

          render json: { code: "impersonation_forbidden", error: "Exit Sign in as before reviewing or correcting time." },
            status: :forbidden
        end
      end
    end
  end
end
