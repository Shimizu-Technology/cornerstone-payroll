# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingReviewsController < BaseController
        include TimekeepingReviewActions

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
      end
    end
  end
end
