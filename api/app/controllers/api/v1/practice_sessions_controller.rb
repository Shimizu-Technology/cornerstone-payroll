# frozen_string_literal: true

module Api
  module V1
    # Starts, shows and stops a "Practice as" session (PracticeSession). A
    # super admin starts one under their own sign-in, which must have passed its
    # second step, and only at a demo company. Show and stop answer the
    # practice tab, which has only its pass.
    class PracticeSessionsController < ApplicationController
      skip_before_action :track_authenticated_user_activity
      before_action :no_store
      before_action :require_demo_company!, only: %i[targets create]
      before_action :require_practice_pass!, only: %i[show destroy]

      EMPLOYEE_SITE_NOT_LIVE = "This company's web address isn't live yet, so you can't open the employee app there."
      PERSON_UNAVAILABLE = "You can't practice as this person. Choose someone else."
      COMPANY_REQUIRED = "Practice as works only at a practice company."

      def targets
        people = PracticePeople.new(company: @demo_company, staff: current_user, search: params[:q])
        render json: people.as_json.merge(company: { id: @demo_company.id, name: @demo_company.name })
      end

      def create
        who = target_attributes
        return person_unavailable unless who
        if who.key?(:target_employee_id) &&
            !TenantScope.as_system(reason: "Check a demo company's web address") { PracticePeople.employee_site_ready?(@demo_company) }
          return render json: { error: EMPLOYEE_SITE_NOT_LIVE }, status: :unprocessable_content
        end

        pass = PracticeSession.generate_pass
        now = ApplicationRecord.database_now
        session = PracticeSession.new(**who, staff_user: current_user, company: @demo_company, created_at: now,
          expires_at: now + PracticeSession::LIFETIME, token_digest: PracticeSession.digest(pass))
        target = session.target
        return person_unavailable unless target

        TenantScope.with_company(@demo_company.id) do
          PracticeSession.transaction do
            session.save!
            record!(session, PracticeSession::STARTED_ACTION, target.name)
          end
        end
        render json: payload(session, target.name).merge(pass: pass,
          employee_url: (session.employee_origin if session.employee_app?)), status: :created
      end

      def show
        render json: payload(@practice_admission.session, @practice_admission.target.name)
      end

      def destroy
        session = @practice_admission.session
        TenantScope.with_company(session.company_id) do
          session.with_lock do
            if session.ended_at.nil?
              session.update!(ended_at: ApplicationRecord.database_now)
              record!(session, PracticeSession::ENDED_ACTION, nil)
            end
          end
        end
        head :no_content
      end

      private

      def no_store
        response.headers["Cache-Control"] = "private, no-store"
      end

      # The caller's own sign-in: a pass never gets this far (PracticePassSignIn).
      def require_demo_company!
        return head :forbidden unless own_verified_sign_in? && PracticeSession.ready? && PracticeSession.permitted_staff?(current_user)

        id = request.headers["X-Company-Id"].to_s
        @demo_company = PracticeSession.demo_company(id.to_i) if id.match?(/\A[1-9]\d{0,17}\z/)
        return if @demo_company

        render json: { error: COMPANY_REQUIRED, code: "practice_company_required" }, status: :forbidden
      end

      # A second factor is needed whatever REQUIRE_MFA says, but not a fresh one.
      def own_verified_sign_in?
        @clerk_token_payload.is_a?(Hash) && !@clerk_token_payload.key?("act") && !view_as_requested? &&
          MfaPolicy.verified_for?(current_user, @clerk_token_payload)
      end

      def require_practice_pass!
        practice_pass_refused unless @practice_admission
      end

      def target_attributes
        id = params[:target_id].to_s
        return unless id.match?(/\A[1-9]\d{0,17}\z/)

        case params[:target_type]
        when "client" then { target_user_id: id.to_i }
        when "employee" then { target_employee_id: id.to_i }
        end
      end

      def person_unavailable
        render json: { error: PERSON_UNAVAILABLE }, status: :unprocessable_content
      end

      def record!(session, action, name)
        AuditLog.record!(user: current_user, company_id: session.company_id, action: action, record_type: "practice_sessions",
          record_id: session.id, subject_name: name, event_category: "security",
          metadata: { target_type: session.employee_app? ? "employee" : "client" })
      end

      def payload(session, name)
        {
          name: name, company_id: session.company_id, company_name: session.company.name,
          expires_at: session.expires_at.iso8601,
          # Where Stop practicing returns from the employee app.
          staff_url: (WorkspaceDestinations.staff_origin if session.employee_app?)
        }
      end

      def allow_client_subdomain_token?
        %w[show destroy].include?(action_name)
      end
    end
  end
end
