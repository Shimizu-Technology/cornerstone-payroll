# frozen_string_literal: true

module Api
  module V1
    module Client
      # Client manager W-9 review (onboarding spec v5 §4, §8.1). The same
      # decision services as Admin::W9ReviewsController; the admin controller
      # isn't opened to clients.
      class W9ReviewsController < BaseController
        include ClientFormReviewAccess

        before_action :set_review, except: :index
        before_action :require_full_copy_access!, only: :agency_copy

        rescue_from ModuleSwitch::Off do
          render json: { error: "Not found", code: "module_switched_off" }, status: :not_found
        end

        rescue_from W9ReviewDecision::AccessDenied, W9EvidenceCopy::AccessDenied, ActiveRecord::ReadOnlyError do |error|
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

        rescue_from OnboardingFormAccess::Denied do |error|
          render json: { error: error.message, code: error.code }, status: :forbidden
        end

        rescue_from W9Quarantine::Conflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        def index
          scope = case params[:status].to_s.strip
          when "applied_for_pending_tin" then reviews.applied_for_follow_up
          when "all" then reviews
          else reviews.pending
          end
          rows = scope.recent_first.map { |review| W9ReviewDetails.new(review, actor: current_user).summary }
          skip_default_audit_log!
          render json: { data: rows, permissions: ClientManagerPolicy.permissions(current_user, current_company) }
        end

        def show
          skip_default_audit_log!
          render_review_detail
        end

        def apply
          attrs = params.permit(:profile_matches_scan, :profile_version, name: W9ReviewIdentity::NAME_FIELDS,
            tin_replacement: %i[confirmed reason on_file_version])
          W9ReviewDecision.new(review_request: @review, actor: current_user)
            .apply!(name: attrs[:name]&.to_h || {}, profile_matches_scan: attrs[:profile_matches_scan],
              profile_version: attrs[:profile_version], tin_replacement: attrs[:tin_replacement]&.to_h) { revalidate_client_company_write_access! }
          skip_default_audit_log!
          render_review_detail
        end

        def invalid
          W9ReviewDecision.new(review_request: @review, actor: current_user)
            .reject!(reason: params[:reason], notes: params[:note]) { revalidate_client_company_write_access! }
          skip_default_audit_log!
          render_review_detail
        end

        # "This reached the wrong person" (onboarding spec v5 §8.4). Afterwards
        # the manager sees only that, the date, and Fix address and resend, on
        # the contractor's W-9 section; the review leaves this screen.
        def quarantine
          W9Quarantine.quarantine!(review: @review, actor: current_user) { revalidate_client_company_write_access! }
          skip_default_audit_log!
          render json: { data: { id: @review.id, employee_id: @review.employee_id, status: EmployeeW9ReviewRequest::QUARANTINED } }
        end

        def masked_copy
          bytes = W9EvidenceCopy.new(review_request: @review, actor: current_user).masked!
          skip_default_audit_log!
          send_w9(bytes, "masked")
        end

        def agency_copy
          bytes = W9EvidenceCopy.new(review_request: @review, actor: current_user).agency!(reason: full_copy_reason)
          skip_default_audit_log!
          send_w9(bytes, "full")
        end

        private

        def form_review_action = :review_w9

        def form_switch_key = W9Digital::KEY

        # Quarantined W-9s never appear here, in a list or by id (spec v5 §8.4).
        def reviews
          EmployeeW9ReviewRequest.where(company_id: current_company.id).not_quarantined
            .includes(:company, :employee, :reviewed_by, submission: :employee_account_link)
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

          detail = W9ReviewDetails.new(review, actor: current_user).detail.merge(
            can_quarantine: review.pending? && OnboardingFormAccess.allowed?(current_user, current_company, :quarantine) &&
              !review.same_person_reviewer?(current_user)
          )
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
