# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class W9Controller < BaseController
        include RecentVerification

        before_action :require_contractor_w9_access!
        before_action :require_active_link!, only: %i[preview sign check_tin]
        before_action :require_direct_signer!, only: %i[preview sign check_tin]
        before_action :require_recent_verification!, only: %i[preview sign]

        rescue_from W9PayloadBuilder::Invalid, W9SigningService::Error do |error|
          # The final check refuses the number with the same plain reason as
          # its own step (W9TinCheck reads the rules W9PayloadBuilder used).
          problem = tin_problem if error.is_a?(W9PayloadBuilder::Invalid) && W9TinCheck::FIELDS.include?(error.field)
          message = problem&.message || error.message
          render json: { error: message, code: problem&.code || error.try(:code), details: { error.field => [ message ] } }.compact,
            status: :unprocessable_entity
        end

        rescue_from ModuleSwitch::Off do
          render json: { code: "module_switched_off" }, status: :not_found
        end

        rescue_from W9SigningService::MissingPortalAccess do
          head :not_found
        end

        rescue_from W9SigningService::PortalVerificationExpired do
          render_reverification_required(level: MfaPolicy.step_up_level(user: current_user))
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
          ceremony = W9CeremonyVersion.ensure_draft!
          edition = W9FormEdition.fetch(ceremony.form_revision)
          # A quarantined W-9 was signed by someone else (onboarding spec v5
          # §8.4): never shown to the contractor, not even its masked TIN.
          submissions = EmployeeW9Submission
            .where(company_id: current_company_id, employee_id: current_employee.id)
            .where.not(id: EmployeeW9ReviewRequest.quarantined.where(company_id: current_company_id)
              .select(:employee_w9_submission_id))
            .includes(:review_request)
            .recent_first
            .limit(10)

          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: {
            data: {
              company_name: current_company.name,
              # Starts line 1 of the form with the name on their record; they can change it.
              name_on_record: current_employee.legal_name.presence,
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

        # The tax number step (piece 3b): the rules W9PayloadBuilder applies to
        # the number, checked before the last step, with a plain reason. Writes
        # nothing; the answer names the rule that failed, never the number.
        # Preview and sign check the number again.
        def check_tin
          response.headers["Cache-Control"] = "no-store"
          # Refused for the same people preview and sign refuse (W9SigningService#with_signing_context).
          raise W9SigningService::MissingPortalAccess, "Contractor not found." if current_employee.status == "terminated" || current_employee.w9_intake_closed?
          unless W9CeremonyVersion.usable_now_for?(current_company)
            raise W9SigningService::GateBlocked.new("Electronic Form W-9 signing isn't available. Paper Form W-9 still works.",
              code: "w9_ceremony_not_approved")
          end

          problem = tin_problem
          if problem
            field = problem.code.start_with?("w9_tin_type", "w9_classification") ? :tin_type : :tin
            return render json: { error: problem.message, code: problem.code, details: { field => [ problem.message ] } },
              status: :unprocessable_entity
          end

          render json: { data: { ok: true } }
        end

        def preview
          render json: { data: signing_service.preview! }
        end

        def sign
          result = signing_service.call!
          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: {
            data: {
              submission_id: result.submission.id,
              received_on: result.submission.received_on.iso8601,
              tin_type: result.submission.tin_type,
              masked_tin: result.submission.masked_tin,
              backup_withholding_item2_struck: result.submission.backup_withholding_item2_struck?,
              applied_for: result.submission.applied_for?,
              status: result.review_request.status,
              receipt_emailed: result.receipt_emailed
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

        def signing_service
          W9SigningService.new(
            company: current_company, employee: current_employee, employee_account_link: @employee_link,
            actor: current_user, entries: w9_entry_params, payload_sha256: params[:payload_sha256],
            preview_token: params[:preview_token], typed_name: params[:typed_name], signer_title: params[:signer_title],
            ceremony_version_id: action_name == "sign" ? params[:ceremony_version_id] : nil,
            portal_claims: @clerk_token_payload, origin: request_origin, auth_method: "portal_step_up",
            ip_address: request.remote_ip, user_agent: request.user_agent
          )
        end

        # A number check is not a record of anything: it writes no audit row.
        # Preview and sign are audited as before.
        def audit_worthy_request?
          action_name == "check_tin" ? false : super
        end

        def tin_problem
          entries = w9_entry_params
          W9TinCheck.problem(tin_type: entries[:tin_type], tin: entries[:tin],
            classification: entries[:line3a_tax_classification], demo: current_company.demo?)
        end

        def require_direct_signer!
          return unless impersonated_session?

          render json: { error: "Only #{current_employee.display_name} can sign Form W-9." }, status: :forbidden
        end

        def require_contractor_w9_access!
          company = current_company
          employee = current_employee
          unless company && employee&.contractor? && CompanyFeatures.for(company).employee_portal_feature?(:tax_forms)
            return head :not_found
          end

          raise ModuleSwitch::Off unless ModuleSwitch.on?(company, W9Digital::KEY)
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
