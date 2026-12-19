# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # POST /api/v1/employee/phone_sign_in { phone, password }: the first
      # step of a phone login's sign-in, before any session exists
      # (EmployeeLinks::PhoneSignIn). Answers { ticket }, for
      # Clerk, which then texts the code. Only the
      # employee app's own pages may call it. Limited in
      # EmployeeLinks::PhoneSignInAttempts, after the per-address limits in
      # config/initializers/rack_attack.rb.
      #
      # GET answers { available }: whether the shared employee app address,
      # where the employer isn't known yet, should offer a phone number at all.
      # Never to an address POST would refuse.
      class PhoneSignInsController < ActionController::API
        include EmployeePortalRequestContext
        include EmployeeLinkCheckParams
        include CompanyRlsScoped

        FAILED = "That phone number and password don't match. Check them and try again, or ask your manager for help."
        UNAVAILABLE = "Phone sign-in isn't available right now. Try again later."
        # Clerk's password check takes longer for a real account, so refusals
        # wait for the next full step (EmployeeLinks::ResponseFloor). A request
        # stopped before that check (nothing to check, or over a limit) doesn't
        # wait: it looked up no login, so its timing says nothing.
        REFUSAL_STEP = 1.5

        def show
          response.headers["Cache-Control"] = "no-store"
          render json: { available: EmployeeLinks::AppUrl.app_origin?(request.headers["Origin"]) && EmployeeLinks.phone_sign_in_anywhere? }
        end

        def create
          response.headers["Cache-Control"] = "no-store"
          return head :forbidden if request.headers[ViewAsGrant::HEADER] || !EmployeeLinks::AppUrl.app_origin?(request.headers["Origin"])
          return render json: { error: INVALID }, status: :bad_request if (request.query_parameters.keys & %w[phone password device_token]).any?

          link_check_started!
          result = EmployeeLinks::PhoneSignIn.call(phone: link_body_param(:phone), password: link_body_param(:password),
            ip: Rack::Attack.throttle_ip(Rack::Attack::Request.new(request.env)), device_token: link_body_param(:device_token),
            site_company: site_company)
          wait_for_response_floor(step: REFUSAL_STEP) unless result.outcome.in?(%i[ticket invalid limited])
          case result.outcome
          when :ticket then render json: { ticket: result.ticket }
          when :limited
            response.headers["Retry-After"] = result.retry_after.to_s
            render json: { error: "Too many tries.", code: "phone_sign_in_limited" }, status: :too_many_requests
          when :unavailable then render json: { error: UNAVAILABLE, code: "phone_sign_in_unavailable" }, status: :service_unavailable
          else render json: { error: FAILED, code: "phone_sign_in_failed" }, status: :unprocessable_content
          end
        end

        private

        def site_company
          company_id = TenantSubdomainRegistry.enabled_origin_company_id(request.headers["Origin"])
          Company.find_by(id: company_id) if company_id
        end

        def rls_system_reason
          "Check an employee phone sign-in before any session exists"
        end
      end
    end
  end
end
