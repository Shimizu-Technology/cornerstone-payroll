# frozen_string_literal: true

module Api
  module V1
    module Admin
      class W4ReviewsController < BaseController
        before_action :private_response!
        before_action :require_digital_w4!
        before_action -> { require_capability!(:payroll_operations) }
        before_action :set_review, except: :index

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from W4ReviewDecision::AccessDenied, W4EvidenceCopy::AccessDenied, ActiveRecord::ReadOnlyError do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from W4ReviewDecision::Conflict do |error|
          render json: { error: error.message, data: review_detail }, status: :conflict
        end

        rescue_from W4EvidenceCopy::Invalid do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from W4PaperEntryService::Error do |error|
          render json: { error: error.message, details: { error.field => [ error.message ] } }, status: :unprocessable_entity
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
          render json: { data: rows }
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
          send_w4(W4EvidenceCopy.new(request: @review, actor: current_user).agency!(reason: params[:reason]), "tax-agency")
        end

        private

        def private_response!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def require_digital_w4!
          raise ModuleSwitch::Off, "Digital W-4 is not enabled for this company" unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
        end

        def reviews
          EmployeeChangeRequest.w4.for_company(current_company_id).includes(:company, :employee, :employee_w4_signature)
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
