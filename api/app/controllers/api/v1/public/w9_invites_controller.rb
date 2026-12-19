# frozen_string_literal: true

module Api
  module V1
    module Public
      # A contractor's emailed W-9 link. The token is sent once, in the exchange
      # body, for a link session. The link session sends and checks the emailed
      # code, and the code opens the verified session that fills in and signs.
      # Before the code, no answer names the company, the person, the address or
      # the link's state, and every link that can't be used gets the same 404.
      class W9InvitesController < ActionController::API
        LINK_SESSION_HEADER = "X-W9-Link-Session"
        SESSION_HEADER = "X-W9-Session-Token"
        LINK_SESSION_ACTIONS = %w[send_otp verify_otp not_meant_for_me].freeze

        before_action :set_private_headers!
        around_action :with_invite_scope!

        rescue_from W9InviteService::Error, W9PayloadBuilder::Invalid, W9SigningService::Error do |error|
          render json: { error: error.message, code: error.try(:code), details: { error.field => [ error.message ] } }.compact,
            status: :unprocessable_entity
        end

        rescue_from W9InviteService::Unavailable, W9InviteService::GateBlocked, W9SigningService::GateBlocked,
          W9SigningService::MissingPortalAccess, ModuleSwitch::Off do
          render_unavailable
        end

        rescue_from W9InviteService::LockedOut do |error|
          render json: { error: error.message, code: error.code }, status: :too_many_requests
        end

        rescue_from W9InviteService::VerificationRequired do |error|
          render json: { error: error.message, code: error.code }, status: :unauthorized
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

        def exchange
          link_session = W9InviteService.exchange!(invite: @invite, token_digest: @credential_digest, **request_source)
          render json: { data: { state: "ready", link_session: link_session } }
        end

        def send_otp
          W9InviteService.send_otp!(invite: @invite, exchange_digest: @credential_digest, **request_source)
          render json: { data: { state: "code_sent" } }
        end

        def verify_otp
          result = W9InviteService.verify_otp!(invite: @invite, exchange_digest: @credential_digest, code: params[:code], **request_source)
          render json: {
            data: {
              session_token: result.session_token,
              verified_at: result.invite.otp_verified_at.utc.iso8601,
              request: serialize_request(@ceremony),
              prefill: { line1_name: prefilled_name(result.invite.employee) }
            }
          }
        end

        def not_meant_for_me
          W9InviteService.report_misdirected!(invite: @invite, exchange_digest: @credential_digest, **request_source)
          render json: { data: { state: "stopped" } }
        end

        def record_step
          step = params[:step].to_s
          unless W9Digital::STEP_NAMES.include?(step)
            return render json: { error: "Choose a valid form step." }, status: :unprocessable_entity
          end

          W9InviteService.record_step!(invite: @invite, session_digest: @credential_digest, step: step, **request_source)
          render json: { data: { recorded: true } }
        end

        def preview
          render json: { data: signing_service.preview! }
        end

        def sign
          result = signing_service.call!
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

        # Finds the invite by the one credential this action accepts. Nothing is
        # trusted from this unlocked read but its ids: the services check the
        # credential, and the rest, again under the locks.
        def with_invite_scope!
          column, secret = credential
          @credential_digest = EmployeeW9Invite.digest_token(secret.to_s[W9Digital::TOKEN_PATTERN])
          return render_unavailable unless @credential_digest

          invite_id, company_id = TenantScope.as_system(reason: "Resolve contractor W-9 invite credential") do
            EmployeeW9Invite.where(column => @credential_digest).pick(:id, :company_id)
          end
          return render_unavailable unless invite_id

          TenantScope.with_company(company_id) do
            @company = Company.find(company_id)
            @invite = EmployeeW9Invite.includes(:employee).find_by(id: invite_id, company_id: company_id)
            @ceremony = W9CeremonyVersion.ensure_draft!
            return render_unavailable unless @invite && @ceremony.usable_for_company?(@company)

            yield
          end
        end

        def credential
          if action_name == "exchange"
            # The body only: a query string would reach access logs.
            [ :token_digest, request.request_parameters[:token] ]
          elsif LINK_SESSION_ACTIONS.include?(action_name)
            [ :exchange_session_digest, request.headers[LINK_SESSION_HEADER] ]
          else
            [ :otp_session_digest, request.headers[SESSION_HEADER] ]
          end
        end

        def render_unavailable
          render json: { error: W9InviteService::LINK_UNAVAILABLE, code: "link_unavailable" }, status: :not_found
        end

        def request_source
          { ip_address: request.remote_ip, user_agent: request.user_agent }
        end

        def signing_service
          W9SigningService.new(
            company: @company, employee: @invite.employee, invite: @invite, entries: w9_entry_params,
            payload_sha256: params[:payload_sha256], preview_token: params[:preview_token],
            typed_name: params[:typed_name], signer_title: params[:signer_title],
            ceremony_version_id: action_name == "sign" ? params[:ceremony_version_id] : nil,
            auth_method: "invite_email_otp", session_ref_sha256: @credential_digest, **request_source
          )
        end

        # The emailed code alone never shows a stored address or business name.
        def prefilled_name(employee)
          employee.legal_name unless employee.business_contractor?
        end

        def serialize_request(ceremony)
          edition = W9FormEdition.fetch(ceremony.form_revision)
          {
            company_name: @company.name,
            demo_company: @company.demo?,
            form_revision: ceremony.form_revision,
            form_label: edition.label,
            official_form_url: edition.source_url,
            paper_alternative_notice: "You are not required to sign electronically. You may give #{@company.name} a signed paper Form W-9 instead.",
            ceremony: serialize_ceremony(ceremony)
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
