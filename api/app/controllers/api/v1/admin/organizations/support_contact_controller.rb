# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # The phone number and email the firm's clients see (FirmSupportContact).
        # Firm-scoped: the firm's own owner or organization admin reads and
        # changes it for their own firm only. OrganizationsController stays
        # for platform admins. View As is refused outright.
        class SupportContactController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/organizations/:organization_id/support_contact
          def show
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            render json: FirmSupportContact.status_for(organization)
          end

          # PATCH /api/v1/admin/organizations/:organization_id/support_contact
          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            unless params.key?(:support_phone) && params.key?(:support_email)
              return render json: { error: "Send both the phone number and the email (empty to leave one out)." }, status: :unprocessable_content
            end
            expected = params[:expected]
            unless expected.respond_to?(:key?) && FirmSupportContact::FIELDS.all? { |field| expected.key?(field) }
              return render json: { error: "Send the phone number and email the form opened with, so a change someone else just made isn't lost." }, status: :unprocessable_content
            end

            updated = FirmSupportContact.update!(
              organization,
              actor: current_user,
              support_phone: params[:support_phone],
              support_email: params[:support_email],
              expected: FirmSupportContact::FIELDS.index_with { |field| expected[field] }
            )
            render json: FirmSupportContact.status_for(updated)
          rescue FirmSupportContact::Conflict => error
            render json: { error: error.message, code: "support_contact_changed", current: error.current }, status: :conflict
          rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
            render json: { error: "Someone else is saving the phone number and email right now. Try again in a moment.", code: "support_contact_busy" },
              status: :conflict
          rescue FirmSupportContact::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue FirmSupportContact::Invalid => error
            render json: { error: error.message }, status: :unprocessable_content
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: error.record.errors.full_messages.to_sentence, details: error.record.errors.to_hash }, status: :unprocessable_content
          end

          private

          def rls_system_reason
            "Manage the firm's client support contact"
          end

          # View As and Clerk "Sign in as" (an `act` claim) alike, for reading
          # and writing, like the organization module switches.
          def forbid_view_as!
            if Current.view_as_grant
              render json: {
                error: "The phone number and email clients see can't be opened while viewing as another user.",
                code: "view_as_forbidden"
              }, status: :forbidden
            elsif Current.impersonated_session?
              render json: { error: FirmSupportContact::IMPERSONATION_REFUSAL, code: "impersonation_forbidden" }, status: :forbidden
            end
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end

          # Own firm only, whatever the role: a platform admin manages other
          # firms through OrganizationsController, not here.
          def target_organization
            raw_id = params[:organization_id].to_s
            unless raw_id.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            header = request.headers["X-Organization-Id"].presence
            if raw_id.to_i != current_user.organization_id || (header && header.to_s != raw_id)
              render json: { error: "Only this firm's owner or an organization admin can see and change this." }, status: :forbidden
              return
            end

            organization = Organization.find_by(id: raw_id.to_i)
            unless organization && FirmSupportContact.allowed?(current_user, organization)
              render json: { error: "Only this firm's owner or an organization admin can see and change this." }, status: :forbidden
              return
            end

            organization
          end
        end
      end
    end
  end
end
