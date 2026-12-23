# frozen_string_literal: true

module TaxPortal
  # Redeems a single-use Tax Client Portal invitation token (#983).
  #
  # Preconditions (enforced by TaxPortal::BaseController before calling):
  # - RlsDatabase.verify_isolated_runtime! passed
  # - Clerk JWT verified (non-employee origin, non-pending sub, not View-As/act)
  # - Mandatory second-factor MFA verified BEFORE any user creation or link binding
  # - Staging tester binding and WriteMaintenance checks passed
  # - Existing user (if any) is active and passes SessionFence / W-4 facilitator fence
  #
  # Never auto-links by email. Single-use token digest is cleared atomically inside
  # TenantScope.as_tax_system along with a fail-closed TaxAuditLog entry.
  class InviteRedemptionService
    Result = Data.define(:ok, :status, :payload, :error_code, :audit_reason, :organization_id, :tax_client_id) do
      def ok?
        ok
      end
    end

    def initialize(token:, clerk_user_id:, current_user:, token_payload:, request:, portal_origin_organization_id: nil,
                   clerk: ClerkInvitationService.new)
      @raw_token = token.to_s.strip
      @clerk_user_id = clerk_user_id
      @current_user = current_user
      @token_payload = token_payload || {}
      @request = request
      @portal_origin_organization_id = portal_origin_organization_id
      @clerk = clerk
    end

    def call
      digest = TaxClientAccountLink.digest_token(@raw_token)
      return not_found("Invite token is missing or malformed") if digest.nil?

      invite = TaxClientAccountLink.lookup_invite_by_digest(digest)
      return replaced_or(not_found("Invite token invalid, expired, or already used"), digest) unless invite

      if @portal_origin_organization_id && invite.organization_id != @portal_origin_organization_id
        return not_found(
          "Invite organization does not match portal host",
          organization_id: @portal_origin_organization_id
        )
      end

      unless client_portal_switch_active?(invite.organization_id)
        return not_found(
          "org.tax_practice.client_portal is off",
          organization_id: invite.organization_id,
          tax_client_id: invite.tax_client_id
        )
      end

      if invite.relationship != "self" &&
          !TaxClientAccountLink::NON_SELF_AUTHORIZATION_BASES.include?(invite.authorization_basis)
        return refused(
          :unprocessable_content,
          code: "authorization_basis_required",
          error: "A recorded authorization basis is required before activating a non-self portal link.",
          audit_reason: "Non-self portal link missing authorization basis",
          organization_id: invite.organization_id,
          tax_client_id: invite.tax_client_id
        )
      end

      redeem_atomically!(invite, digest)
    end

    private

    def redeem_atomically!(invite, digest)
      actor = @current_user || "tax_portal_invite_redemption"
      outcome = nil
      locked_refusal = false

      begin
        TenantScope.as_tax_system(
          reason: "Redeem Tax Client Portal invitation",
          actor: actor,
          organization_id: invite.organization_id,
          action: "tax_portal_invitations#redeem"
        ) do
          ActiveRecord::Base.transaction do
            link = TaxClientAccountLink.lock("FOR UPDATE").find_by(id: invite.id, organization_id: invite.organization_id)
            unless valid_locked_invite?(link, digest)
              # A resend may have committed since the lookup; checked after this scope ends.
              locked_refusal = true
              outcome = not_found(
                "Invite token invalid, expired, or already used",
                organization_id: invite.organization_id,
                tax_client_id: invite.tax_client_id
              )
              raise ActiveRecord::Rollback
            end

            organization = Organization.find_by(id: link.organization_id)
            tax_client = link.tax_client
            unless organization&.active? && client_portal_switch_active?(organization.id) &&
                tax_client.present? && tax_client.archived_at.nil? && tax_client.system_kind.nil?
              outcome = not_found(
                "Organization inactive, client archived, or org.tax_practice.client_portal is off",
                organization_id: link.organization_id,
                tax_client_id: link.tax_client_id
              )
              raise ActiveRecord::Rollback
            end

            basis_failure = validate_non_self_authority(link)
            if basis_failure
              outcome = basis_failure
              raise ActiveRecord::Rollback
            end

            user, created_user, user_failure = resolve_or_create_user!(link, organization)
            if user_failure
              outcome = user_failure
              raise ActiveRecord::Rollback
            end

            if duplicate_active_link?(link, user)
              outcome = refused(
                :conflict,
                code: "portal_link_already_active",
                error: "This account is already linked to this tax client profile.",
                audit_reason: "Duplicate active Tax Client Portal link refused",
                organization_id: link.organization_id,
                tax_client_id: link.tax_client_id
              )
              raise ActiveRecord::Rollback
            end

            now = Time.current
            link.update!(
              user_id: user.id,
              status: "active",
              accepted_at: now,
              invite_token_digest: nil,
              invite_expires_at: nil,
              # Accepted: an older link of this one now reads as used, not replaced.
              replaced_invite_token_digest: nil
            )
            TaxClientAccountLink.clear_replaced_markers!(link)

            append_redemption_audit!(link: link, user: user, created_user: created_user)

            outcome = Result.new(
              ok: true,
              status: :ok,
              payload: {
                link: serialize_link(link, organization),
                user: {
                  id: user.id,
                  email: user.email,
                  name: user.name,
                  role: user.role
                }
              },
              error_code: nil,
              audit_reason: nil,
              organization_id: link.organization_id,
              tax_client_id: link.tax_client_id
            )
          end
        end
      rescue ActiveRecord::StatementInvalid => error
        raise TaxAuditLog::AppendFailed, error.message if audit_append_statement_error?(error)

        raise
      end

      locked_refusal ? replaced_or(outcome, digest) : outcome
    rescue ActiveRecord::RecordInvalid => error
      if error.record.is_a?(TaxClientAccountLink) && error.record.errors[:tax_return_consent].any?
        return refused(
          :unprocessable_content,
          code: "authorization_consent_required",
          error: "An active §7216 Disclosure consent is required before activating this portal link.",
          audit_reason: "Non-self portal link §7216 disclosure consent expired during redemption",
          organization_id: invite.organization_id,
          tax_client_id: invite.tax_client_id
        )
      end

      if error.record.is_a?(User) && error.record.errors.added?(:clerk_id, :taken)
        return refused(
          :conflict,
          code: "account_already_bound",
          error: "This sign-in is already linked to an account. Please retry your invitation.",
          audit_reason: "Concurrent account binding refused portal invite redemption (account_already_bound)",
          organization_id: invite.organization_id,
          tax_client_id: invite.tax_client_id
        )
      end

      if error.record.is_a?(User) && error.record.errors.added?(:email, :taken)
        return refused(
          :conflict,
          code: "email_already_in_use",
          error: "An account with this email already exists. Sign in with your existing account or contact your tax firm.",
          audit_reason: "Duplicate email validation refused portal invite redemption (email_already_in_use)",
          organization_id: invite.organization_id,
          tax_client_id: invite.tax_client_id
        )
      end

      raise
    rescue ActiveRecord::RecordNotUnique => error
      conflict_code, conflict_message =
        if error.message.include?("idx_tax_client_account_links_active_user_client")
          [ "portal_link_already_active", "This account is already linked to this tax client profile." ]
        elsif error.message.include?("index_users_on_clerk_id")
          [ "account_already_bound", "This sign-in is already linked to an account. Please retry your invitation." ]
        else
          [ "email_already_in_use", "An account with this email already exists. Sign in with your existing account or contact your tax firm." ]
        end
      refused(
        :conflict,
        code: conflict_code,
        error: conflict_message,
        audit_reason: "Unique constraint refused portal invite redemption (#{conflict_code})",
        organization_id: invite.organization_id,
        tax_client_id: invite.tax_client_id
      )
    end

    def valid_locked_invite?(link, digest)
      link.present? &&
        link.invited? &&
        link.user_id.nil? &&
        link.revoked_at.nil? &&
        link.invite_token_digest.present? &&
        ActiveSupport::SecurityUtils.secure_compare(link.invite_token_digest, digest) &&
        link.invite_expires_at.present? &&
        link.invite_expires_at > Time.current
    end

    def validate_non_self_authority(link)
      return nil if link.self_relationship?

      unless TaxClientAccountLink::NON_SELF_AUTHORIZATION_BASES.include?(link.authorization_basis)
        return refused(
          :unprocessable_content,
          code: "authorization_basis_required",
          error: "A recorded authorization basis is required before activating a non-self portal link.",
          audit_reason: "Non-self portal link missing authorization basis",
          organization_id: link.organization_id,
          tax_client_id: link.tax_client_id
        )
      end

      return nil unless link.authorization_basis == "sec_7216_disclosure_consent"

      consent = link.tax_return_consent
      valid_consent = consent.present? &&
        consent.organization_id == link.organization_id &&
        consent.tax_client_id == link.tax_client_id &&
        consent.consent_kind == "disclosure" &&
        consent.purpose_key == "portal_third_party_access" &&
        consent.active?
      return nil if valid_consent

      refused(
        :unprocessable_content,
        code: "authorization_consent_required",
        error: "An active §7216 Disclosure consent is required before activating this portal link.",
        audit_reason: "Non-self portal link missing active §7216 disclosure consent",
        organization_id: link.organization_id,
        tax_client_id: link.tax_client_id
      )
    end

    def resolve_or_create_user!(link, organization)
      if @current_user
        email_error = verify_invited_email_match(link, @current_user.email)
        return [ nil, false, email_error ] if email_error

        demo_error = verify_demo_organization_email(organization, @current_user.email, link)
        return [ nil, false, demo_error ] if demo_error

        return [ @current_user, false, nil ]
      end

      identity = resolve_clerk_identity
      if identity[:lookup_failed]
        return [
          nil,
          false,
          refused(
            :service_unavailable,
            code: "identity_service_unavailable",
            error: "Could not verify your sign-in right now. Please try again shortly.",
            audit_reason: "Clerk identity lookup failed during portal invite redemption",
            organization_id: link.organization_id,
            tax_client_id: link.tax_client_id
          )
        ]
      end

      email = identity[:email]
      if email.blank?
        return [
          nil,
          false,
          refused(
            :unprocessable_content,
            code: "verified_email_required",
            error: "A verified email address is required to activate your Tax Client Portal account.",
            audit_reason: "Unbound Clerk account lacked a verified email address",
            organization_id: link.organization_id,
            tax_client_id: link.tax_client_id
          )
        ]
      end

      email_error = verify_invited_email_match(link, email)
      return [ nil, false, email_error ] if email_error

      demo_error = verify_demo_organization_email(organization, email, link)
      return [ nil, false, demo_error ] if demo_error

      # Never auto-link by email: if another User already holds this email, refuse cleanly.
      if User.where("lower(email) = ?", email.downcase).exists?
        return [
          nil,
          false,
          refused(
            :conflict,
            code: "email_already_in_use",
            error: "An account with this email already exists. Sign in with your existing account or contact your tax firm.",
            audit_reason: "Refused auto-linking portal invite to an existing user by email",
            organization_id: link.organization_id,
            tax_client_id: link.tax_client_id
          )
        ]
      end

      name = identity[:name].presence || email.split("@", 2).first.presence || "Tax Client"
      user = User.create!(
        organization_id: link.organization_id,
        company_id: nil,
        role: :tax_client,
        clerk_id: @clerk_user_id,
        email: email,
        name: name,
        active: true,
        invitation_status: "accepted"
      )
      [ user, true, nil ]
    end

    def resolve_clerk_identity
      if @clerk.configured?
        clerk_user = @clerk.fetch_user(@clerk_user_id)
        if clerk_user.is_a?(Hash)
          summary = ClerkInvitationService.email_summary(clerk_user)
          email = summary[:primary_verified] ? summary[:primary_email].to_s.strip.downcase.presence : nil
          name = clerk_user.values_at("first_name", "last_name").compact_blank.join(" ").presence
          return { email: email, name: name, lookup_failed: false }
        end
        return { email: nil, name: nil, lookup_failed: true }
      end

      return { email: nil, name: nil, lookup_failed: false } if Rails.env.production?

      # Never fall back to link.invited_email: require an explicit email claim from the
      # verified token outside production when Clerk's backend API is unconfigured.
      fallback_email = @token_payload["email"].to_s.strip.downcase.presence
      fallback_name = @token_payload["name"].to_s.strip.presence
      { email: fallback_email, name: fallback_name, lookup_failed: false }
    end

    def append_redemption_audit!(link:, user:, created_user:)
      TaxAuditLog.append!(
        organization_id: link.organization_id,
        actor_type: "tax_client",
        actor_user_id: user.id,
        event_category: "mutation",
        action: "tax_portal_invitations#redeem",
        outcome: "success",
        http_status: 200,
        resource_type: "TaxClientAccountLink",
        resource_id: link.id.to_s,
        tax_client_id: link.tax_client_id,
        ip_address: @request.remote_ip,
        user_agent: @request.user_agent,
        request_id: @request.request_id,
        metadata: {
          relationship: link.relationship,
          authorization_basis: link.authorization_basis,
          created_tax_client_user: created_user
        }.compact
      )
    rescue ActiveRecord::StatementInvalid => error
      raise TaxAuditLog::AppendFailed, error.message
    end

    def audit_append_statement_error?(error)
      error.message.include?("tax_audit_log_append") || error.message.include?("tax_audit_logs")
    end

    def verify_invited_email_match(link, email)
      expected = link.invited_email.to_s.strip.downcase
      return nil if expected.blank?

      actual = email.to_s.strip.downcase
      return nil if actual.present? && ActiveSupport::SecurityUtils.secure_compare(actual, expected)

      refused(
        :forbidden,
        code: "invite_email_mismatch",
        error: "This portal invitation was sent to a different email address. Sign in with the invited email address or ask your tax firm for a new invitation.",
        audit_reason: "Signed-in email did not match portal invitation email",
        organization_id: link.organization_id,
        tax_client_id: link.tax_client_id
      )
    end

    def verify_demo_organization_email(organization, email, link)
      return nil unless organization.demo?
      return nil if DemoOutbound.permit?(organization: organization, email: email, channel: "tax_portal_invite_redeem")

      refused(
        :forbidden,
        code: "demo_recipient_not_allowed",
        error: DemoOutbound.refused_message(organization: organization),
        audit_reason: "Demo organization refused portal invite redemption for unlisted email",
        organization_id: link.organization_id,
        tax_client_id: link.tax_client_id
      )
    end

    def duplicate_active_link?(link, user)
      TaxClientAccountLink.active
        .where(organization_id: link.organization_id, tax_client_id: link.tax_client_id, user_id: user.id)
        .exists?
    end

    def client_portal_switch_active?(organization_id)
      sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
        OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        Integer(organization_id)
      ])
      ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
    end

    def serialize_link(link, organization)
      {
        id: link.id,
        organization_id: link.organization_id,
        organization_name: organization.name,
        portal_host_label: organization.portal_host_label,
        portal_url: TaxPortalOriginRegistry.portal_origin(organization.portal_host_label),
        tax_client_id: link.tax_client_id,
        relationship: link.relationship,
        authorization_basis: link.authorization_basis,
        notification_preference: link.notification_preference,
        accepted_at: link.accepted_at&.iso8601
      }
    end

    # The token's invitation was replaced by a newer one that can be used
    # right now, in a firm whose portal is on: a 404 like any other dead
    # link, with a code so the page can point to the newest email. Anything
    # else keeps the generic denial.
    def replaced_or(denial, digest)
      organization_id = TaxClientAccountLink.replaced_invite_organization_id(digest, organization_id: @portal_origin_organization_id)
      return denial unless organization_id && Organization.find_by(id: organization_id)&.active? &&
        client_portal_switch_active?(organization_id)

      replaced(organization_id)
    rescue ActiveRecord::StatementInvalid => error
      raise TaxAuditLog::AppendFailed, error.message if audit_append_statement_error?(error)

      raise
    end

    def replaced(organization_id)
      Result.new(
        ok: false,
        status: :not_found,
        payload: { error: "This invitation was replaced by a newer one", code: "portal_invite_replaced" },
        error_code: "portal_invite_replaced",
        audit_reason: "Invite token was replaced by a newer invitation",
        organization_id: organization_id,
        tax_client_id: nil
      )
    end

    def not_found(reason, organization_id: nil, tax_client_id: nil)
      Result.new(
        ok: false,
        status: :not_found,
        payload: { error: "Not found" },
        error_code: nil,
        audit_reason: reason,
        organization_id: organization_id,
        tax_client_id: tax_client_id
      )
    end

    def refused(status, code:, error:, audit_reason:, organization_id: nil, tax_client_id: nil)
      Result.new(
        ok: false,
        status: status,
        payload: { error: error, code: code },
        error_code: code,
        audit_reason: audit_reason,
        organization_id: organization_id,
        tax_client_id: tax_client_id
      )
    end
  end
end
