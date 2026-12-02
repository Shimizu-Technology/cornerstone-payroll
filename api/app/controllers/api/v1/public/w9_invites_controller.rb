# frozen_string_literal: true

module Api
  module V1
    module Public
      class W9InvitesController < ActionController::API
        before_action :set_private_headers!
        around_action :with_invite_scope!

        rescue_from W9InviteService::Error, W9PayloadBuilder::Invalid, W9SigningService::Error do |error|
          render json: { error: error.message, code: error.try(:code), details: { error.field => [ error.message ] } }.compact,
            status: :unprocessable_entity
        end

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from W9InviteService::GateBlocked, W9SigningService::GateBlocked do |error|
          render json: { error: error.message, code: error.code || "w9_ceremony_not_approved" }, status: :service_unavailable
        end

        rescue_from W9InviteService::Expired do |error|
          render json: { error: error.message, code: error.code || "invite_expired" }, status: :gone
        end

        rescue_from W9InviteService::LockedOut do |error|
          render json: { error: error.message, code: error.code || "otp_locked" }, status: :too_many_requests
        end

        rescue_from W9PayloadBuilder::ForeignPayeeError do |error|
          render json: error.guidance, status: :unprocessable_entity
        end

        rescue_from W9SigningService::PayloadMismatch do |error|
          render json: { error: error.message, code: error.code }, status: :conflict
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        def show
          @invite.append_access_event!(event: "link_opened", ip_address: request.remote_ip, user_agent: request.user_agent)
          ceremony = current_usable_ceremony!
          edition = W9FormEdition.fetch(ceremony.form_revision)

          render json: {
            data: {
              company_name: @company.name,
              demo_company: @company.demo?,
              masked_email: @invite.masked_email,
              expires_at: @invite.expires_at.utc.iso8601,
              otp_verified: @invite.otp_verified_at.present? && valid_session_header?,
              otp_locked_out: @invite.otp_locked_out?,
              form_revision: ceremony.form_revision,
              form_label: edition.label,
              official_form_url: edition.source_url,
              paper_alternative_notice: "You are not required to sign electronically. You may give #{@company.name} a signed paper Form W-9 instead.",
              ceremony: serialize_ceremony(ceremony)
            }
          }
        end

        def send_otp
          current_usable_ceremony!
          W9InviteService.send_otp!(invite: @invite, ip_address: request.remote_ip, user_agent: request.user_agent)
          render json: {
            data: {
              masked_email: @invite.masked_email,
              otp_expires_at: @invite.reload.otp_expires_at.utc.iso8601
            }
          }
        end

        def verify_otp
          current_usable_ceremony!
          result = W9InviteService.verify_otp!(
            invite: @invite,
            code: params[:code],
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          )

          render json: {
            data: {
              session_token: result.session_token,
              verified_at: result.invite.otp_verified_at.utc.iso8601,
              prefill: safe_prefill(@invite.employee)
            }
          }
        end

        def record_step
          require_verified_session!
          step = params[:step].to_s.strip.first(60)
          return render json: { error: "Step name is required." }, status: :unprocessable_entity if step.blank?

          @invite.append_access_event!(event: "step_viewed", step: step, ip_address: request.remote_ip, user_agent: request.user_agent)
          render json: { data: { recorded: true } }
        end

        def preview
          require_verified_session!
          ceremony = current_usable_ceremony!
          built = W9PayloadBuilder.new(w9_entry_params).call!
          @invite.append_access_event!(event: "step_viewed", step: "review", ip_address: request.remote_ip, user_agent: request.user_agent)

          render json: {
            data: {
              canonical_payload: built.payload,
              payload_sha256: built.payload_sha256,
              masked_tin: W9TinFingerprint.mask_tin(built.tin_type, built.payload["tin_last4"]),
              ceremony: serialize_ceremony(ceremony)
            }
          }
        end

        def sign
          require_verified_session!
          result = W9SigningService.new(
            company: @company,
            employee: @invite.employee,
            entries: w9_entry_params,
            payload_sha256: params[:payload_sha256],
            typed_name: params[:typed_name],
            signer_title: params[:signer_title],
            ceremony_version_id: params[:ceremony_version_id],
            invite: @invite,
            auth_method: "invite_email_otp",
            verified_at: @invite.otp_verified_at,
            session_ref_sha256: @invite.otp_session_digest,
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          ).call!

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

        def set_private_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def with_invite_scope!
          digest = EmployeeW9Invite.digest_token(params[:token])
          if digest.blank?
            return render json: { error: "Form W-9 invite not found" }, status: :not_found
          end

          invite_ref = TenantScope.as_system(reason: "Resolve contractor W-9 invite token") do
            EmployeeW9Invite.where(token_digest: digest).pick(:id, :company_id)
          end
          if invite_ref.nil?
            return render json: { error: "Form W-9 invite not found" }, status: :not_found
          end

          invite_id, company_id = invite_ref
          TenantScope.with_company(company_id) do
            @company = Company.find(company_id)
            raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(@company, W9Digital::KEY)

            @invite = EmployeeW9Invite.includes(:employee).find_by(id: invite_id, company_id: company_id)
            return render json: { error: "Form W-9 invite not found" }, status: :not_found unless @invite

            W9InviteService.ensure_invite_usable!(@invite)
            yield
          end
        end

        def current_usable_ceremony!
          ceremony = W9CeremonyVersion.ensure_draft!
          unless ceremony.usable_for_company?(@company)
            raise W9InviteService::GateBlocked.new(
              "Electronic Form W-9 signing requires counsel-approved wording (tracker item 12c) and recorded Guam DRT confirmation.",
              code: "w9_ceremony_not_approved"
            )
          end
          ceremony
        end

        def session_token_header
          request.headers["X-W9-Session-Token"].to_s.strip.presence
        end

        def valid_session_header?
          @invite.session_verified?(session_token_header)
        end

        def require_verified_session!
          return if valid_session_header?

          render json: { error: "Verify your email with the 6-digit code before continuing.", code: "otp_verification_required" },
            status: :unauthorized
        end

        def safe_prefill(employee)
          {
            line1_name: employee.business_contractor? ? (employee.business_name.presence || employee.full_name) : employee.full_name,
            line2_business_name: employee.business_contractor? ? nil : employee.business_name,
            line3a_tax_classification: employee.business_contractor? ? "llc" : "individual_sole_proprietor",
            line5_address: employee.address_line1,
            line6_city: employee.city,
            line6_state: employee.state.presence || "GU",
            line6_zip: employee.zip
          }
        end

        def serialize_ceremony(ceremony)
          {
            id: ceremony.id,
            version: ceremony.version,
            form_revision: ceremony.form_revision,
            certification_text: ceremony.certification_text,
            program_notice: ceremony.program_notice,
            digest: ceremony.digest,
            status: ceremony.status
          }
        end

        def w9_entry_params
          source = params[:w9].is_a?(ActionController::Parameters) ? params.require(:w9) : params
          source.permit(
            :line1_name,
            :line2_business_name,
            :line3a_tax_classification,
            :line3a_llc_tax_code,
            :line3a_other_description,
            :line3b_foreign_partners,
            :line4_exempt_payee_code,
            :line4_fatca_exemption_code,
            :line5_address,
            :line6_city,
            :line6_state,
            :line6_zip,
            :line7_account_numbers,
            :tin_type,
            :tin,
            :backup_withholding_item2_struck,
            :us_person_certified
          )
        end
      end
    end
  end
end
