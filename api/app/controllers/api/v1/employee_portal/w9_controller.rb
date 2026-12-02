# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class W9Controller < BaseController
        include RecentVerification

        before_action :require_contractor_w9_access!
        before_action :require_active_link!, only: %i[preview sign]
        before_action :require_direct_signer!, only: :sign
        before_action :require_recent_verification!, only: :sign

        rescue_from W9PayloadBuilder::Invalid, W9SigningService::Error do |error|
          render json: { error: error.message, code: error.try(:code), details: { error.field => [ error.message ] } }.compact,
            status: :unprocessable_entity
        end

        rescue_from ModuleSwitch::Off do
          head :not_found
        end

        rescue_from W9SigningService::GateBlocked do |error|
          render json: { error: error.message, code: error.code || "w9_ceremony_not_approved" }, status: :service_unavailable
        end

        rescue_from W9PayloadBuilder::ForeignPayeeError do |error|
          render json: error.guidance, status: :unprocessable_entity
        end

        rescue_from W9SigningService::PayloadMismatch do |error|
          render json: { error: error.message, code: error.code }, status: :conflict
        end

        def show
          ceremony = W9CeremonyVersion.current || W9CeremonyVersion.fallback_draft
          edition = W9FormEdition.fetch(ceremony.form_revision)
          submissions = EmployeeW9Submission.without_tin
            .where(company_id: current_company_id, employee_id: current_employee.id)
            .includes(:review_request)
            .recent_first
            .limit(10)

          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: {
            data: {
              company_name: current_company.name,
              w9_on_file: current_employee.w9_on_file?,
              can_sign: Current.view_as_grant.nil? && @employee_link&.active? && ceremony.usable_for_company?(current_company),
              form_revision: ceremony.form_revision,
              form_label: edition.label,
              official_form_url: edition.source_url,
              ceremony: {
                id: ceremony.id,
                version: ceremony.version,
                form_revision: ceremony.form_revision,
                certification_text: ceremony.certification_text,
                program_notice: ceremony.program_notice,
                digest: ceremony.digest,
                status: ceremony.status
              },
              submissions: submissions.map do |sub|
                {
                  id: sub.id,
                  source: sub.source,
                  received_on: sub.received_on.iso8601,
                  tin_type: sub.tin_type,
                  masked_tin: sub.masked_tin,
                  backup_withholding_item2_struck: sub.backup_withholding_item2_struck?,
                  status: sub.review_request&.status
                }
              end
            }
          }
        end

        def preview
          ceremony = W9CeremonyVersion.ensure_draft!
          unless ceremony.usable_for_company?(current_company)
            raise W9SigningService::GateBlocked.new("Electronic Form W-9 signing is not yet approved for this company.", code: "w9_ceremony_not_approved")
          end
          built = W9PayloadBuilder.new(w9_entry_params).call!
          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: {
            data: {
              canonical_payload: built.payload,
              payload_sha256: built.payload_sha256,
              masked_tin: W9TinFingerprint.mask_tin(built.tin_type, built.payload["tin_last4"]),
              ceremony: {
                id: ceremony.id,
                version: ceremony.version,
                certification_text: ceremony.certification_text,
                program_notice: ceremony.program_notice,
                digest: ceremony.digest
              }
            }
          }
        end

        def sign
          result = nil
          Employee.transaction(requires_new: true) do
            @employee_link.lock!
            unless writable_link?
              head :not_found
              next
            end

            session_ref = Digest::SHA256.hexdigest(@clerk_token_payload&.fetch("sid", nil).to_s.presence || "portal-#{current_user.id}-#{Time.current.to_i}")
            result = W9SigningService.new(
              company: current_company,
              employee: current_employee,
              entries: w9_entry_params,
              payload_sha256: params[:payload_sha256],
              typed_name: params[:typed_name],
              signer_title: params[:signer_title],
              ceremony_version_id: params[:ceremony_version_id],
              employee_account_link: @employee_link,
              auth_method: "portal_step_up",
              verified_at: Time.current,
              session_ref_sha256: session_ref,
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              actor: current_user
            ).call!
          end
          return if performed?

          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: {
            data: {
              submission_id: result.submission.id,
              received_on: result.submission.received_on.iso8601,
              tin_type: result.submission.tin_type,
              masked_tin: result.submission.masked_tin,
              backup_withholding_item2_struck: result.submission.backup_withholding_item2_struck?,
              applied_for: result.submission.applied_for?,
              status: result.review_request.status
            }
          }, status: :created
        end

        private

        def current_company
          employee_access_context&.company
        end

        def current_employee
          employee_access_context&.employee
        end

        def require_active_link!
          head :not_found unless @employee_link&.active?
        end

        def writable_link?
          @employee_link.active? && !@employee_link.activation_locked? &&
            EmployeeLinks.openable?(@current_user, @employee_link, azp: @clerk_token_payload["azp"], origin: request_origin)
        end

        def require_direct_signer!
          return unless impersonated_session?

          render json: { error: "Only #{current_employee.display_name} can sign Form W-9." }, status: :forbidden
        end

        def require_contractor_w9_access!
          company = current_company
          employee = current_employee
          allowed = company && employee &&
            employee.contractor? &&
            CompanyFeatures.for(company).employee_portal_feature?(:tax_forms) &&
            ModuleSwitch.on?(company, W9Digital::KEY)
          head :not_found unless allowed
        end

        def w9_entry_params
          source = params[:w9].is_a?(ActionController::Parameters) ? params.require(:w9) : params
          source.permit(
            :line1_name, :line2_business_name, :line3a_tax_classification,
            :line3a_llc_tax_code, :line3a_other_description, :line3b_foreign_partners,
            :line4_exempt_payee_code, :line4_fatca_exemption_code,
            :line5_address, :line6_city, :line6_state, :line6_zip,
            :line7_account_numbers, :tin_type, :tin,
            :backup_withholding_item2_struck, :us_person_certified
          )
        end
      end
    end
  end
end
