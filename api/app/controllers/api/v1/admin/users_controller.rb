# frozen_string_literal: true

module Api
  module V1
    module Admin
      class UsersController < BaseController
        include Auditable
        include InvitationDeliveryOutcome
        include RecentVerification
        include StaffSeatLimitHandling
        include SupportSessionRefusal
        include TaxStaffInviteWorkflow
        # "Can send files and approve" and "Can only look" on the invite form.
        CLIENT_INVITE_ACCESS = { "manager" => "manager", "viewer" => "viewer" }.freeze
        EMAIL_UNAVAILABLE_MESSAGE = "This email can't be invited right now. Try another email or contact support."
        EMAIL_NOT_TEXT_MESSAGE = "Enter an email address like name@example.com."
        # The unique index on users.email. It compares exact text, so the
        # case-insensitive check in create_invited_user runs before it.
        USERS_EMAIL_INDEX = "index_users_on_email"

        # An invite's address already has a login, found by the check in
        # create_invited_user (before any write, or again under the firm lock).
        class EmailTaken < StandardError
          attr_reader :email

          def initialize(email)
            @email = email
            super("email taken")
          end
        end

        # What create and create_client_invite answer the same way.
        INVITE_ERRORS = [
          EmailTaken, ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid,
          PlatformEntitlements::StaffSeatEnforcer::LimitReached
        ].freeze

        audit_actions :activate, :deactivate, :resend_invitation, :destroy
        before_action :require_admin!
        # Sign in as only looks here: no invite, new login, or change to a
        # login's sign-in or access goes out under the person being helped.
        # (Two-step resets, sign out everywhere and phone lookups refuse it on
        # their own, below.)
        before_action :refuse_support_session!, only: %i[
          create create_client_invite update destroy activate deactivate resend_invitation
          lookup_clerk_id bind_clerk_id move_practice_copy
        ]
        before_action :set_user, only: [ :show, :update, :destroy, :activate, :deactivate, :resend_invitation, :move_practice_copy, :lookup_clerk_id, :bind_clerk_id, :two_step_setup, :reset_two_step, :sign_out_everywhere ]
        before_action :require_recovery_environment!, only: [ :lookup_clerk_id, :bind_clerk_id ]

        # GET /api/v1/admin/users
        # Organization admins see users in their firm; super admins can see all firms.
        def index
          users = manageable_users.includes(:organization, :invited_by, :tax_staff_access_grants, practice_company: :organization, company_assignments: :company, company: :organization).order(:name)
          if params[:search].present?
            query = "%#{params[:search]}%"
            users = users.where("name ILIKE ? OR email ILIKE ?", query, query)
          end

          render json: { data: users.map { |user| user_json(user) } }
        end

        # GET /api/v1/admin/users/:id
        def show
          render json: { data: user_json(@user) }
        end

        # POST /api/v1/admin/users
        def create
          permitted = create_params
          requested_role = requested_user_role.presence
          unless role_manageable?(requested_role)
            return render json: { error: "Cannot assign that role" }, status: :forbidden
          end
          return render_email_not_text if email_sent_as_list_or_object?(:user)

          company_ids_provided = permitted.key?(:company_ids)
          company_ids = permitted.delete(:company_ids)
          tax_role = permitted.delete(:tax_role).presence || params[:tax_role].presence
          tax_user_id = permitted.delete(:tax_user_id).presence || params[:tax_user_id].presence
          tax_grant_metadata = permitted.delete(:tax_grant_metadata)

          if requested_role == "tax_only"
            return create_tax_only_user(
              permitted: permitted,
              company_ids: company_ids,
              tax_role: tax_role,
              tax_user_id: tax_user_id,
              tax_grant_metadata: tax_grant_metadata
            )
          end
          # An invite that leaves out company_ids creates an explicit assignment
          # to the inviter's company when it is a live, active client company;
          # client logins never fall back to their home company without an
          # active assignment. The web form always sends an explicit selection.
          # A time supervisor (#874) works only in the companies it is given;
          # it never falls back to the inviter's company.
          if %w[website_editor time_supervisor].include?(requested_role) && normalize_company_ids(company_ids).empty?
            return render json: {
              error: "Choose at least one company for this login.",
              code: "#{requested_role}_company_required"
            }, status: :unprocessable_entity
          end
          if requested_role == "client" && normalize_company_ids(company_ids).empty?
            if !company_ids_provided && home_company_fallback_client?
              company_ids = [ current_user.company_id ]
              company_ids_provided = true
            else
              return render json: {
                error: "Choose at least one client for a client portal user.",
                code: "client_required"
              }, status: :unprocessable_entity
            end
          end

          create_invited_user(permitted: permitted, requested_role: requested_role,
            company_ids: company_ids, company_ids_provided: company_ids_provided)
        rescue TaxStaffAccess::GrantService::Error => e
          render_tax_staff_grant_error(e)
        rescue *INVITE_ERRORS => e
          render_invite_error(e)
        end

        # POST /api/v1/admin/client_invites
        # "Invite someone" on a client's overview page. The caller names only
        # the person and how much they may do; the server makes it a client
        # login for the one client selected for this request (X-Company-Id,
        # already checked by the base controller), through the same path,
        # checks, seat rules and audit as create.
        def create_client_invite
          unless role_manageable?("client")
            return render json: { error: "Cannot assign that role" }, status: :forbidden
          end

          company = client_invite_company
          unless company
            return render json: {
              error: "Open the client you're inviting this person to, then try again.",
              code: "client_invite_company_mismatch"
            }, status: :forbidden
          end

          invite = params.require(:invite).permit(:name, :email, :access)
          name = invite[:name].to_s.squish
          # A number or true sent as the email is refused as an address, never a 500.
          email = EmailInput.clean(invite[:email].to_s)
          access = CLIENT_INVITE_ACCESS[invite[:access].to_s]
          field_errors = {}
          field_errors[:name] = "Enter their name." if name.blank?
          if email_sent_as_list_or_object?(:invite)
            field_errors[:email] = EMAIL_NOT_TEXT_MESSAGE
          elsif email.blank?
            field_errors[:email] = "Enter their email address."
          elsif !email.match?(URI::MailTo::EMAIL_REGEXP)
            field_errors[:email] = EMAIL_NOT_TEXT_MESSAGE
          end
          field_errors[:access] = "Choose what they can do." unless access
          if field_errors.any?
            return render json: { error: field_errors.values.first, code: "invalid_invite", field_errors: field_errors },
              status: :unprocessable_entity
          end
          create_invited_user(
            permitted: ActionController::Parameters.new(name: name, email: email, client_access_level: access).permit!,
            requested_role: "client",
            company_ids: [ company.id ],
            company_ids_provided: true,
            audit_metadata: { source: "client_overview_invite" }
          )
        rescue *INVITE_ERRORS => e
          render_invite_error(e)
        end

        # PATCH /api/v1/admin/users/:id
        def update
          return if reject_platform_owner_mutation!
          return render_email_not_text if email_sent_as_list_or_object?(:user)

          permitted = user_params
          role_provided = params.dig(:user, :role).present?
          requested_role = role_provided ? requested_user_role : @user.role
          role_changing = requested_role != @user.role

          company_ids_provided = permitted.key?(:company_ids)
          company_ids = permitted.delete(:company_ids)
          tax_grant_params = permitted.delete(:tax_staff_access_grant)
          if tax_grant_params.nil? && params[:tax_staff_access_grant].is_a?(ActionController::Parameters)
            tax_grant_params = params.require(:tax_staff_access_grant).permit(:tax_role, :tax_user_id, :expected_updated_at)
          end
          tax_grant_update_requested = tax_grant_params.present?

          if tax_grant_update_requested && Current.view_as_grant
            return render json: {
              error: "Tax staff access grants cannot be managed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end
          # Only organization or platform admins may change a Tax grant (#970),
          # refused here before anything is locked or written. The grant service
          # checks the role again under the locks and also requires the actor's
          # fresh second factor.
          if tax_grant_update_requested && !StaffRolePolicy.allowed?(current_user, :manage_tax_staff_access)
            return render json: { error: StaffRolePolicy.error_message(:manage_tax_staff_access), code: "tax_staff_access_forbidden" },
              status: :forbidden
          end

          if @user.id == current_user_id && role_changing
            return render json: { error: "Cannot change your own role" }, status: :unprocessable_entity
          end

          if @user.organization_admin? && role_provided && !organization_admin_role?(requested_role)
            if active_peer_admins(@user).none?
              return render json: { error: "Cannot demote the last active admin" }, status: :unprocessable_entity
            end
          end

          lockable_company_ids = company_ids_provided ? (normalize_company_ids(company_ids) & assignable_company_ids) : []
          # Updating uniquely indexed users.email acquires FOR UPDATE in PostgreSQL,
          # so pre-lock target and actor in ascending id order with FOR UPDATE on
          # email edits to prevent reciprocal-admin deadlocks with AuditLog.record!.
          user_lock_mode = permitted.key?(:email) ? "FOR UPDATE" : "FOR NO KEY UPDATE"
          seat_check_possible = role_provided || permitted.key?(:active)
          org_lock_mode = seat_check_possible ? "FOR NO KEY UPDATE" : "FOR KEY SHARE"
          seat_result = nil
          UserCompanyAccessLocks.with_locks(
            user: @user,
            actor: current_user,
            user_ids: [ current_user.id, @user.id ],
            company_ids: lockable_company_ids,
            user_lock: user_lock_mode,
            organization_lock: org_lock_mode
          ) do |locked_user, _locked_companies|
            @user = locked_user
            before_values = user_audit_snapshot(@user)
            was_active = @user.active?
            was_role = @user.role
            # Role and address rules are decided on the locked, freshly read
            # row, so a decision made on a stale copy can't overwrite a
            # concurrent promotion. Lock active Tax grants in canonical order
            # (Organization -> Company -> User -> TaxStaffAccessGrant).
            requested_role = role_provided ? requested_user_role : @user.role
            role_changing = requested_role != @user.role
            if role_changing && !role_manageable?(requested_role, from: @user.role)
              return render json: { error: "Cannot assign that role" }, status: :forbidden
            end
            if role_changing && (requested_role == "website_editor" || @user.website_editor?)
              return render json: { error: "Create a separate Website editor login.", code: "website_editor_role_fixed" }, status: :unprocessable_entity
            end
            # A supervisor login's Clerk identity stays a supervisor (#874).
            if role_changing && (requested_role == "time_supervisor" || @user.time_supervisor?)
              return render json: {
                error: "A time supervisor login keeps its role. Create a separate login instead.",
                code: "time_supervisor_role_fixed"
              }, status: :unprocessable_entity
            end
            active_tax_grant = TaxStaffAccessGrant
              .active
              .where(organization_id: @user.organization_id, user_id: @user.id)
              .order(:id)
              .lock
              .first
            if requested_role == "tax_only" && company_ids_provided && normalize_company_ids(company_ids).any?
              return render json: {
                error: "Tax-only users cannot be assigned to Payroll companies.",
                code: "tax_only_cannot_have_company_assignments"
              }, status: :unprocessable_entity
            end
            if role_changing && TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES.include?(requested_role) &&
                active_tax_grant.present?
              record_user_audit!(
                "role_change_refused",
                @user,
                before_values: { "role" => @user.role },
                after_values: { "role" => @user.role },
                extra_metadata: {
                  requested_role: requested_role,
                  reason: "active_tax_staff_grant_exists",
                  tax_staff_access_grant_id: active_tax_grant.id
                }
              )
              return render json: {
                error: "Revoke this user's active Tax staff access grant before changing their role to #{requested_role}.",
                code: "active_tax_staff_grant_exists"
              }, status: :unprocessable_entity
            end
            if role_changing && requested_role == "tax_only" && active_tax_grant.blank?
              return render json: {
                error: "Grant this user active Tax staff access before changing their role to tax_only.",
                code: "tax_grant_required"
              }, status: :unprocessable_entity
            end
            if tax_grant_update_requested && active_tax_grant.blank?
              return render json: {
                error: "User does not have an active Tax staff access grant to update.",
                code: "tax_grant_required"
              }, status: :unprocessable_entity
            end
            if permitted.key?(:email) && permitted[:email] != @user.email &&
                !StaffRolePolicy.privileged_role_write_allowed?(current_user, @user.role, requested_role)
              return render json: { error: PayrollInvitation::PRIVILEGED_INVITATION_MESSAGE, code: "privileged_role" }, status: :forbidden
            end

            # A client access change names the level the editor saw, so a stale
            # form can't silently undo someone else's change.
            expected_access = params.dig(:user, :expected_client_access_level)
            if permitted.key?(:client_access_level) && expected_access.present? && expected_access != @user.client_access_level
              return render json: { error: "This user's client access changed since you opened it. Refresh and try again.",
                code: "client_access_changed" }, status: :conflict
            end

            if @user.awaiting_clerk_binding? && @user.clerk_invitation_id.present? &&
              permitted.key?(:email) && permitted[:email] != @user.email
              @user.errors.add(:email, "cannot be changed while a Clerk invitation is on file")
              raise ActiveRecord::RecordInvalid, @user
            end

            # A standalone tax_only login (#970) has no Payroll company, so
            # moving it to a Payroll role names a home company the actor can
            # reach in the same organization.
            if role_changing && @user.company_id.nil? && requested_role != "tax_only"
              home_company_id = params.dig(:user, :company_id).to_s
              home_company = Company.find_by(id: home_company_id.to_i) if home_company_id.match?(/\A[1-9]\d{0,18}\z/)
              unless home_company && home_company.organization_id == @user.organization_id &&
                  assignable_company_ids.include?(home_company.id)
                return render json: {
                  error: "Choose a home Payroll company in this organization before giving this Tax-only login a Payroll role.",
                  code: "home_company_required"
                }, status: :unprocessable_entity
              end
              @user.company = home_company
            end

            was_active_client = @user.client? && @user.active?
            had_effective_grant = was_active_client && @user.has_effective_client_grant?

            @user.assign_attributes(permitted)
            if role_changing
              @user.role = requested_role
              # Standalone tax_only logins hold no Payroll home company (#970 / p2.12).
              @user.company = nil if requested_role == "tax_only"
            end
            # Validate immutable identity/role rules (such as fixed demo logins)
            # before syncing assignments so callers receive the real identity
            # validation message rather than a secondary client_required error.
            unless @user.practice_company_id? && company_ids_provided
              raise ActiveRecord::RecordInvalid, @user unless @user.valid?
            end
            if seat_check_possible && @user.organization.present?
              seat_result = PlatformEntitlements::StaffSeatEnforcer.new(
                organization: @user.organization,
                actor: current_user,
                override_seat_limit: seat_limit_override_requested?,
                override_reason: seat_limit_override_reason
              ).check!(
                was_active: was_active,
                was_role: was_role,
                will_be_active: @user.active?,
                will_be_role: @user.role
              )
            end
            sync_company_assignments!(
              @user,
              company_ids: company_ids,
              role: @user.role,
              company_ids_provided: company_ids_provided,
              require_effective_grant: !was_active_client || had_effective_grant
            )
            @user.save!
            authorize_demo_organization_access!(@user) if permitted.key?(:email)
            @user.association(:company_assignments).reset
            if tax_grant_update_requested
              TaxStaffAccess::GrantService.new(actor: current_user, session_claims: @clerk_token_payload).apply_locked_grant_update!(
                grant: active_tax_grant,
                target_user: @user,
                tax_role: tax_grant_params.key?(:tax_role) ? tax_grant_params[:tax_role] : :unset,
                tax_user_id: tax_grant_params.key?(:tax_user_id) ? tax_grant_params[:tax_user_id].presence : :unset,
                expected_updated_at: tax_grant_params.key?(:expected_updated_at) ? tax_grant_params[:expected_updated_at] : :unset
              )
            end
            if @user.tax_only? && active_tax_grant.present? && active_tax_grant.reload.tax_user_id.blank?
              raise TaxStaffAccess::GrantService::Error.new(
                "Tax User ID is required when assigning a Tax-only staff role.",
                code: "tax_user_id_required",
                status: :unprocessable_content
              )
            end
            extra_metadata = {}
            if role_changing && active_tax_grant.present?
              extra_metadata[:tax_staff_access_grant_id] = active_tax_grant.id
              extra_metadata[:preserved_tax_role] = active_tax_grant.tax_role
            end
            record_user_audit!(
              "updated",
              @user,
              before_values: before_values,
              after_values: user_audit_snapshot(@user),
              extra_metadata: extra_metadata
            )
            seat_result&.record_override_audit!(target_user: @user, action_source: "users#update")
          end

          @user = User.includes(:organization, :invited_by, :tax_staff_access_grants, company_assignments: :company).find(@user.id)
          payload = { data: user_json(@user) }
          payload[:warnings] = seat_result.warnings if seat_result&.warnings&.any?
          render json: payload
        rescue PlatformEntitlements::StaffSeatEnforcer::LimitReached => e
          render_staff_seat_limit_reached(e)
        rescue TaxStaffAccess::GrantService::Error => e
          render_tax_staff_grant_error(e)
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/users/:id/activate
        def activate
          return if reject_closed_practice_copy!

          refused = false
          seat_result = nil
          UserCompanyAccessLocks.with_locks(
            user: @user,
            actor: current_user,
            user_ids: [ current_user.id, @user.id ],
            user_lock: "FOR NO KEY UPDATE",
            organization_lock: "FOR NO KEY UPDATE"
          ) do |locked_user, _locked_companies|
            @user = locked_user
            before_values = user_audit_snapshot(@user)
            restore_practice_grant!(@user)
            if @user.client? && !@user.has_effective_client_grant?
              refused = true
              next
            end

            if @user.organization.present?
              seat_result = PlatformEntitlements::StaffSeatEnforcer.new(
                organization: @user.organization,
                actor: current_user,
                override_seat_limit: seat_limit_override_requested?,
                override_reason: seat_limit_override_reason
              ).check!(
                was_active: @user.active?,
                was_role: @user.role,
                will_be_active: true,
                will_be_role: @user.role
              )
            end

            @user.update!(active: true)
            record_user_audit!("activated", @user, before_values: before_values, after_values: user_audit_snapshot(@user))
            seat_result&.record_override_audit!(target_user: @user, action_source: "users#activate")
          end

          if refused
            return render json: {
              error: "Choose at least one client for an active client portal user before activating the login.",
              code: "client_required"
            }, status: :unprocessable_entity
          end

          payload = { data: user_json(@user) }
          payload[:warnings] = seat_result.warnings if seat_result&.warnings&.any?
          render json: payload
        rescue PlatformEntitlements::StaffSeatEnforcer::LimitReached => e
          render_staff_seat_limit_reached(e)
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/users/:id/deactivate
        def deactivate
          return if reject_platform_owner_mutation!

          if @user.id == current_user_id
            return render json: { error: "Cannot deactivate your own account" }, status: :unprocessable_entity
          end

          if @user.organization_admin?
            if active_peer_admins(@user).none?
              return render json: { error: "Cannot deactivate the last active admin" }, status: :unprocessable_entity
            end
          end

          UserCompanyAccessLocks.with_locks(
            user: @user,
            actor: current_user,
            user_lock: "FOR NO KEY UPDATE"
          ) do |locked_user, _locked_companies|
            # Locked and re-read first, so a reactivation that committed in
            # between can't keep the login active: every field is written
            # from the current row. Recorded even when the login was already
            # closed (an employee login whose last link ended): an admin's
            # deactivation is never lifted by the employee's own rehire
            # reactivation (M4-2). Canonical Org -> Company -> User lock order.
            @user = locked_user
            before_values = user_audit_snapshot(@user)
            @user.update!(active: false, deactivated_at: ApplicationRecord.database_now, deactivation_reason: "deactivated")
            record_user_audit!("deactivated", @user, before_values: before_values, after_values: user_audit_snapshot(@user))
          end
          render json: { data: user_json(@user) }
        end

        # DELETE /api/v1/admin/users/:id
        def destroy
          return if reject_platform_owner_mutation!

          if @user.id == current_user_id
            return render json: { error: "Cannot delete your own account" }, status: :unprocessable_entity
          end

          if @user.organization_admin?
            if active_peer_admins(@user).none?
              return render json: { error: "Cannot delete the last active admin" }, status: :unprocessable_entity
            end
          end

          before_values = user_audit_snapshot(@user)
          if @user.clerk_invitation_id.present? && @user.invitation_pending?
            service = ClerkInvitationService.new
            service.revoke_invitation(@user.clerk_invitation_id) if service.configured?
          end

          ActiveRecord::Base.transaction do
            @user.destroy!
            record_user_audit!("deleted", @user, before_values: before_values, after_values: {})
          end
          head :no_content
        rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::InvalidForeignKey
          next_step = if @user.practice_company_id?
            "Choose Deactivate instead, or choose Move to use the login with a current practice copy."
          else
            "Choose Deactivate instead; their history stays attached to their name."
          end
          render json: {
            error: "#{user_display_name(@user)} can't be deleted because their name is on payroll submissions, " \
                   "uploaded files, review history or other records that have to be kept. #{next_step}",
            code: "user_has_retained_history",
            practice_login: @user.practice_company_id?
          }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/users/:id/resend_invitation
        def resend_invitation
          return if reject_closed_practice_copy!
          # PayrollInvitation#send_invite checks again on the row it reloads.
          unless StaffRolePolicy.privileged_role_write_allowed?(current_user, @user.role)
            return render json: { error: PayrollInvitation::PRIVILEGED_INVITATION_MESSAGE, code: "privileged_role" }, status: :forbidden
          end

          restore_practice_grant!(@user)

          unless @user.invitation_pending?
            return render json: { error: "User has already accepted their invitation" }, status: :unprocessable_entity
          end
          # A turned-off login can't sign in, so a new invite would only lead to a dead end.
          unless @user.active?
            return render json: { error: "This login is turned off. Turn it on before resending the invite." }, status: :unprocessable_entity
          end
          # An employee app sign-up binds only through its link (EmployeeLinks).
          if @user.portal_employee?
            return render json: { error: "Employee app sign-ups are resent from the employee's record" }, status: :unprocessable_entity
          end

          before_values = user_audit_snapshot(@user)
          authorize_demo_resend!(@user)
          clerk_result = create_clerk_invitation(@user, ignore_existing: true)
          if clerk_result[:success] && clerk_result[:url].present?
            @user.update!(invited_at: Time.current)
          end
          invitation_delivery = invitation_delivery_response(@user, clerk_result)

          @user.reload
          record_user_audit_after_external_effect(
            "invitation_resent",
            @user,
            before_values: before_values,
            after_values: user_audit_snapshot(@user),
            extra_metadata: invitation_delivery
          )

          render json: {
            data: user_json(@user),
            **invitation_delivery
          }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        def lookup_clerk_id
          account = PayrollInvitation.new.recovery_account(@user, params[:clerk_id], actor: current_user)
          render json: { data: account.slice(:id, :name, :verified_emails) }
        rescue PayrollInvitation::BindingRefused => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def bind_clerk_id
          PayrollInvitation.new.recover!(@user, params[:clerk_id], confirm_email: params[:confirm_email],
            actor: current_user, request: request)
          skip_default_audit_log!
          render json: { data: user_json(@user) }
        rescue PayrollInvitation::BindingRefused => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/users/:id/move_practice_copy
        # Re-points a practice-only login whose copy has closed to another open
        # practice copy. Its history in the old copy stays attributed to it.
        def move_practice_copy
          target = Company.find_by(id: params[:company_id])
          activate = ActiveModel::Type::Boolean.new.cast(params[:activate]) == true
          service = TestWorkspace::MovePracticeLogin.new(user: @user, target_company: target, actor: current_user, activate: activate)
          service.call
          skip_default_audit_log!

          @user.reload
          invitation_delivery = {}
          if @user.invitation_pending?
            invitation_delivery = refresh_practice_invitation!(@user, activate: activate)
          end

          @user = User.includes(:organization, :invited_by, :tax_staff_access_grants, practice_company: :organization, company_assignments: :company).find(@user.id)
          render json: {
            data: user_json(@user),
            moved_from: { id: service.source_company.id, name: service.source_company.name },
            **invitation_delivery
          }
        rescue TestWorkspace::MovePracticeLogin::Refused => e
          status = e.code == :forbidden ? :forbidden : :unprocessable_entity
          render json: { error: e.message, code: e.code.to_s }, status: status
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/users/lookup_phone_number
        # Staff-only check to find which login currently holds a phone number
        # in Clerk (so an admin can reset that login to free the number). Never
        # leaks users outside an org admin's manageable scope.
        def lookup_phone_number
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          if impersonated_session?
            return render json: { error: "Exit Sign in as before looking up a phone number.", code: "impersonated" },
              status: :forbidden
          end
          if StagingOutboundPolicy.staging?
            return render json: { error: "Look up phone numbers in the Clerk dashboard in staging.", code: "staging" },
              status: :forbidden
          end

          e164 = TwoStepSignInReset.normalize_phone_number(params[:phone_number])
          unless e164
            return render json: {
              error: "Enter a valid phone number (for example, 671-555-0108 or +16715550108).",
              code: "invalid_phone_number"
            }, status: :unprocessable_entity
          end

          clerk = ClerkInvitationService.new
          unless clerk.configured?
            return render json: { error: "Sign-in service is not configured.", code: "clerk_unavailable" },
              status: :service_unavailable
          end

          clerk_users = clerk.users_with_phone_number(e164)
          if clerk_users.nil?
            return render json: { error: "Couldn't reach the sign-in service. Try again in a few minutes.", code: "clerk_unavailable" },
              status: :service_unavailable
          end

          clerk_ids = clerk_users.filter_map { |entry| entry["id"] }
          payroll_by_clerk_id = manageable_users.where(clerk_id: clerk_ids).index_by(&:clerk_id)

          matches = clerk_users.map do |entry|
            phone = Array(entry["phone_numbers"]).find { |item| item.is_a?(Hash) && item["phone_number"] == e164 }
            reserved = phone.is_a?(Hash) && phone["reserved_for_second_factor"] == true
            user = payroll_by_clerk_id[entry["id"]]
            if user
              {
                in_payroll: true,
                outside_scope: false,
                id: user.id,
                name: user.name,
                email: user.email,
                role: user.role,
                active: user.active?,
                can_reset_two_step: two_step_resettable?(user),
                reserved_for_second_factor: reserved
              }
            elsif current_user.super_admin?
              primary_email = clerk_primary_email(entry)
              full_name = [ entry["first_name"], entry["last_name"] ].compact_blank.join(" ").presence
              {
                in_payroll: false,
                outside_scope: false,
                name: full_name,
                email: primary_email,
                reserved_for_second_factor: reserved
              }
            else
              { in_payroll: false, outside_scope: true }
            end
          end

          record_phone_lookup_audit!(e164, matches.size)
          render json: { data: { phone_number: e164, matches: matches } }
        end

        # GET /api/v1/admin/users/:id/two_step_setup
        # The person's live setup from Clerk, shown before a reset or sign-out
        # and by Check again (TwoStepSignInReset.current_setup).
        def two_step_setup
          skip_default_audit_log!
          return if reject_two_step_reset!

          render json: { data: TwoStepSignInReset.current_setup(@user, actor: current_user) }
        rescue TwoStepSignInReset::Refused => e
          render_two_step_reset_refusal(e, user_display_name(@user))
        end

        # POST /api/v1/admin/users/:id/reset_two_step
        # Removes the second factors, passkeys and backup codes the admin was
        # just shown (setup_token), after they checked who the person is
        # outside email or text, and by default signs them out everywhere. One
        # shot: a second reset is a new action against freshly read state.
        def reset_two_step
          skip_default_audit_log!
          return if reject_two_step_reset!

          identity_check = params[:identity_check_method].to_s
          unless params[:identity_verified] == true && TwoStepSignInReset::IDENTITY_CHECK_METHODS.key?(identity_check)
            return render json: {
              error: "Confirm you checked who they are by phone or in person before resetting two-step sign-in.",
              code: "identity_check_required", nothing_changed: true
            }, status: :unprocessable_entity
          end

          # A phone-only employee's text code is their second step: resetting
          # it would leave the password alone guarding the account until
          # someone enrolls a new one. They are recovered in person with
          # Replace phone login instead (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §5).
          if @user.phone_sign_in?
            return render json: {
              error: "This person signs in with their phone. Check who they are in person, then use Replace phone login on their Employee app panel.",
              code: "phone_login_use_replace", nothing_changed: true
            }, status: :unprocessable_entity
          end

          run_two_step_action(action: :reset, identity_check_method: identity_check, sign_out: params[:sign_out] != false,
            setup_token: params[:setup_token].is_a?(String) ? params[:setup_token] : nil)
        end

        # POST /api/v1/admin/users/:id/sign_out_everywhere
        # Ends every active and pending session the person has. Always safe to
        # run again.
        def sign_out_everywhere
          skip_default_audit_log!
          return if reject_two_step_reset!

          run_two_step_action(action: :sign_out)
        end

        private

        def run_two_step_action(**options)
          name = user_display_name(@user)
          operation_id = params[:operation_id].to_s
          unless TwoStepSignInReset::OPERATION_ID_PATTERN.match?(operation_id)
            return render json: { error: "Reload the page and try again.", code: "operation_id_required", nothing_changed: true },
              status: :unprocessable_entity
          end
          return render_two_step_reset_step_up unless own_second_factor_fresh?
          return if reject_ended_admin_session!

          result = TwoStepSignInReset.new(actor: current_user, user: @user, operation_id: operation_id,
            actor_session_id: @clerk_token_payload["sid"], **options).call
          if result.completed?
            render json: { data: result.as_json }
          else
            render json: { error: "Some steps didn't finish for #{name}. Check what's listed below.",
              code: "two_step_reset_incomplete", data: result.as_json }, status: :bad_gateway
          end
        rescue TwoStepSignInReset::Refused => e
          render_two_step_reset_refusal(e, name)
        rescue TwoStepSignInReset::IntentNotRecorded
          render json: {
            error: "Payroll couldn't record this, so nothing was changed. Try again in a few minutes.",
            code: "two_step_reset_not_recorded", nothing_changed: true
          }, status: :service_unavailable
        rescue TwoStepSignInReset::MayHavePartlyRun
          render json: {
            error: "This may have partly run for #{name}, but Payroll couldn't record what happened. " \
                   "Choose Check again to see their setup now.",
            code: "two_step_reset_unrecorded", operation_id: operation_id
          }, status: :internal_server_error
        end


        # Who may reset whom, beyond the role (StaffRolePolicy) and the
        # manageable_users scope (organization admins never see super admins).
        def reject_two_step_reset!
          error, code = if @user.id == current_user_id
            [ "You can't reset your own two-step sign-in. Ask another admin, or use the Clerk dashboard.", "self_reset" ]
          elsif @user.super_admin? && !current_user.super_admin?
            [ "Only a super admin can reset a super admin's two-step sign-in.", "forbidden" ]
          elsif impersonated_session?
            [ "Exit Sign in as before resetting two-step sign-in.", "impersonated" ]
          elsif StagingOutboundPolicy.staging?
            [ "Reset two-step sign-in in the Clerk dashboard in staging.", "staging" ]
          end
          return false unless error

          render json: { error: error, code: code, nothing_changed: true }, status: :forbidden
          true
        end

        def two_step_resettable?(user)
          !impersonated_session? && !StagingOutboundPolicy.staging? && TwoStepSignInReset.resettable_by?(current_user, user)
        end

        # A revoked or signed-out session keeps a valid token until it
        # expires, so Clerk itself must say the token's session is still live
        # and this admin's. Fails closed when Clerk can't be asked.
        def reject_ended_admin_session!
          payload = @clerk_token_payload.is_a?(Hash) ? @clerk_token_payload : {}
          live = ClerkInvitationService.new.session_active_for?(payload["sid"], payload["sub"])
          return false if live == true && payload["sub"] == current_user.clerk_id

          if live.nil?
            render json: {
              error: "Payroll couldn't confirm your own sign-in with the sign-in service, so nothing was changed. Try again in a few minutes.",
              code: "admin_session_unverified", nothing_changed: true
            }, status: :service_unavailable
          else
            render json: { error: "Your sign-in has ended. Sign in again, then reset it. Nothing was changed.",
              code: "admin_session_ended", nothing_changed: true }, status: :forbidden
          end
          true
        end

        # Always the admin's own fresh second factor, whatever REQUIRE_MFA
        # says (as CompanyModuleSwitchesController#render_second_factor_required):
        # a first factor alone could be someone who took over the admin's email.
        def own_second_factor_fresh?
          @clerk_token_payload.is_a?(Hash) && MfaPolicy.recently_verified_second_factor?(@clerk_token_payload)
        end

        def render_two_step_reset_step_up
          if MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
            render_reverification_required(level: "second_factor")
          else
            render_enrollment_required(message: "Set up two-step sign-in on your own account before resetting someone else's.")
          end
        end

        def clerk_primary_email(entry)
          emails = Array(entry["email_addresses"]).select { |item| item.is_a?(Hash) }
          primary = emails.find { |item| item["id"] == entry["primary_email_address_id"] } || emails.first
          primary&.dig("email_address")
        end

        def record_phone_lookup_audit!(e164, match_count)
          TenantScope.as_system(reason: "Record staff phone number lookup security audit") do
            AuditLog.record!(
              user: current_user,
              organization_id: current_user.organization_id,
              company_id: nil,
              action: "users#phone_number_lookup",
              record_type: "users",
              record_id: current_user.id,
              subject_name: current_user.name.presence || current_user.email,
              metadata: { phone_last_4: e164[-4..], match_count: match_count },
              event_category: "security",
              request_id: request.request_id,
              ip_address: request.remote_ip,
              user_agent: request.user_agent
            )
          end
        rescue ActiveRecord::ActiveRecordError
          Rails.logger.warn("[UsersController] Could not audit users#phone_number_lookup for user=#{current_user.id}")
        end

        def render_two_step_reset_refusal(refusal, name)
          error, status = case refusal.code
          when :no_clerk_account
            [ "#{name} hasn't finished setting up their login yet, so there's no two-step sign-in to reset.", :unprocessable_entity ]
          when :clerk_account_not_found
            [ "The sign-in account for #{name} wasn't found in Clerk. Nothing was changed.", :unprocessable_entity ]
          when :nothing_enrolled
            [ "#{name} hasn't set up two-step sign-in, a phone number, or a passkey yet. Nothing was changed.", :unprocessable_entity ]
          when :setup_changed
            [ "#{name}'s setup changed since you checked. Nothing was changed. Here's what's there now.", :conflict ]
          when :setup_stale
            [ "What you were shown for #{name} is more than 5 minutes old or wasn't checked by you. Nothing was changed. " \
              "Here's their setup now; check it before you reset.", :conflict ]
          when :admin_session_ended
            [ "Your sign-in has ended. Sign in again, then reset it. Nothing was changed.", :forbidden ]
          when :admin_session_unverified
            [ "Payroll couldn't confirm your own sign-in with the sign-in service, so nothing was changed. " \
              "Try again in a few minutes.", :service_unavailable ]
          when :setup_unreadable
            [ "Payroll couldn't read all of #{name}'s setup from the sign-in service, so nothing was changed. " \
              "Choose Check again in a few minutes.", :bad_gateway ]
          when :busy
            [ "Someone is already changing #{name}'s login. Nothing was changed. Wait a moment, then try again.", :conflict ]
          when :changed
            [ "#{name}'s login or your own access changed. Nothing was changed. Reload the page and try again.", :conflict ]
          when :impersonated
            [ "Exit Sign in as before resetting two-step sign-in.", :forbidden ]
          when :phone_login_use_replace
            [ "This person signs in with their phone. Check who they are in person, then use Replace phone login on their Employee app panel.",
              :unprocessable_entity ]
          else
            [ "Payroll couldn't reach the sign-in service. Nothing was changed. Try again in a few minutes.", :bad_gateway ]
          end
          render json: { error: error, code: refusal.code.to_s, nothing_changed: true, setup: refusal.setup }.compact, status: status
        end

        def rls_system_reason
          "Organization user administration and audit"
        end

        # A practice login's copy closed (archived, expired, sealed). Activation
        # and invitations would fail model validation with an opaque message, so
        # say what happened and offer the move instead. An open copy whose grant
        # lapsed is not refused; restore_practice_grant! renews it.
        def reject_closed_practice_copy!
          return false unless @user.practice_company_id? && !@user.practice_portal_open?

          copy = @user.practice_company
          reason = TestWorkspace::MovePracticeLogin.closed_reason(copy)
          return false unless reason

          render json: {
            error: "#{user_display_name(@user)} belongs to practice copy #{copy&.name || 'that was removed'}, which is #{reason}. " \
                   "To use this login again, choose Move and pick a current practice copy.",
            code: "practice_copy_closed",
            practice_company_id: @user.practice_company_id
          }, status: :unprocessable_entity
          true
        end

        # A practice login may only ever hold a grant to its own copy. When that
        # copy is open but the grant lapsed or was removed, an administrator's
        # Activate or Resend renews it (expiring with the copy) instead of failing.
        def restore_practice_grant!(user)
          return unless user.practice_company_id? && TestWorkspace::MovePracticeLogin.open_copy?(user.practice_company)
          return if user.company_assignments.active_access.exists?(company_id: user.practice_company_id)

          user.company_assignments.where(company_id: user.practice_company_id).destroy_all
          user.company_assignments.create!(company: user.practice_company, granted_by: current_user)
          user.association(:company_assignments).reset
        end

        # Mirrors resend_invitation: a pending invitation is revoked and, when
        # the moved login is activated, replaced so it opens the new copy.
        # An inactive login keeps no live invitation.
        def refresh_practice_invitation!(user, activate:)
          unless activate
            TestWorkspace::PortalAccess.revoke_pending_invitation!(user)
            return {}
          end

          clerk_result = create_clerk_invitation(user, ignore_existing: true)
          user.update!(invited_at: Time.current) if clerk_result[:success] && clerk_result[:url].present?
          invitation_response = invitation_delivery_response(user, clerk_result)
          user.reload
          invitation_response
        rescue StandardError => e
          Rails.logger.error("[UsersController] Practice login moved but its invitation could not be refreshed for user #{user.id}: #{e.class}")
          UserInviteEmailService.record_email_status(user, false)
          invitation_status_response("failed", error: "The login was moved, but its invitation could not be sent. Use Resend.")
        end

        def user_display_name(user)
          user.name.presence || user.email
        end

        def reject_platform_owner_mutation!
          return false unless @user&.platform_owner?

          render json: { error: "The primary platform owner cannot be changed, deactivated, or deleted" }, status: :unprocessable_entity
          true
        end

        def set_user
          @user = manageable_users.includes(:organization, :invited_by, :tax_staff_access_grants, practice_company: :organization, company_assignments: :company).find_by(id: params[:id])
          return if @user

          render json: { error: "User not found" }, status: :not_found
        end

        def create_tax_only_user(permitted:, company_ids:, tax_role:, tax_user_id:, tax_grant_metadata:)
          outcome = perform_tax_only_invitation!(
            organization_id: current_user.organization_id,
            email: permitted[:email],
            name: permitted[:name],
            tax_role: tax_role,
            tax_user_id: tax_user_id,
            metadata: tax_grant_metadata,
            company_ids: normalize_company_ids(company_ids)
          )
          return unless outcome

          result, invitation_delivery = outcome
          user = User.includes(:organization, :invited_by, :tax_staff_access_grants, company_assignments: :company).find(result.user.id)
          payload = {
            data: user_json(user),
            **invitation_delivery
          }
          payload[:warnings] = result.warnings if result.warnings.any?
          render json: payload, status: :created
        end

        # The client selected for this request, when the invite names that
        # same client, it is in the caller's firm and the caller may assign it.
        def client_invite_company
          requested_id = params[:company_id].to_s
          return unless requested_id.match?(/\A[1-9]\d{0,18}\z/) && requested_id.to_i == current_company_id

          company = Company.find_by(id: requested_id.to_i)
          return unless company && company.organization_id == current_user.organization_id
          return unless assignable_company_ids.include?(company.id) && current_user.can_access_company?(company.id)

          company
        end

        # The login that already has this address, compared without regard to
        # capital letters (the users.email index and validation compare exact
        # text, so MINA@ and mina@ would otherwise both get in).
        def login_with_email(email)
          return if email.blank?

          User.where("LOWER(email) = ?", email.to_s.downcase).order(:id).first
        end

        # An address that already has a login. When it's someone this admin
        # can manage, the answer names them so the form can link to them;
        # anyone else's, and an address whose login can't be found any more,
        # gets the same neutral answer, so it says nothing about other firms.
        def render_email_taken(email)
          existing = login_with_email(email)
          if existing && manageable_users.exists?(id: existing.id)
            message = "#{existing.name.presence || existing.email} already has a login with this email."
            render json: {
              error: message,
              code: "email_in_use",
              field_errors: { email: message },
              existing_user: { id: existing.id, name: existing.name, email: existing.email }
            }, status: :unprocessable_entity
          else
            render json: { error: EMAIL_UNAVAILABLE_MESSAGE, code: "email_unavailable", field_errors: { email: EMAIL_UNAVAILABLE_MESSAGE } },
              status: :unprocessable_entity
          end
        end

        # One answer for both invite actions.
        def render_invite_error(error)
          case error
          when EmailTaken
            render_email_taken(error.email)
          when ActiveRecord::RecordNotUnique
            raise error unless error.message.include?(USERS_EMAIL_INDEX)

            render_email_taken(@invite_email.presence || EmailInput.clean(params.dig(:user, :email) || params.dig(:invite, :email)))
          when ActiveRecord::RecordInvalid
            record = error.record
            if record.is_a?(User) && record.errors.of_kind?(:email, :taken)
              render_email_taken(record.email)
            else
              render json: { error: record.errors.full_messages }, status: :unprocessable_entity
            end
          when PlatformEntitlements::StaffSeatEnforcer::LimitReached
            render_staff_seat_limit_reached(error)
          else
            raise error
          end
        end

        # Saves a new login, assigns its companies and sends its invitation:
        # the shared end of create and create_client_invite, which have
        # already decided the role and the companies.
        def create_invited_user(permitted:, requested_role:, company_ids:, company_ids_provided:, audit_metadata: {})
          user = User.new(permitted)
          user.email = EmailInput.clean(user.email)
          @invite_email = user.email
          # Before anything is written, a demo approval included.
          raise EmailTaken, user.email if login_with_email(user.email)
          user.role = requested_role
          user.company_id = current_user.company_id
          user.organization = current_user.organization
          user.clerk_id = "pending_#{SecureRandom.uuid}"
          user.invitation_status = "pending"
          user.invited_by = current_user
          user.invited_at = Time.current
          # A blank address leaves the name blank too; validation names both.
          user.name = user.email.to_s.split("@").first.to_s.titleize.presence if user.name.blank?

          demo_targets = []
          if user.time_supervisor? || user.website_editor?
            normalized_ids = normalize_company_ids(company_ids)
            selected = Company.where(id: normalized_ids).to_a
            unless selected.size == normalized_ids.size && (normalized_ids - assignable_company_ids).empty? &&
                selected.map(&:demo?).uniq.size == 1
              user.errors.add(:base, "Choose companies you can assign, all live or all demo, for one login")
              raise ActiveRecord::RecordInvalid, user
            end
            user.company = selected.min_by(&:id)
            demo_targets = selected if user.company&.demo?
          end

          if user.client? && company_ids_provided
            normalized_ids = normalize_company_ids(company_ids)
            selected_by_id = Company.where(id: normalized_ids).index_by(&:id)
            selected = normalized_ids.filter_map { |id| selected_by_id[id] }
            if selected.any?(&:demo?)
              # A demo client login belongs to its demo companies only.
              unless selected.all?(&:demo?) && (normalized_ids - assignable_company_ids).empty?
                user.errors.add(:base, "These clients can't share one login. Create a separate login for each.")
                raise ActiveRecord::RecordInvalid, user
              end
              user.company = selected.first
              demo_targets = selected
            elsif selected.any?(&:test_workspace?)
              unless selected.one? && assignable_company_ids.include?(selected.first.id) && selected.first.sandbox?
                user.errors.add(:base, "Choose one practice copy for a separate practice-only login")
                raise ActiveRecord::RecordInvalid, user
              end
              user.practice_company = selected.first
              user.company = selected.first
            elsif selected.any? && (normalized_ids - assignable_company_ids).empty? &&
                selected.first.organization_id == user.organization_id
              user.company = selected.first
            end
          end

          seat_result = nil
          ActiveRecord::Base.transaction do
            if user.organization_id.present?
              locked_org = OrganizationLock.acquire!(user.organization_id, mode: "FOR NO KEY UPDATE")
              seat_result = PlatformEntitlements::StaffSeatEnforcer.new(
                organization: locked_org,
                actor: current_user,
                override_seat_limit: seat_limit_override_requested?,
                override_reason: seat_limit_override_reason
              ).check!(
                was_active: false,
                was_role: nil,
                will_be_active: user.active?,
                will_be_role: user.role
              )
            end
            # Again under the firm's lock: another invite may have saved it since.
            raise EmailTaken, user.email if login_with_email(user.email)
            authorize_demo_access!(user, demo_targets)
            authorize_demo_organization_access!(user)
            user.save!
            sync_company_assignments!(user, company_ids: company_ids, role: user.role, company_ids_provided: company_ids_provided)
            user.association(:company_assignments).reset
            record_user_audit!("created", user, before_values: {}, after_values: user_audit_snapshot(user), extra_metadata: audit_metadata)
            seat_result&.record_override_audit!(target_user: user, action_source: "users#create")
          end

          clerk_result = create_clerk_invitation(user)
          invitation_delivery = invitation_delivery_response(user, clerk_result)

          user = User.includes(:organization, :invited_by, :tax_staff_access_grants, company_assignments: :company).find(user.id)
          payload = {
            data: user_json(user),
            **invitation_delivery
          }
          payload[:warnings] = seat_result.warnings if seat_result&.warnings&.any?
          render json: payload, status: :created
        end

        def create_params
          email_as_text(params.require(:user).permit(:email, :name, :client_access_level, :tax_role, :tax_user_id, company_ids: [], tax_grant_metadata: {}))
        end

        def user_params
          email_as_text(params.require(:user).permit(
            :email,
            :name,
            :active,
            :client_access_level,
            company_ids: [],
            tax_staff_access_grant: [ :tax_role, :tax_user_id, :expected_updated_at ]
          ))
        end

        # A list or an object sent as the email would be dropped by the
        # permitted fields, so it is refused before that, with the address message.
        def email_sent_as_list_or_object?(scope)
          raw = params[scope]
          return false unless raw.is_a?(ActionController::Parameters) && raw.key?(:email)

          raw[:email].is_a?(Array) || raw[:email].is_a?(ActionController::Parameters)
        end

        def render_email_not_text
          render json: { error: EMAIL_NOT_TEXT_MESSAGE, code: "invalid_email", field_errors: { email: EMAIL_NOT_TEXT_MESSAGE } },
            status: :unprocessable_entity
        end

        # JSON can send the email as a number or true; it is checked as the
        # text it reads as, so it gets the usual address message, not a 500.
        def email_as_text(permitted)
          permitted[:email] = permitted[:email].to_s if permitted.key?(:email) && !permitted[:email].nil?
          permitted
        end

        def requested_user_role
          params.dig(:user, :role).to_s
        end

        def sync_company_assignments!(user, company_ids:, role:, company_ids_provided:, require_effective_grant: true)
          unless role_requires_client_assignment?(role)
            user.company_assignments.destroy_all if user.company_assignments.exists?
            return
          end

          unless company_ids_provided
            if require_effective_grant && user.client? && user.active? && !user.has_effective_client_grant?
              user.errors.add(:base, "Choose at least one client for an active client portal user, or deactivate the login instead.")
              raise ActiveRecord::RecordInvalid, user
            end
            return
          end

          normalized_company_ids = normalize_company_ids(company_ids)
          if user.practice_company_id? && normalized_company_ids != [ user.practice_company_id ]
            user.errors.add(:base, "A practice-only login must stay assigned only to its practice copy")
            raise ActiveRecord::RecordInvalid, user
          end

          if user.website_editor? && Company.where(id: normalized_company_ids).any? { |company| company.practice_copy? || company.demo? != user.demo_website_editor? }
            user.errors.add(:base, "Choose live companies or demo companies for a separate Website login.")
            raise ActiveRecord::RecordInvalid, user
          end

          unauthorized_ids = normalized_company_ids - assignable_company_ids
          if unauthorized_ids.any?
            user.errors.add(:base, "One or more companies are not accessible")
            raise ActiveRecord::RecordInvalid, user
          end

          existing_assignments = user.company_assignments.to_a
          retained_assignments = existing_assignments.select do |assignment|
            normalized_company_ids.include?(assignment.company_id) ||
              # The Users payload lists active grants only. A name edit must
              # not erase hidden expired grants or renew their access. A
              # client keeps none on the other side of the demo boundary (a
              # staff login's old demo grant after a role change).
              (assignment.expired? && (user.staff_member? || !assignment.company.practice_copy?) &&
                !(user.client? && assignment.company.demo? != (user.company&.demo? || false)))
          end
          new_company_ids = normalized_company_ids - existing_assignments.map(&:company_id)

          retained_assignments.each do |assignment|
            # Retention must not bypass role/organization validation after a
            # role change (for example, staff becoming a client portal user).
            assignment.user = user
            raise ActiveRecord::RecordInvalid, assignment unless assignment.valid?
          end
          (existing_assignments - retained_assignments).each(&:destroy!)
          authorize_demo_access!(user, Company.where(id: new_company_ids).to_a) if (user.client? || user.time_supervisor? || user.website_editor?) && user.company&.demo?
          new_company_ids.each do |company_id|
            company = Company.find(company_id)
            user.company_assignments.create!(
              company: company,
              workspace_access_level: company.practice_copy? ? "operator" : nil,
              granted_by: current_user
            )
          end

          if require_effective_grant && user.client? && user.active? && !user.has_effective_client_grant?
            user.errors.add(:base, "Choose at least one client for an active client portal user, or deactivate the login instead.")
            raise ActiveRecord::RecordInvalid, user
          end
        end

        # A client or time supervisor login on a demo needs an address listed
        # for each demo it can open. A staff admin's invite automatically
        # approves the address they type for that demo (DemoAccess).
        def authorize_demo_access!(user, companies)
          # Ascending id, so two invites naming the same demos lock them in one order.
          demos = companies.select(&:demo?).uniq(&:id).sort_by(&:id)
          return if demos.empty? || !user.email.to_s.match?(URI::MailTo::EMAIL_REGEXP)

          demos.each do |company|
            DemoAccess.authorize_invite!(company: company, email: user.email, actor: current_user,
              source: user.time_supervisor? ? "supervisor_invite" : "client_invite")
          end
        rescue DemoAccess::NotApproved
          user.errors.add(:email, DemoAccess::NOT_APPROVED_MESSAGE)
          raise ActiveRecord::RecordInvalid, user
        rescue DemoAccess::Error => error
          user.errors.add(:base, error.message)
          raise ActiveRecord::RecordInvalid, user
        end

        def authorize_demo_organization_access!(user, source: nil)
          organization = user.organization
          # Only firm staff and standalone tax_only roles get organization-wide
          # demo approvals; client and time supervisor logins stay scoped
          # strictly to their demo companies.
          return unless organization&.demo? && (user.staff_member? || user.tax_only?) && user.email.to_s.match?(URI::MailTo::EMAIL_REGEXP)

          resolved_source = source || (user.tax_only? ? "tax_staff_invite" : (user.organization_admin? ? "org_admin_invite" : "staff_invite"))
          DemoAccess.authorize_organization_invite!(
            organization: organization,
            email: user.email,
            actor: current_user,
            source: resolved_source
          )
          if user.company&.demo? && DemoAccess.approver?(current_user, user.company)
            DemoAccess.authorize_invite!(company: user.company, email: user.email, actor: current_user, source: "admin_added")
          end
        rescue DemoAccess::NotApproved
          user.errors.add(:email, DemoAccess::NOT_APPROVED_MESSAGE)
          raise ActiveRecord::RecordInvalid, user
        rescue DemoAccess::Error => error
          user.errors.add(:base, error.message)
          raise ActiveRecord::RecordInvalid, user
        end

        def authorize_demo_resend!(user)
          if user.organization&.demo? && (user.staff_member? || user.tax_only?) && DemoAccess.organization_approver?(current_user, user.organization)
            authorize_demo_organization_access!(user)
          end
          return unless (user.client? || user.time_supervisor? || user.website_editor?) && user.company&.demo?

          demo_ids = ([ user.company_id ] + current_assignment_ids_for(user)).compact.uniq
          demos = Company.demo.where(id: demo_ids).select { |company| DemoAccess.approver?(current_user, company) }
          authorize_demo_access!(user, demos)
        end

        def current_assignment_ids_for(user)
          if user.association(:company_assignments).loaded?
            user.company_assignments.reject(&:expired?).map(&:company_id)
          else
            user.company_assignments.active_access.pluck(:company_id)
          end
        end

        def normalize_company_ids(raw_ids)
          Array(raw_ids).filter_map do |value|
            next if value.blank?

            value.to_i
          end.uniq
        end

        # The inviter's own company, when it is a live, active client company
        # in their firm that they can assign.
        def home_company_fallback_client?
          company = current_user.company
          company.present? && company.active? && company.live_payroll? &&
            company.organization_id == current_user.organization_id &&
            assignable_company_ids.include?(company.id)
        end

        def assignable_company_ids
          @assignable_company_ids ||= current_user.accessible_company_ids
        end

        def manageable_users
          scope = User.where.not(role: User.roles.fetch("tax_client"))
          return scope if current_user&.super_admin?

          scope.where(organization_id: current_user&.organization_id).where.not(role: User.roles.fetch("super_admin"))
        end

        def active_peer_admins(user)
          scope = User.active.where.not(id: user.id)
          if user.super_admin?
            scope.where(role: User.roles.fetch("super_admin"))
          else
            scope.where(organization_id: user.organization_id, role: organization_admin_roles)
          end
        end

        def organization_admin_roles
          User.roles.values_at("admin", "org_admin").compact
        end

        def organization_admin_role?(role)
          %w[admin org_admin].include?(role)
        end

        def require_recovery_environment!
          return unless StagingOutboundPolicy.staging?

          render json: { error: "Use staging tester bindings to manage Clerk identities in staging" }, status: :forbidden
        end

        def role_manageable?(role, from: nil)
          %w[super_admin org_admin admin manager accountant client tax_only time_supervisor website_editor].include?(role) &&
            StaffRolePolicy.privileged_role_write_allowed?(current_user, role, from)
        end

        def role_requires_client_assignment?(role)
          role == "manager" || role == "accountant" || role == "client" || role == "time_supervisor" || role == "website_editor"
        end

        def create_clerk_invitation(user, ignore_existing: false)
          PayrollInvitation.new.send_invite(user, redirect_url: invitation_redirect_url(user), actor: current_user, ignore_existing: ignore_existing)
        end

        def user_json(user)
          data = {
            id: user.id,
            email: user.email,
            name: user.name,
            role: user.role,
            client_access_level: (user.client_access_level if user.client?),
            organization_id: user.organization_id,
            organization_name: user.organization&.name,
            company_id: user.company_id,
            active: user.active,
            invitation_status: user.invitation_status,
            invitation_pending: user.invitation_pending?,
            invite_email_status: user.invite_email_status,
            invite_email_status_at: user.invite_email_status_at,
            can_recover_clerk_invitation: !impersonated_session? && !StagingOutboundPolicy.staging? &&
              PayrollInvitation.recoverable_by?(user, current_user),
            can_reset_two_step: two_step_resettable?(user),
            invited_at: user.invited_at,
            invited_by_id: user.invited_by_id,
            invited_by_name: user.invited_by&.name,
            last_login_at: user.last_login_at,
            last_active_at: user.last_active_at,
            created_at: user.created_at,
            updated_at: user.updated_at,
            platform_owner: user.platform_owner?
          }

          if user.practice_company_id?
            copy = user.practice_company
            data[:practice_company_id] = user.practice_company_id
            data[:practice_company_name] = copy&.name
            data[:practice_company_source_id] = copy&.migration_source_company_id
            data[:practice_copy_closed_reason] = TestWorkspace::MovePracticeLogin.closed_reason(copy)
          end

          assigned = current_assignment_ids_for(user)
          data[:assigned_company_ids] = assigned if assigned.any?

          assigned_companies = if user.association(:company_assignments).loaded?
            user.company_assignments.reject(&:expired?).filter_map(&:company)
          else
            Company.where(id: assigned)
          end
          if assigned_companies.any?
            data[:assigned_companies] = assigned_companies.map do |company|
              {
                id: company.id,
                name: company.name,
                test_workspace: company.practice_copy?,
                workspace_access_level: user.company_assignments.find { |assignment| assignment.company_id == company.id }&.workspace_access_level
              }
            end
          end

          active_grant = active_tax_grant_for(user)
          if active_grant
            data[:active_tax_staff_access_grant] = {
              id: active_grant.id,
              tax_role: active_grant.tax_role,
              tax_user_id: active_grant.tax_user_id,
              status: active_grant.status,
              granted_at: active_grant.granted_at&.iso8601,
              updated_at: active_grant.updated_at&.iso8601(6)
            }
          end

          data
        end

        def active_tax_grant_for(user)
          if user.association(:tax_staff_access_grants).loaded?
            user.tax_staff_access_grants.find { |grant| grant.active? && grant.organization_id == user.organization_id }
          else
            TaxStaffAccessGrant.active.find_by(organization_id: user.organization_id, user_id: user.id)
          end
        end

        def user_audit_snapshot(user)
          Users::AuditSnapshot.call(user)
        end

        def record_user_audit!(verb, target, before_values:, after_values:, extra_metadata: {})
          changed_fields = Users::AuditSnapshot.changed_fields(before_values, after_values)

          AuditLog.record!(
            user: current_user,
            organization_id: target.organization_id,
            company_id: nil,
            action: "users##{verb}",
            record_type: "users",
            record_id: target.id,
            subject_name: target.name.presence || target.email,
            metadata: {
              before_values: before_values,
              after_values: after_values,
              changed_fields: changed_fields
            }.merge(extra_metadata).compact,
            event_category: "security"
          )
          skip_default_audit_log!
        end

        # A Clerk invitation and its email enqueue cannot participate in the
        # database transaction that stores an AuditLog. Once those external
        # effects succeed, an audit outage must not turn the response into a
        # 500 that encourages the operator to resend the invitation again.
        # Leave the generic Auditable after_action enabled as a best-effort
        # fallback when this exact lifecycle event cannot be persisted.
        def record_user_audit_after_external_effect(verb, target, before_values:, after_values:, extra_metadata: {})
          record_user_audit!(
            verb,
            target,
            before_values: before_values,
            after_values: after_values,
            extra_metadata: extra_metadata
          )
        rescue StandardError => e
          override_default_audit_action!("users#invitation_resent")
          Rails.logger.error(
            "[UsersController] Invitation completed but exact audit logging failed " \
            "for user #{target.id}: #{e.class}: #{e.message}"
          )
        end
      end
    end
  end
end
