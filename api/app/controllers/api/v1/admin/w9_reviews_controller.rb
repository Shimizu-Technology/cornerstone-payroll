# frozen_string_literal: true

module Api
  module V1
    module Admin
      class W9ReviewsController < BaseController
        before_action :private_response!
        before_action :require_digital_w9!
        before_action -> { require_capability!(:payroll_operations) }
        before_action :set_review, except: %i[index incidents release_quarantine]

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from W9ReviewDecision::AccessDenied, W9EvidenceCopy::AccessDenied do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from W9ReviewDecision::Conflict do |error|
          render_review_detail(status: :conflict, error: error.message)
        end

        rescue_from W9ReviewDecision::Invalid, W9EvidenceCopy::Invalid do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        rescue_from W9EvidenceCopy::Unavailable, OfficialPdfOverlay::TemplateUnavailableError, KeyError,
          R2StorageService::ConfigurationError do
          render json: { error: "This Form W-9 copy is unavailable." }, status: :service_unavailable
        end

        rescue_from EmployeeProfileIdentity::LinkCheckUnavailable, W9ReviewDecision::Unavailable do |error|
          render json: { error: error.message }, status: :service_unavailable
        end

        rescue_from OnboardingFormAccess::GateOff do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from OnboardingFormAccess::Denied, W9Quarantine::Denied do |error|
          render json: { error: error.message, code: error.try(:code) }.compact, status: :forbidden
        end

        rescue_from W9Quarantine::Conflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from W9Quarantine::Invalid do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        # Quarantined W-9s (onboarding spec v5 §8.4) are left out of every list
        # and lookup here. Staff with client configuration access open them
        # only through #incidents, with a reason, which is audited.
        def index
          status_filter = params[:status].to_s.strip
          if status_filter == EmployeeW9ReviewRequest::QUARANTINED
            return render json: { error: "Open quarantined W-9s as an incident, with a reason.", code: "incident_required" },
              status: :unprocessable_entity
          end

          scope = reviews
          scope = case status_filter
          when "applied_for_pending_tin" then scope.applied_for_follow_up
          when "all" then scope
          else scope.pending
          end

          rows = scope.recent_first.map { |review| W9ReviewDetails.new(review, actor: current_user).summary }
          skip_default_audit_log!
          render json: { data: rows }
        end

        # POST, so the reason stays out of URLs and access logs; a reason in
        # the query string counts as missing.
        def incidents
          reason = request.request_parameters["reason"]
          rows = W9Quarantine.open_incident!(actor: current_user, company: current_company, reason: reason)
          skip_default_audit_log!
          render json: { data: rows.map { |review| W9ReviewDetails.new(review, actor: current_user).summary.merge(quarantined_summary(review)) } }
        end

        def show
          skip_default_audit_log!
          render_review_detail
        end

        def quarantine
          W9Quarantine.quarantine!(review: @review, actor: current_user) { revalidate_review_write! }
          skip_default_audit_log!
          render json: { data: quarantined_summary(@review.reload) }
        end

        # Access first, so the answer never tells someone without it whether
        # this W-9 is quarantined.
        def release_quarantine
          W9Quarantine.authorize_release!(current_user, current_company)
          review = all_reviews.quarantined.find_by(id: params[:id])
          return render json: { error: "W-9 review not found" }, status: :not_found unless review

          W9Quarantine.release!(review: review, actor: current_user, reason: params[:reason]) { revalidate_review_write! }
          skip_default_audit_log!
          @review = review
          render_review_detail
        end

        def apply
          attrs = params.permit(:profile_matches_scan, :profile_version, name: W9ReviewIdentity::NAME_FIELDS,
            tin_replacement: %i[confirmed reason on_file_version])
          W9ReviewDecision.new(review_request: @review, actor: current_user)
            .apply!(name: attrs[:name]&.to_h || {}, profile_matches_scan: attrs[:profile_matches_scan],
              profile_version: attrs[:profile_version], tin_replacement: attrs[:tin_replacement]&.to_h) { revalidate_review_write! }
          skip_default_audit_log!
          render_review_detail
        end

        def invalid
          W9ReviewDecision.new(review_request: @review, actor: current_user)
            .reject!(reason: params[:reason], notes: params[:note]) { revalidate_review_write! }
          skip_default_audit_log!
          render_review_detail
        end

        def masked_copy
          bytes = W9EvidenceCopy.new(review_request: @review, actor: current_user).masked!
          skip_default_audit_log!
          send_w9(bytes, "masked")
        end

        def agency_copy
          bytes = W9EvidenceCopy.new(review_request: @review, actor: current_user).agency!(reason: params[:reason])
          skip_default_audit_log!
          send_w9(bytes, "tax-agency")
        end

        private

        def revalidate_review_write!
          revalidate_current_company_write_access!(capability: :manage_client_configuration)
        end

        def private_response!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def require_digital_w9!
          raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(current_company, W9Digital::KEY)
        end

        def all_reviews
          EmployeeW9ReviewRequest.where(company_id: current_company_id)
            .includes(:company, :employee, :reviewed_by, submission: :employee_account_link)
        end

        def reviews
          all_reviews.not_quarantined
        end

        def quarantined_summary(review)
          {
            id: review.id,
            employee_id: review.employee_id,
            status: review.status,
            quarantined_at: review.quarantined_at&.utc&.iso8601,
            quarantined_by_id: review.quarantined_by_id
          }
        end

        def set_review
          @review = reviews.find_by(id: params[:id])
          render json: { error: "W-9 review not found" }, status: :not_found unless @review
        end

        # Read fresh: the review may have been quarantined since set_review, and
        # then it is closed here too.
        def render_review_detail(status: :ok, error: nil)
          review = EmployeeW9ReviewRequest.uncached { reviews.find_by(id: @review.id) }
          return render json: { error: W9EvidenceCopy::QUARANTINED, code: "w9_quarantined" }, status: :not_found unless review

          detail = W9ReviewDetails.new(review, actor: current_user).detail
            .merge(can_quarantine: review.pending? && OnboardingFormAccess.allowed?(current_user, current_company, :quarantine))
          render json: { error: error, data: detail }.compact, status: status
        end

        def send_w9(bytes, label)
          send_data bytes, filename: "form-w9-#{label}.pdf", type: "application/pdf", disposition: "attachment"
          private_response!
        end
      end
    end
  end
end
