# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class W4Controller < BaseController
        include EmployeePortalFrozenDocuments
        include RecentVerification

        REVIEW_STATUSES = { "pending" => "pending", "approved" => "applied", "superseded" => "superseded",
          "rejected" => "invalid", "cancelled" => "invalid" }.freeze

        before_action :require_history_access!
        before_action :require_active_signer!, only: %i[draft save_step discard confirm sign]
        before_action :require_enforced_mfa!, only: %i[draft save_step confirm sign]

        rescue_from ModuleSwitch::Off, with: :module_switched_off
        rescue_from W4EmployeeEntries::Error, with: :w4_error
        rescue_from W4EmployeeSigning::SecondFactorRequired, with: :second_factor_required
        rescue_from W4SsnFingerprint::KeyUnavailable, with: :fingerprint_unavailable
        rescue_from OfficialPdfOverlay::TemplateUnavailableError, R2StorageService::UploadError,
          R2StorageService::DownloadError, R2StorageService::ConfigurationError, with: :copy_unavailable

        def show
          context = employee_access_context
          today = PayrollBusinessClock.today
          election = context.employee.w4_election_on(today)
          locked = W4WithholdingLetterTimeline.new(context.employee).active_on(today).present?
          draft_access = !impersonated_session? && W4EmployeeSigning.signing_open?(@employee_link)
          render json: {
            can_sign: draft_access && MfaPolicy.enabled? && W4FormEdition.offered_on.any?,
            has_draft: draft_access && W4EmployeeSigning.has_draft?(@employee_link),
            paper_copies: ModuleSwitch.on?(context.company, EmployeeSignedFormUpload::SWITCH_KEY),
            election: election_summary(election),
            locked_by_tax_agency: locked,
            signatures: signature_history
          }
        end

        def pdf
          id = params[:id].to_s
          signature = own_signatures.find_by(id: id.to_i) if id.match?(/\A[1-9]\d{0,18}\z/) && id.to_i <= 2**63 - 1
          return head :not_found unless signature

          bytes = R2StorageService.new.download_with_limit(signature.pdf_storage_key, max_bytes: W4EvidenceCopy::MAX_PDF_BYTES)
          return copy_unavailable unless bytes && Digest::SHA256.hexdigest(bytes) == signature.pdf_sha256
          return head :not_found unless W4EmployeeSigning.history_open?(refreshed_document_access_context)

          AuditLog.record!(user: current_user, company_id: signature.company_id,
            action: "employee_w4#employee_copy", record_type: "EmployeeW4Signature", record_id: signature.id,
            event_category: "employee_portal", metadata: { employee_id: signature.employee_id, employee_account_link_id: signature.employee_account_link_id })
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["X-Content-Type-Options"] = "nosniff"
          send_data bytes, type: "application/pdf", filename: "w-4-#{signature.form_year}-#{signature.received_on}.pdf", disposition: "attachment"
        end

        def draft
          render json: signing.draft_state
        end

        def save_step
          input = request.request_parameters
          render json: signing.save_step!(step: input["step"], year: input["year"], draft_id: input["draft_id"],
            entries: input["w4_entries"], ssn: input["ssn"], payload_sha256: input["payload_sha256"])
        end

        def discard
          signing.discard!
          head :no_content
        end

        def confirm
          input = request.request_parameters
          render json: signing.confirm!(draft_id: input["draft_id"], payload_sha256: input["payload_sha256"])
        end

        def sign
          input = request.request_parameters
          submission = signing.sign!(draft_id: input["draft_id"], entries: input["w4_entries"],
            payload_sha256: input["payload_sha256"], ceremony_id: input["ceremony_version_id"], ceremony_digest: input["ceremony_digest"],
            typed_name: input["typed_name"], ip_address: request.remote_ip, user_agent: request.user_agent)
          timing = submission.w4_timing
          skip_default_audit_log!
          render json: signature_summary(submission.employee_w4_signature).merge(
            expected_pay_date: timing.default_target&.pay_date&.iso8601,
            apply_by_pay_date: timing.timing.apply_by&.pay_date&.iso8601,
            due_on: timing.due_on.iso8601
          ), status: :created
        end

        private

        def require_history_access!
          context = employee_access_context
          return head :not_found unless context && (!impersonated_session? || Current.view_as_grant)
          return module_switched_off unless ModuleSwitch.on?(context.company, W4EmployeeSigning::KEY)

          head :not_found unless W4EmployeeSigning.history_open?(context)
        end

        def require_active_signer!
          return head :not_found if impersonated_session? || !@employee_link&.active? || !current_user.portal_employee?
          return if W4EmployeeSigning.signing_open?(@employee_link)

          render json: { code: "w4_signing_unavailable" }, status: :not_found
        end

        def require_enforced_mfa!
          unless MfaPolicy.enabled?
            render json: { code: "w4_mfa_not_enforced", error: "Online W-4 signing requires two-step sign-in." }, status: :forbidden
          end
        end

        def own_signatures
          context = employee_access_context
          EmployeeW4Signature.where(company_id: context.company_id, employee_id: context.employee_id)
            .where(
              "(signing_mode = 'self_service' AND employee_account_link_id = :link_id AND user_id = :user_id) OR signing_mode = 'assisted_in_person'",
              link_id: context.id, user_id: context.user&.id
            )
        end

        def signature_history
          signatures = own_signatures.order(signed_at: :desc, id: :desc).to_a
          context = employee_access_context
          reviews = EmployeeChangeRequest.w4.where(company_id: context.company_id, employee_id: context.employee_id,
            employee_w4_signature_id: signatures.map(&:id)).index_by(&:employee_w4_signature_id)
          signatures.map do |signature|
            review = reviews[signature.id]
            status = REVIEW_STATUSES.fetch(review&.status, "pending")
            signature_summary(signature).merge(status: status, rejection_reason: (rejection_reason(review) if status == "invalid"))
          end
        end

        def rejection_reason(review)
          notes = JSON.parse(review.review_notes.presence || "{}")
          reason = notes["reason"] if notes.is_a?(Hash)
          W4ReviewDecision::INVALID_REASONS.fetch(reason, W4ReviewDecision::INVALID_REASONS.fetch("other"))
        rescue JSON::ParserError
          W4ReviewDecision::INVALID_REASONS.fetch("other")
        end

        def signature_summary(signature)
          { id: signature.id.to_s, year: signature.form_year, received_on: signature.received_on.iso8601 }
        end

        def election_summary(election)
          return unless election

          election.attributes.slice(*W4EmployeeEntries::ADJUSTABLE, "withholding_exempt", "nonresident_alien")
            .merge(effective_on: election.effective_on.iso8601, default_withholding: election.source == "default_withholding")
        end

        def signing
          W4EmployeeSigning.new(link: @employee_link, user: current_user, claims: @clerk_token_payload)
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def w4_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end

        def second_factor_required
          render_reverification_required(level: "second_factor")
        end

        def fingerprint_unavailable
          render json: { code: "w4_fingerprint_unavailable", error: "Social Security number verification is unavailable. Try again later." },
            status: :service_unavailable
        end

        def copy_unavailable
          render json: { code: "w4_copy_unavailable", error: "The W-4 PDF is unavailable. Try again later." }, status: :service_unavailable
        end
      end
    end
  end
end
