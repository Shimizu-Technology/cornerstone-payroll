# frozen_string_literal: true

module TaxStaffAccess
  class GrantService
    # Client, employee, and tax_client identities never hold Tax staff access (#970, #982).
    INELIGIBLE_USER_ROLES = %w[client employee time_supervisor website_editor portal_employee tax_client].freeze
    MAX_TAX_USER_ID = (1 << 63) - 1
    InviteResult = Data.define(:user, :grant, :warnings) do
      def initialize(user:, grant:, warnings: [])
        super
      end
    end

    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code:, status: :unprocessable_content)
        super(message)
        @code = code
        @status = status
      end
    end

    # A refusal for want of the actor's own fresh second factor; controllers
    # answer it with Clerk's reverification 403.
    class StepUpRequired < Error
      def initialize(message = "Confirm it's you with your second sign-in step to manage Tax staff access.")
        super(message, code: "second_factor_required", status: :forbidden)
      end
    end

    # session_claims: the actor's verified Clerk session claims. Every grant
    # create, invite, update and revoke needs an active organization or
    # platform admin (:manage_tax_staff_access, never a plain Payroll admin)
    # with a second factor verified within MfaPolicy::STEP_UP_MAX_AGE_MINUTES,
    # whatever REQUIRE_MFA says, from their own session (#970).
    def initialize(actor:, session_claims: nil)
      @actor = actor
      @session_claims = session_claims
    end

    # Atomically provisions a new standalone tax_only Payroll identity (no
    # Payroll company, #970) and its initial active TaxStaffAccessGrant under
    # the canonical Organization lock. Always requires an explicit valid
    # tax_role ("admin" or "employee") and a positive integer tax_user_id, and
    # enforces tax_user_id uniqueness before committing.
    def invite_tax_only!(
      organization_id:,
      email:,
      tax_role:,
      name: nil,
      tax_user_id: nil,
      metadata: {},
      override_seat_limit: false,
      override_reason: nil
    )
      authorize_grant_management!
      normalized_tax_role = tax_role.to_s.strip
      if normalized_tax_role.blank?
        raise Error.new(
          "Choose a Tax staff role (admin or employee) when inviting a Tax-only user.",
          code: "tax_role_required",
          status: :unprocessable_content
        )
      end

      unless TaxStaffAccessGrant::TAX_ROLES.include?(normalized_tax_role)
        raise Error.new(
          "Tax staff role must be admin or employee.",
          code: "invalid_tax_role",
          status: :unprocessable_content
        )
      end

      parsed_tax_user_id = parse_required_positive_tax_user_id!(tax_user_id)

      normalized_email = email.to_s.strip
      normalized_name = name.to_s.strip.presence || normalized_email.split("@").first.to_s.titleize

      ActiveRecord::Base.transaction do
        organization = OrganizationLock.acquire!(organization_id, mode: "FOR NO KEY UPDATE")
        unless @actor.super_admin? || @actor.organization_id == organization.id
          raise Error.new("You do not have access to this organization", code: "organization_forbidden", status: :forbidden)
        end

        ensure_tax_user_id_available!(parsed_tax_user_id)

        seat_result = PlatformEntitlements::StaffSeatEnforcer.new(
          organization: organization,
          actor: @actor,
          override_seat_limit: override_seat_limit,
          override_reason: override_reason
        ).check!(
          was_active: false,
          was_role: nil,
          will_be_active: true,
          will_be_role: "tax_only"
        )

        now = ApplicationRecord.database_now
        user = User.create!(
          organization: organization,
          company: nil,
          email: normalized_email,
          name: normalized_name,
          role: "tax_only",
          active: true,
          clerk_id: "pending_#{SecureRandom.uuid}",
          invitation_status: "pending",
          invited_by: @actor,
          invited_at: now
        )
        if organization.demo?
          DemoAccess.authorize_organization_invite!(
            organization: organization,
            email: user.email,
            actor: @actor,
            source: "tax_staff_invite"
          )
        end

        grant = TaxStaffAccessGrant.create!(
          organization: organization,
          user: user,
          tax_role: normalized_tax_role,
          tax_user_id: parsed_tax_user_id,
          status: "active",
          granted_by: @actor,
          granted_at: now,
          metadata: normalized_metadata(metadata)
        )

        before_values = {}
        after_values = Users::AuditSnapshot.call(user, assigned_company_ids: [])
        AuditLog.record!(
          user: @actor,
          organization_id: organization.id,
          company_id: nil,
          action: "users#created",
          record_type: "users",
          record_id: user.id,
          subject_name: user.name.presence || user.email,
          metadata: {
            "before_values" => before_values,
            "after_values" => after_values,
            "changed_fields" => Users::AuditSnapshot.changed_fields(before_values, after_values),
            "tax_staff_access_grant_id" => grant.id,
            "tax_role" => grant.tax_role,
            "tax_user_id" => grant.tax_user_id
          }.compact,
          event_category: "security"
        )

        record_audit!(
          action: "tax_staff_access_grants#granted",
          grant: grant,
          target_user: user,
          before_values: {},
          after_values: audit_snapshot(grant)
        )

        seat_result.record_override_audit!(target_user: user, action_source: "tax_staff_access#invite_tax_only")

        InviteResult.new(user: user, grant: grant, warnings: seat_result.warnings)
      end
    rescue ActiveRecord::RecordNotUnique => e
      raise_uniqueness_conflict!(e)
    end

    def grant!(organization_id:, user_id:, tax_role:, tax_user_id: nil, metadata: {})
      authorize_grant_management!
      parsed_tax_user_id = parse_optional_tax_user_id!(tax_user_id)

      with_canonical_locks(organization_id: organization_id, user_id: user_id, check_role_eligibility: true) do |organization, target_user, existing_grants|
        if existing_grants.any?(&:active?)
          raise Error.new(
            "User already has an active Tax staff access grant in this organization",
            code: "active_grant_exists",
            status: :conflict
          )
        end

        ensure_tax_user_id_available!(parsed_tax_user_id)

        grant = TaxStaffAccessGrant.create!(
          organization: organization,
          user: target_user,
          tax_role: tax_role,
          tax_user_id: parsed_tax_user_id,
          status: "active",
          granted_by: @actor,
          granted_at: ApplicationRecord.database_now,
          metadata: normalized_metadata(metadata)
        )

        record_audit!(
          action: "tax_staff_access_grants#granted",
          grant: grant,
          target_user: target_user,
          before_values: {},
          after_values: audit_snapshot(grant)
        )

        grant
      end
    rescue ActiveRecord::RecordNotUnique => e
      raise_uniqueness_conflict!(e)
    end

    def update!(grant_id:, organization_id:, tax_role: :unset, tax_user_id: :unset, metadata: :unset, expected_updated_at: :unset)
      authorize_grant_management!
      target = load_grant!(grant_id, organization_id)

      with_canonical_locks(organization_id: target.organization_id, user_id: target.user_id, check_role_eligibility: true) do |_organization, target_user, existing_grants|
        grant = existing_grants.find { |row| row.id == target.id }
        raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless grant

        apply_locked_grant_update!(
          grant: grant,
          target_user: target_user,
          tax_role: tax_role,
          tax_user_id: tax_user_id,
          metadata: metadata,
          expected_updated_at: expected_updated_at
        )
      end
    end

    # Updates an already-locked active TaxStaffAccessGrant inside the caller's
    # transaction (canonical lock order: Organization -> Company -> User ->
    # TaxStaffAccessGrant). Raises GrantService::Error on stale version,
    # invalid tax_user_id, or uniqueness conflict so the caller's transaction
    # rolls back atomically.
    def apply_locked_grant_update!(grant:, target_user:, tax_role: :unset, tax_user_id: :unset, metadata: :unset, expected_updated_at: :unset)
      authorize_grant_management!
      unless grant.active?
        raise Error.new("Cannot update a revoked Tax staff access grant", code: "grant_revoked", status: :unprocessable_content)
      end

      verify_expected_updated_at!(grant, expected_updated_at)

      resolved_tax_user_id = if tax_user_id == :unset
        :unset
      elsif target_user.tax_only?
        parse_required_positive_tax_user_id!(
          tax_user_id,
          message: "Tax User ID must be a positive integer for a Tax-only staff member."
        )
      else
        parse_optional_tax_user_id!(tax_user_id)
      end

      ensure_tax_user_id_available!(resolved_tax_user_id, excluding_grant_id: grant.id) unless resolved_tax_user_id == :unset

      before_values = audit_snapshot(grant)
      updates = {}
      updates[:tax_role] = tax_role unless tax_role == :unset
      updates[:tax_user_id] = resolved_tax_user_id unless resolved_tax_user_id == :unset
      updates[:metadata] = normalized_metadata(metadata) unless metadata == :unset

      return grant if updates.empty?

      grant.assign_attributes(updates)
      return grant unless grant.changed?

      grant.restore_attributes
      grant.update!(updates)

      record_audit!(
        action: "tax_staff_access_grants#updated",
        grant: grant,
        target_user: target_user,
        before_values: before_values,
        after_values: audit_snapshot(grant)
      )

      grant
    rescue ActiveRecord::RecordNotUnique => e
      raise_uniqueness_conflict!(e)
    end

    def revoke!(grant_id:, organization_id:, reason: nil)
      authorize_grant_management!
      target = load_grant!(grant_id, organization_id)

      with_canonical_locks(organization_id: target.organization_id, user_id: target.user_id, check_role_eligibility: false) do |_organization, target_user, existing_grants|
        grant = existing_grants.find { |row| row.id == target.id }
        raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless grant

        unless grant.active?
          raise Error.new("Tax staff access grant is already revoked", code: "grant_already_revoked", status: :unprocessable_content)
        end

        before_values = audit_snapshot(grant)
        grant.update!(
          status: "revoked",
          revoked_by: @actor,
          revoked_at: ApplicationRecord.database_now,
          revocation_reason: reason.to_s.strip.presence
        )

        record_audit!(
          action: "tax_staff_access_grants#revoked",
          grant: grant,
          target_user: target_user,
          before_values: before_values,
          after_values: audit_snapshot(grant)
        )

        grant
      end
    end

    def update_shared_login_setting!(organization_id:, enabled:, reason: nil, expected_id: :unset, session_claims: nil)
      organization = Organization.find(organization_id)
      unless @actor.super_admin? || @actor.organization_id == organization.id
        raise Error.new("You do not have access to this organization", code: "organization_forbidden", status: :forbidden)
      end

      if enabled
        OrganizationModuleSwitchService.turn_on!(
          organization,
          OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          actor: @actor,
          expected_id: expected_id,
          reason: reason,
          session_claims: session_claims
        )
      else
        OrganizationModuleSwitchService.turn_off!(
          organization,
          OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          actor: @actor,
          expected_id: expected_id,
          reason: reason
        )
      end

      organization.reload
    end

    private

    def authorize_grant_management!
      unless @actor&.active? && StaffRolePolicy.allowed?(@actor, :manage_tax_staff_access)
        raise Error.new(StaffRolePolicy.error_message(:manage_tax_staff_access), code: "tax_staff_access_forbidden", status: :forbidden)
      end
      if Current.view_as_grant
        raise Error.new("Tax staff access grants cannot be managed while viewing as another user.",
          code: "view_as_forbidden", status: :forbidden)
      end
      return if @session_claims.is_a?(Hash) && !@session_claims.key?("act") &&
        MfaPolicy.recently_verified_second_factor?(@session_claims)

      raise StepUpRequired
    end

    def load_grant!(grant_id, organization_id)
      target = TaxStaffAccessGrant.find_by(id: grant_id)
      raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless target

      if target.organization_id != organization_id.to_i
        raise Error.new("Grant does not belong to the selected organization", code: "cross_organization_forbidden", status: :forbidden)
      end

      target
    end

    # Canonical lock order: Organization -> User -> TaxStaffAccessGrant.
    def with_canonical_locks(organization_id:, user_id:, check_role_eligibility: true)
      ActiveRecord::Base.transaction do
        organization = OrganizationLock.acquire!(organization_id, mode: "FOR NO KEY UPDATE")
        unless @actor.super_admin? || @actor.organization_id == organization.id
          raise Error.new("You do not have access to this organization", code: "organization_forbidden", status: :forbidden)
        end

        target_user = User.lock.find(user_id)
        if target_user.organization_id != organization.id
          raise Error.new(
            "User does not belong to the target organization",
            code: "cross_organization_user",
            status: :unprocessable_content
          )
        end

        if check_role_eligibility && INELIGIBLE_USER_ROLES.include?(target_user.role)
          raise Error.new(
            "Users with the #{target_user.role} role are not eligible for Tax staff access grants",
            code: "role_not_eligible",
            status: :unprocessable_content
          )
        end

        existing_grants = TaxStaffAccessGrant
          .where(organization_id: organization.id, user_id: target_user.id)
          .order(:id)
          .lock
          .to_a

        yield organization, target_user, existing_grants
      end
    end

    def verify_expected_updated_at!(grant, expected_updated_at)
      return if expected_updated_at == :unset || expected_updated_at.nil?

      raw = expected_updated_at.to_s.strip
      return if raw.empty?

      expected_time = begin
        Time.iso8601(raw)
      rescue ArgumentError
        nil
      end

      current_updated_at = grant.updated_at
      matched = if expected_time.nil? || current_updated_at.nil?
        false
      elsif raw.include?(".")
        expected_time.utc.iso8601(6) == current_updated_at.utc.iso8601(6)
      else
        expected_time.to_i == current_updated_at.to_i
      end
      return if matched

      raise Error.new(
        "Tax staff access grant was modified by another administrator. Refresh and try again.",
        code: "stale_tax_staff_access_grant",
        status: :conflict
      )
    end

    def parse_positive_integer(value)
      parsed = case value
      when Integer
        value
      when String
        trimmed = value.strip
        Integer(trimmed, 10) if trimmed.match?(/\A[1-9]\d*\z/)
      end
      parsed if parsed&.positive?
    end

    def parse_required_positive_tax_user_id!(value, message: "Tax User ID is required when inviting a Tax-only staff member.")
      parsed = parse_positive_integer(value)
      if parsed.nil?
        raise Error.new(
          message,
          code: "tax_user_id_required",
          status: :unprocessable_content
        )
      end

      return parsed if parsed <= MAX_TAX_USER_ID

      raise Error.new(
        "Tax User ID must be a positive integer within the supported range.",
        code: "invalid_tax_user_id",
        status: :unprocessable_content
      )
    end

    def parse_optional_tax_user_id!(value)
      return nil if value.blank?

      parsed = parse_positive_integer(value)
      return parsed if parsed && parsed <= MAX_TAX_USER_ID

      raise Error.new(
        "Tax User ID must be a positive integer within the supported range.",
        code: "invalid_tax_user_id",
        status: :unprocessable_content
      )
    end

    def ensure_tax_user_id_available!(tax_user_id, excluding_grant_id: nil)
      return if tax_user_id.blank?

      parsed_id = Integer(tax_user_id, exception: false)
      return unless parsed_id&.positive?

      scope = TaxStaffAccessGrant.active.where(tax_user_id: parsed_id)
      scope = scope.where.not(id: excluding_grant_id) if excluding_grant_id
      return unless scope.exists?

      raise Error.new(
        "This Tax user is already bound to another active Tax staff access grant",
        code: "tax_user_already_bound",
        status: :conflict
      )
    end

    def raise_uniqueness_conflict!(error)
      if error.message.include?("idx_tax_staff_access_grants_one_active_per_tax_user")
        raise Error.new(
          "This Tax user is already bound to another active Tax staff access grant",
          code: "tax_user_already_bound",
          status: :conflict
        )
      elsif error.message.include?("idx_tax_staff_access_grants_one_active_per_user")
        raise Error.new(
          "User already has an active Tax staff access grant in this organization",
          code: "active_grant_exists",
          status: :conflict
        )
      elsif error.message.include?("index_users_on_email")
        raise Error.new(
          "Email has already been taken",
          code: "email_taken",
          status: :unprocessable_content
        )
      end

      raise error
    end

    def normalized_metadata(value)
      value.is_a?(Hash) ? value.deep_stringify_keys : {}
    end

    def audit_snapshot(grant)
      {
        "organization_id" => grant.organization_id,
        "user_id" => grant.user_id,
        "tax_role" => grant.tax_role,
        "tax_user_id" => grant.tax_user_id,
        "status" => grant.status,
        "granted_by_id" => grant.granted_by_id,
        "granted_at" => grant.granted_at&.iso8601,
        "revoked_by_id" => grant.revoked_by_id,
        "revoked_at" => grant.revoked_at&.iso8601,
        "revocation_reason" => grant.revocation_reason
      }
    end

    def record_audit!(action:, grant:, target_user:, before_values:, after_values:)
      AuditLog.record!(
        user: @actor,
        organization_id: grant.organization_id,
        company_id: nil,
        action: action,
        record_type: "tax_staff_access_grants",
        record_id: grant.id,
        subject_name: target_user.name,
        metadata: {
          "before_values" => before_values,
          "after_values" => after_values
        },
        event_category: "security"
      )
    end
  end
end
