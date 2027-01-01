# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Every Tax Practice staff endpoint (#970). It never touches Payroll's
      # company context: no CompanyRlsScoped, no Payroll Auditable, no View-As
      # enforcement, and every audit entry goes to tax_audit_logs through
      # TaxAuditable. A request passes, in this order, or stops at the first
      # refusal:
      #
      # 1. RlsDatabase.verify_isolated_runtime! (503 when it fails), before
      #    authentication.
      # 2. Clerk authentication and the shared MFA check (ClerkAuthenticatable,
      #    as on every Clerk route). There is no auth-disabled fallback: Tax
      #    always needs a real, verified session. Their refusals (a fenced
      #    session, a missing second factor) are written to tax_audit_logs
      #    only, never through MfaPolicy.record_denial! into Payroll's
      #    audit_logs, and a View-As or act session is refused as View-As
      #    first.
      # 3. View-As is refused unconditionally (403 tax_view_as_prohibited),
      #    including a Clerk impersonation (act) token.
      # 4. A verified second factor whatever REQUIRE_MFA says, then
      #    SharedIdentity::SessionFence and the assisted W-4 facilitator fence.
      # 5. The organization: the user's own, or for a platform admin the
      #    X-Organization-Id header. Choosing it never skips step 6.
      # 6. An active Tax staff grant for that user and organization, read
      #    uncached through tax_staff_grant_lookup on every request. No role
      #    bypasses it, super_admin and org_admin included.
      # 7. org.tax_practice.workspace on, read through
      #    organization_module_runtime_state.
      # 8. The action runs inside TenantScope.with_tax_staff(organization).
      #
      # Every refusal after authentication is written to tax_audit_logs by
      # render_tax_denied. Subclasses call require_tax_admin! for admin-only
      # routes (stages, service catalog, settings, audit logs, portal links).
      class BaseController < ActionController::API
        include ClerkAuthenticatable
        include TaxAuditable

        ISOLATION_UNAVAILABLE = {
          error: "Tax Practice is temporarily unavailable. Try again shortly.", code: "tax_isolation_unavailable"
        }.freeze

        prepend_before_action :require_tax_isolation!
        prepend_before_action { response.headers["Cache-Control"] = "no-store" }
        around_action :reset_current_context, prepend: true
        before_action :set_tax_request_context
        before_action :refuse_view_as!
        before_action :require_tax_staff_session!
        before_action :resolve_tax_organization!
        before_action :require_tax_staff_grant!
        before_action :require_tax_workspace!
        around_action :with_tax_staff_scope

        private

        attr_reader :current_tax_grant, :tax_organization

        def auth_disabled?
          false
        end

        def view_as_requested?
          request.headers[ViewAsGrant::HEADER] != nil
        end

        def render_write_maintenance(message = nil)
          response.headers["Retry-After"] = WriteMaintenance::RETRY_AFTER.to_s
          render json: WriteMaintenance.payload(message), status: :service_unavailable
        end

        def reset_current_context
          yield
        ensure
          Current.finish_action
        end

        def require_tax_isolation!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          PayrollTelemetry.log(:error, "tax_isolation_unavailable", error_class: error.class.name,
            controller: controller_path, request_id: request.request_id)
          render json: ISOLATION_UNAVAILABLE, status: :service_unavailable
        end

        def set_tax_request_context
          Current.user = current_user
          Current.actor = AuditActor.for_user(current_user)
          Current.request_id = request.request_id
          Current.ip_address = request.remote_ip
          Current.user_agent = request.user_agent
          @tax_audit_organization_id = current_user.organization_id
        end

        def refuse_view_as!
          return unless view_as_or_impersonated?

          render_tax_denied(:forbidden, reason: "View-As and impersonated sessions are never allowed on Tax Practice",
            code: "tax_view_as_prohibited")
        end

        def view_as_or_impersonated?
          view_as_requested? || @clerk_token_payload&.key?("act") == true
        end

        # MfaEnforceable#enforce_mfa! (and first-time invitation binding) call
        # this for a session without the required second factor. Tax records
        # it in tax_audit_logs and never in Payroll's audit_logs.
        def deny_mfa!(user)
          refuse_before_tax_context!(user, :forbidden, reason: "Tax Practice requires a verified second factor",
            code: MfaPolicy.denial_body(@clerk_token_payload).fetch(:code))
        end

        def render_session_fenced(user)
          refuse_before_tax_context!(user, :unauthorized, reason: "Session predates the login's reactivation",
            code: SharedIdentity::SessionFence::SIGN_IN_AGAIN.fetch(:code))
        end

        def render_facilitator_session_fenced(user)
          refuse_before_tax_context!(user, :unauthorized, reason: "Session ended for an assisted W-4 handoff", code: "session_revoked")
        end

        def render_tax_portal_origin_forbidden
          refuse_before_tax_context!(nil, :forbidden,
            reason: "Tax Client Portal origin tokens are refused on Tax Practice staff routes",
            code: "tax_portal_origin_forbidden")
        end

        def render_tax_client_route_forbidden(user)
          refuse_before_tax_context!(user, :forbidden,
            reason: "Tax client accounts cannot access Tax Practice staff routes",
            code: "tax_client_route_forbidden")
        end

        # A refusal from the shared Clerk callbacks, before set_tax_request_context
        # has run (and, for a fenced session, after current_user was cleared),
        # so the user is recorded explicitly. View-As is refused as View-As.
        def refuse_before_tax_context!(user, status, reason:, code:)
          @tax_audit_organization_id ||= user&.organization_id
          actor_type = user&.tax_client? ? "tax_client" : (user ? "staff" : "anonymous")
          actor = { actor_type: actor_type, actor_user_id: user&.id }
          if view_as_or_impersonated?
            return render_tax_denied(:forbidden, reason: "View-As and impersonated sessions are never allowed on Tax Practice",
              code: "tax_view_as_prohibited", **actor)
          end

          render_tax_denied(status, reason: reason, code: code, **actor)
        end

        def require_tax_staff_session!
          unless MfaPolicy.verified_second_factor?(@clerk_token_payload)
            return render_tax_denied(:forbidden, reason: "Tax Practice requires a verified second factor",
              code: MfaPolicy.denial_body(@clerk_token_payload).fetch(:code))
          end
          if SharedIdentity::SessionFence.fenced?(current_user, @clerk_token_payload)
            return render_tax_denied(:forbidden, reason: "Session predates the login's reactivation",
              code: SharedIdentity::SessionFence::SIGN_IN_AGAIN.fetch(:code))
          end
          return unless W4AssistedSigning.facilitator_session_fenced?(user: current_user, claims: @clerk_token_payload)

          render_tax_denied(:forbidden, reason: "Session ended for an assisted W-4 handoff", code: "session_revoked")
        end

        def resolve_tax_organization!
          organization_id = current_user.organization_id
          header = request.headers["X-Organization-Id"].presence
          if header
            unless header.to_s.match?(TenantScope::POSITIVE_ID) && header.to_i <= 2**63 - 1
              return render_tax_denied(:forbidden, reason: "Invalid X-Organization-Id", code: "organization_forbidden")
            end
            if header.to_i != organization_id && !current_user.super_admin?
              return render_tax_denied(:forbidden, reason: "Organization outside the user's own", code: "organization_forbidden",
                metadata: { requested_organization_id: header.to_i })
            end

            organization_id = header.to_i
          end

          @tax_organization = Organization.find_by(id: organization_id)
          unless @tax_organization&.active?
            return render_tax_denied(:forbidden, reason: "Organization is missing or inactive", code: "organization_forbidden",
              metadata: { requested_organization_id: organization_id })
          end

          @tax_audit_organization_id = @tax_organization.id
        end

        def require_tax_staff_grant!
          if TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES.include?(current_user.role)
            return render_tax_denied(:forbidden, reason: "Account type is ineligible for Tax staff access", code: "role_not_eligible")
          end

          @current_tax_grant = TaxStaffAccessGrant.lookup_active(user_id: current_user.id, organization_id: tax_organization.id)
          return if @current_tax_grant

          render_tax_denied(:forbidden, reason: "No active Tax staff grant for this organization", code: "tax_grant_required")
        end

        def require_tax_workspace!
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
            OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, tax_organization.id
          ])
          return if ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true

          render_tax_denied(:forbidden, reason: "org.tax_practice.workspace is off", code: "tax_workspace_off")
        end

        def with_tax_staff_scope(&)
          TenantScope.with_tax_staff(tax_organization.id, &)
        end

        # For admin-only Tax routes; runs inside the Tax staff scope when a
        # subclass declares it as a before_action.
        def require_tax_admin!
          return if current_tax_grant&.admin?

          render_tax_denied(:forbidden, reason: "Tax admin role required", code: "tax_admin_required")
        end

        # Every read is in the Tax audit log, also when a page left open read it
        # again by itself. The entry says so, so nobody takes it for a person.
        def page_refresh_metadata
          ActiveModel::Type::Boolean.new.cast(params[:refresh]) ? { refresh: true } : {}
        end

        # A positive bigint ID from a path or body parameter, or nil.
        def tax_record_id(value)
          id = value.to_s
          id.to_i if id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1
        end

        # The organization's record with that ID, or a logged 404 (also for an
        # ID that isn't a positive bigint).
        def find_tax_record!(relation, value)
          id = tax_record_id(value)
          record = id && relation.for_organization(tax_organization).find_by(id: id)
          return record if record

          render_tax_denied(:not_found, reason: "#{relation.model_name.human} not found in this organization")
          nil
        end

        # Validation messages name fields, never their values.
        def render_tax_invalid(record)
          render json: { error: "Validation failed", errors: record.errors.full_messages }, status: :unprocessable_content
        end

        # A refused write (422), logged as a denied mutation with the refusal
        # code and invalid field names (never values) before the response
        # leaves; if that log can't be written the response is a 503.
        def render_tax_refused(code:, record: nil, error: "Validation failed", resource_type: nil, metadata: {})
          resource = record&.persisted? ? { resource: record } : { resource_type: resource_type || record&.class&.name }
          fields = record ? record.errors.attribute_names.map(&:to_s).uniq.sort : []
          record_tax_audit!("mutation", outcome: "denied", http_status: 422, reason: error, **resource.compact,
            metadata: metadata.merge({ code: code, invalid_fields: fields.presence }.compact))
          render json: { error: error, code: code, errors: record&.errors&.full_messages, field_errors: record&.errors&.to_hash }.compact, status: :unprocessable_content
        end
      end
    end
  end
end
