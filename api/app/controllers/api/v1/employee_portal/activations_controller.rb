# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # POST /api/v1/employee/activation: sign-up for a person with no Payroll
      # login, reachable before any session exists. The body carries a token
      # or a one-time code, date of birth, SSN last 4, and the email to sign
      # up with, or instead a phone where the company allows phone sign-in
      # (EmployeeLinks::ActivateByPhone; docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
      # Rate limited in config/initializers/rack_attack.rb.
      #
      # Starting an account and being sent to sign in get the same status and
      # the same fields. Telling them apart still needs a valid invite secret
      # plus DOB and SSN-4, under the lockout and per-invite limits; that
      # remaining "this address has a login" signal is an accepted residual
      # (M4-2 plan).
      class ActivationsController < ActionController::API
        include EmployeePortalRequestContext
        include EmployeeLinkCheckParams
        include CompanyRlsScoped

        before_action :set_employee_portal_no_store
        before_action :reject_query_credentials!

        FAILED = "We couldn't verify those details. Check them and try again, or ask your manager for a new invite."
        SIGN_IN = "We couldn't start a new account with that email. If you already have an account, sign in and " \
          "choose \"Add employee access\". Otherwise, try a different email."
        SIGN_IN_PHONE = "We couldn't start a new account with that phone number. If you already have an account, " \
          "sign in. Otherwise, try a different number or ask your manager."
        UNAVAILABLE = "Sign-up isn't available right now. Try again later."
        PASSWORD_REQUIRED = "Choose a password of at least 8 characters."

        def create
          return head :forbidden if request.headers[ViewAsGrant::HEADER]
          return render_live_protections_unavailable if live_origin_protections_refused?

          return render_unavailable if WriteMaintenance.enabled?

          terms_version = require_current_employee_terms
          return unless terms_version

          link_check_started!
          return create_with_phone(terms_version) if link_body_param(:phone).present?

          result = EmployeeLinks::Activate.call(
            **link_check_params, email: link_body_param(:email), use_for_notices: link_body_param(:use_for_notices),
            request: request, terms_version: terms_version
          )
          wait_for_response_floor unless result.outcome == :sign_up
          case result.outcome
          when :sign_up then render json: { next: "sign_up", sign_up_url: result.url, message: nil }
          when :sign_in then render json: { next: "sign_in", sign_up_url: nil, message: SIGN_IN }
          when :unavailable then render_unavailable
          when :email_mismatch then render_refusal(EmployeeLinks::EMAIL_MISMATCH, "email_mismatch")
          when :code_retired then render_refusal(EmployeeLinks::CODE_RETIRED, "code_retired")
          else render json: { error: FAILED, code: "activation_failed" }, status: :unprocessable_content
          end
        end

        private

        # Both a new phone sign-up and a retry of one answer sign_in_phone:
        # the person signs in with a text code, which binds the link.
        def create_with_phone(terms_version)
          phone = link_body_param(:phone)
          unless User.normalize_sign_in_phone(phone).then { |normalized| normalized && PhoneSignInRegions.allowed?(normalized) }
            places = PhoneSignInRegions.labels
            message = places.any? ? "We can't text that number. Use a mobile number from: #{places.join(', ')}." : "Phone sign-up isn't available right now."
            return render json: { error: message,
                                  code: "phone_number_unsupported", regions: places }, status: :unprocessable_content
          end

          result = EmployeeLinks::ActivateByPhone.call(
            **link_check_params, phone: phone, password: link_body_param(:password), request: request, terms_version: terms_version
          )
          wait_for_response_floor unless result.outcome == :sign_in_phone
          case result.outcome
          when :sign_in_phone then render json: { next: "sign_in_phone", sign_up_url: nil, message: nil }
          when :sign_in then render json: { next: "sign_in", sign_up_url: nil, message: SIGN_IN_PHONE }
          when :unavailable then render_unavailable
          when :phone_sign_in_off then render_refusal(EmployeeLinks::PHONE_SIGN_IN_OFF, "phone_sign_in_off")
          when :phone_code_only then render_refusal(EmployeeLinks::PHONE_CODE_ONLY, "phone_code_only")
          when :password_required then render_refusal(PASSWORD_REQUIRED, "password_required")
          # Clerk's own reason (too short, found in a breach, ...), only after the check passed.
          when :password_rejected then render_refusal(result.message.presence || PASSWORD_REQUIRED, "password_rejected")
          else render json: { error: FAILED, code: "activation_failed" }, status: :unprocessable_content
          end
        end

        def set_employee_portal_no_store
          response.headers["Cache-Control"] = "no-store"
        end

        def rls_system_reason
          "Check employee app sign-up before any session exists"
        end

        def render_refusal(message, code)
          render json: { error: message, code: code }, status: :unprocessable_content
        end

        def live_origin_protections_refused?
          reasons = EmployeeAppSwitch::Enforcement.live_runtime_reasons
          return false if reasons.empty?

          company_id = TenantSubdomainRegistry.enabled_origin_company_id(request.headers["Origin"])
          return false unless company_id

          company = Company.find_by(id: company_id)
          return false if company.nil? || company.demo?

          EmployeeAppSwitch::Enforcement.record_live_denial!(
            company: company,
            surface: "employee_activation",
            reasons: reasons,
            request: request
          )
          true
        end

        def render_live_protections_unavailable
          render json: EmployeeAppSwitch::Enforcement.unavailability_payload, status: :forbidden
        end

        def render_unavailable
          render json: { error: UNAVAILABLE, code: "activation_unavailable" }, status: :service_unavailable
        end
      end
    end
  end
end
