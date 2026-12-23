# frozen_string_literal: true

module Api
  module V1
    module Public
      # A W-2 employee's emailed W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md),
      # the twin of W9InvitesController. The token is sent once, in the
      # exchange body, for a link session. The link session sends and checks
      # the emailed code, and the code opens the signing session that fills in
      # and signs. Before the code, no answer names the company, the person,
      # the address or the link's state, and every link that can't be used
      # gets the same 404.
      class W4InvitesController < ActionController::API
        LINK_SESSION_HEADER = "X-W4-Link-Session"
        SESSION_HEADER = "X-W4-Session-Token"
        LINK_SESSION_ACTIONS = %w[send_otp verify_otp not_meant_for_me].freeze

        before_action :set_private_headers!
        around_action :with_invite_scope!

        rescue_from W4LinkService::Error do |error|
          render json: { error: error.message, code: error.code, details: { error.field => [ error.message ] } }.compact,
            status: :unprocessable_entity
        end

        rescue_from W4LinkService::Unavailable, ModuleSwitch::Off do
          render_unavailable
        end

        rescue_from W4LinkService::LockedOut do |error|
          render json: { error: error.message, code: error.code }, status: :too_many_requests
        end

        rescue_from W4LinkService::VerificationRequired do |error|
          render json: { error: error.message, code: error.code }, status: :unauthorized
        end

        rescue_from W4EmployeeEntries::Error do |error|
          next render_unavailable if error.code == "w4_signing_unavailable"

          render json: { code: error.code, error: error.message }, status: error.status
        end

        rescue_from W4SsnFingerprint::KeyUnavailable do
          render json: { code: "w4_fingerprint_unavailable", error: "Social Security number verification is unavailable. Try again later." },
            status: :service_unavailable
        end

        rescue_from OfficialPdfOverlay::TemplateUnavailableError, R2StorageService::UploadError,
          R2StorageService::DownloadError, R2StorageService::ConfigurationError do
          render json: { code: "w4_copy_unavailable", error: "The W-4 couldn't be saved. Try again later." }, status: :service_unavailable
        end

        def exchange
          link_session = W4LinkService.exchange!(invite: @invite, token_digest: @credential_digest, **request_source)
          render json: { data: { state: "ready", link_session: link_session } }
        end

        def send_otp
          W4LinkService.send_otp!(invite: @invite, exchange_digest: @credential_digest, **request_source)
          render json: { data: { state: "code_sent" } }
        end

        def verify_otp
          result = W4LinkService.verify_otp!(invite: @invite, exchange_digest: @credential_digest, code: request.request_parameters[:code],
            **request_source)
          render json: {
            data: {
              session_token: result.session_token,
              verified_at: result.invite.otp_verified_at.utc.iso8601,
              session_expires_at: (result.invite.otp_verified_at + W4LinkRules::SESSION_LIFETIME).utc.iso8601,
              request: {
                company_name: @company.name,
                demo_company: @company.demo?,
                paper_alternative_notice: "You don't have to sign electronically. You can give #{@company.name} a signed paper Form W-4 instead."
              }
            }
          }
        end

        def not_meant_for_me
          W4LinkService.report_misdirected!(invite: @invite, exchange_digest: @credential_digest, **request_source)
          render json: { data: { state: "stopped" } }
        end

        def draft
          render json: { data: signing.draft_state }
        end

        def save_step
          input = request.request_parameters
          render json: { data: signing.save_step!(step: input["step"], year: input["year"], draft_id: input["draft_id"],
            entries: input["w4_entries"], ssn: input["ssn"], payload_sha256: input["payload_sha256"]) }
        end

        def confirm
          input = request.request_parameters
          render json: { data: signing.confirm!(draft_id: input["draft_id"], payload_sha256: input["payload_sha256"]) }
        end

        def sign
          input = request.request_parameters
          submission = signing.sign!(draft_id: input["draft_id"], entries: input["w4_entries"],
            payload_sha256: input["payload_sha256"], ceremony_id: input["ceremony_version_id"], ceremony_digest: input["ceremony_digest"],
            typed_name: input["typed_name"], ip_address: request.remote_ip, user_agent: request.user_agent)
          signature = submission.employee_w4_signature
          timing = submission.w4_timing
          render json: {
            data: {
              year: signature.form_year,
              received_on: signature.received_on.iso8601,
              expected_pay_date: timing.default_target&.pay_date&.iso8601,
              apply_by_pay_date: timing.timing.apply_by&.pay_date&.iso8601,
              due_on: timing.due_on.iso8601
            }
          }, status: :created
        end

        private

        def set_private_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["X-Content-Type-Options"] = "nosniff"
          response.headers["Referrer-Policy"] = "no-referrer"
        end

        # Finds the link by the one credential this action accepts. Nothing is
        # trusted from this unlocked read but its ids: the services check the
        # credential, and the rest, again under the locks.
        def with_invite_scope!
          column, secret = credential
          @credential_digest = EmployeeW4Invite.digest_token(secret.to_s[W4LinkRules::TOKEN_PATTERN])
          return render_unavailable unless @credential_digest

          invite_id, company_id = TenantScope.as_system(reason: "Resolve W-4 link credential") do
            EmployeeW4Invite.where(column => @credential_digest).pick(:id, :company_id)
          end
          return render_unavailable unless invite_id

          TenantScope.with_company(company_id) do
            @company = Company.find(company_id)
            @invite = EmployeeW4Invite.includes(:employee).find_by(id: invite_id, company_id: company_id)
            return render_unavailable unless @invite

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
          render json: { error: W4LinkService::LINK_UNAVAILABLE, code: "link_unavailable" }, status: :not_found
        end

        def request_source
          { ip_address: request.remote_ip, user_agent: request.user_agent }
        end

        def signing
          W4LinkSigning.new(invite: @invite, session_digest: @credential_digest)
        end
      end
    end
  end
end
