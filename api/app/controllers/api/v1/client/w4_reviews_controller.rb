# frozen_string_literal: true

module Api
  module V1
    module Client
      # Client manager W-4 review (onboarding spec v5 §4, §8.1). The same
      # decision path as Admin::W4ReviewsController (EmployeeChangeRequest and
      # W4ReviewDecision); the admin controller isn't opened to clients.
      class W4ReviewsController < BaseController
        include ClientFormReviewAccess

        before_action :set_review, except: :index
        before_action :require_full_copy_access!, only: :agency_copy

        rescue_from ModuleSwitch::Off do
          render json: { error: "Not found", code: "module_switched_off" }, status: :not_found
        end

        rescue_from W4ReviewDecision::AccessDenied, W4EvidenceCopy::AccessDenied, ActiveRecord::ReadOnlyError do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from W4ReviewDecision::Conflict do |error|
          render json: { error: error.message, data: review_detail }, status: :conflict
        end

        rescue_from W4PaperEntryService::Error do |error|
          render json: { error: error.message, details: { error.field => [ error.message ] } }, status: :unprocessable_entity
        end

        rescue_from W4EvidenceCopy::Invalid do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        rescue_from W4EvidenceCopy::Unavailable, OfficialPdfOverlay::TemplateUnavailableError, KeyError,
          R2StorageService::ConfigurationError do
          render json: { error: "This Form W-4 copy is unavailable." }, status: :service_unavailable
        end

        rescue_from EmployeeProfileIdentity::LinkCheckUnavailable do |error|
          render json: { error: error.message }, status: :service_unavailable
        end

        def index
          rows = reviews.pending.map { |review| W4ReviewDetails.new(review, actor: current_user).summary }
          rows.sort_by! { |row| [ row.dig(:apply_by, :pay_date) || row.fetch(:due_on).iso8601, row.fetch(:due_on), row.fetch(:id) ] }
          render json: { data: rows, permissions: ClientManagerPolicy.permissions(current_user, current_company) }
        end

        def show
          render json: { data: review_detail }
        end

        def apply
          @review.apply!(actor: current_user, effective_on: params[:effective_on], target_pay_date: params[:target_pay_date],
            confirmed_election_id: params[:confirmed_election_id])
          render json: { data: review_detail }
        end

        def invalid
          @review.reject!(actor: current_user, invalid_reason: params[:reason], review_notes: params[:note])
          render json: { data: review_detail }
        end

        def masked_copy
          send_w4(W4EvidenceCopy.new(request: @review, actor: current_user).masked!, "masked")
        end

        def agency_copy
          send_w4(W4EvidenceCopy.new(request: @review, actor: current_user).agency!(reason: full_copy_reason), "full")
        end

        private

        def form_review_action = :review_w4

        def form_switch_key = W4PaperEntryService::KEY

        def reviews
          EmployeeChangeRequest.w4.for_company(current_company.id).includes(:company, :employee, :employee_w4_signature)
        end

        def set_review
          @review = reviews.find_by(id: params[:id])
          render json: { error: "W-4 review not found" }, status: :not_found unless @review
        end

        def review_detail
          W4ReviewDetails.new(@review.reload, actor: current_user).detail
        end

        def send_w4(bytes, label)
          send_data bytes, filename: "form-w4-#{label}.pdf", type: "application/pdf", disposition: "attachment"
          private_response!
        end
      end
    end
  end
end
