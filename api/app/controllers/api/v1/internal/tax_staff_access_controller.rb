# frozen_string_literal: true

module Api
  module V1
    module Internal
      # Authoritative server-to-server verification endpoint for Cornerstone Tax's
      # shared staff entrance (#866). Mounted only when payroll_routes is true
      # (never in APP_PROCESS_ROLE=employee_web).
      class TaxStaffAccessController < ActionController::API
        MIN_SHARED_SECRET_BYTES = 32

        rescue_from StandardError, with: :render_verification_unavailable

        before_action :set_no_store_cache_header
        before_action :authenticate_shared_secret!

        # POST /api/v1/internal/tax_staff_access/verify
        def verify
          result = TaxStaffAccess::Verifier.new(
            token: params[:token],
            origin: params[:origin]
          ).call

          render json: result.body, status: result.status
        end

        private

        def set_no_store_cache_header
          response.headers["Cache-Control"] = "no-store"
        end

        def render_verification_unavailable(error)
          response.headers["Cache-Control"] = "no-store"
          Rails.logger.error("[TaxStaffAccessController] Verification failed unexpectedly: #{error.class}")
          render json: {
            authorized: false,
            error: "Tax staff verification is temporarily unavailable",
            code: "verification_unavailable"
          }, status: :service_unavailable
        end

        def authenticate_shared_secret!
          expected = ENV["TAX_STAFF_AUTH_SHARED_SECRET"].to_s
          if expected.bytesize < MIN_SHARED_SECRET_BYTES
            return render json: {
              authorized: false,
              error: "Tax staff auth verification is not configured",
              code: "verification_not_configured"
            }, status: :service_unavailable
          end

          provided = request.headers["X-Shared-Secret"].to_s
          if provided.empty? || !ActiveSupport::SecurityUtils.secure_compare(provided, expected)
            render json: {
              authorized: false,
              error: "Invalid shared secret",
              code: "invalid_shared_secret"
            }, status: :unauthorized
          end
        end
      end
    end
  end
end
