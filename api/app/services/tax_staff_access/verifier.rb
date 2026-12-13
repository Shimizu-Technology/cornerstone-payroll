# frozen_string_literal: true

module TaxStaffAccess
  # Authoritative server-to-server verifier for Cornerstone Tax shared staff
  # entrance (#866). Fails closed on every configuration, origin, issuer, MFA,
  # identity, feature-gate, session-fence, and explicit-grant check.
  class Verifier
    Result = Data.define(:status, :body)

    def initialize(token:, origin: nil, env: ENV, token_verifier: nil, clerk: nil)
      @token = token
      @origin = origin
      @env = env
      @token_verifier = token_verifier
      @clerk = clerk
    end

    def call
      origins = allowed_origins
      if origins.empty?
        return fail_result(
          :service_unavailable,
          "Tax staff allowed origins are not configured",
          "allowed_origins_not_configured"
        )
      end

      unless @token.is_a?(String) && @token.strip.present?
        return fail_result(:unauthorized, "Token is required", "token_missing")
      end

      unless @origin.is_a?(String) && @origin.strip.present?
        return fail_result(:forbidden, "Origin is required for Tax staff access", "origin_required")
      end

      normalized_origin = ClerkTokenVerifier.normalize_origin(@origin)
      if normalized_origin.nil? || TenantSubdomainRegistry.client_origin?(@origin) ||
          TaxPortalOriginRegistry.portal_origin?(@origin, env: @env) || !origins.include?(normalized_origin)
        return fail_result(:forbidden, "Origin is not allowed for Tax staff access", "origin_not_allowed")
      end

      verifier = @token_verifier || ClerkTokenVerifier.new(env: verifier_env)
      payload = verifier.verify(@token)
      unless payload.is_a?(Hash)
        return fail_result(:unauthorized, "Invalid or expired token", "invalid_token")
      end

      azp = payload["azp"]
      normalized_azp = ClerkTokenVerifier.normalize_origin(azp) if azp.is_a?(String)
      if normalized_azp.nil? || TenantSubdomainRegistry.client_origin?(azp) ||
          TaxPortalOriginRegistry.portal_origin?(azp, env: @env) || !origins.include?(normalized_azp)
        return fail_result(:forbidden, "Token origin is not allowed for Tax staff access", "origin_not_allowed")
      end

      if normalized_azp != normalized_origin
        return fail_result(:forbidden, "Token origin does not match request origin", "origin_not_allowed")
      end

      unless MfaPolicy.verified_second_factor?(payload)
        return Result.new(status: :forbidden, body: { authorized: false }.merge(MfaPolicy.denial_body(payload)))
      end

      clerk_id = payload["sub"]
      unless clerk_id.is_a?(String) && clerk_id.present? && !clerk_id.start_with?("pending_")
        return fail_result(:unauthorized, "Invalid Clerk identity", "invalid_identity")
      end

      verify_user_and_grant(clerk_id: clerk_id, payload: payload, issuer: payload["iss"].presence || verifier.clerk_issuer)
    end

    private

    def verify_user_and_grant(clerk_id:, payload:, issuer:)
      staging = StagingOutboundPolicy.staging?(@env)
      if staging && !StagingOutboundPolicy.bindings(@env).value?(clerk_id)
        return fail_result(:forbidden, "Staging access is restricted to named testers", "staging_tester_required")
      end

      TenantScope.as_system(reason: "Verify shared Payroll identity for Tax staff access") do
        User.uncached do
          user = User.includes(:organization).find_by(clerk_id: clerk_id)
          unless user
            if staging
              return fail_result(:forbidden, "Staging tester has not been explicitly bound", "staging_tester_required")
            end

            return fail_result(:forbidden, "This Clerk account is not linked to Payroll", "payroll_account_unbound")
          end

          unless StagingOutboundPolicy.tester?(user_id: user.id, email: user.email, id: clerk_id, env: @env)
            return fail_result(:forbidden, "Staging tester binding does not match", "staging_tester_required")
          end

          unless user.organization&.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)
            return fail_result(:forbidden, "Payroll account or organization is inactive", "account_inactive")
          end

          unless user.organization.tax_staff_shared_login_enabled?
            return fail_result(
              :forbidden,
              "Shared Tax staff login is not enabled for this organization",
              "feature_disabled"
            )
          end

          # Check explicit active grant before calling Clerk for the session fence
          # so ungranted or revoked users never trigger a Clerk API lookup.
          grant = TaxStaffAccessGrant.active.find_by(organization_id: user.organization_id, user_id: user.id)
          unless grant
            revoked = TaxStaffAccessGrant.revoked.exists?(organization_id: user.organization_id, user_id: user.id)
            code = revoked ? "tax_grant_revoked" : "tax_grant_missing"
            message = revoked ? "Tax staff access grant has been revoked" : "No active Tax staff access grant found"
            return fail_result(:forbidden, message, code)
          end

          # Defense in depth for a grant that predates a role's ineligibility (or
          # a role changed after the grant): these logins never enter Tax, and
          # never trigger a Clerk session lookup.
          if GrantService::INELIGIBLE_USER_ROLES.include?(user.role)
            return fail_result(:forbidden, "This account type is not eligible for Tax staff access", "role_not_eligible")
          end

          if SharedIdentity::SessionFence.fenced?(user, payload, clerk: @clerk)
            return Result.new(
              status: :unauthorized,
              body: { authorized: false }.merge(SharedIdentity::SessionFence::SIGN_IN_AGAIN)
            )
          end

          if W4AssistedSigning.facilitator_session_fenced?(user: user, claims: payload)
            return fail_result(
              :unauthorized,
              "Your Payroll session ended for an assisted W-4 handoff. Sign in again.",
              "session_revoked"
            )
          end

          Result.new(
            status: :ok,
            body: {
              authorized: true,
              issuer: issuer,
              clerk_id: user.clerk_id,
              payroll_user_id: user.id,
              organization_id: user.organization_id,
              grant_id: grant.id,
              tax_role: grant.tax_role,
              tax_user_id: grant.tax_user_id,
              email: user.email,
              name: user.name,
              mfa_verified: true
            }
          )
        end
      end
    rescue StagingOutboundPolicy::ConfigurationError
      fail_result(:forbidden, "Staging access is restricted to named testers", "staging_tester_required")
    end

    def allowed_origins
      @env["TAX_STAFF_ALLOWED_ORIGINS"].to_s.split(",").filter_map do |raw|
        normalized = ClerkTokenVerifier.normalize_origin(raw)
        next if normalized.nil? || TenantSubdomainRegistry.client_origin?(normalized) ||
          TaxPortalOriginRegistry.portal_origin?(normalized, env: @env)

        normalized
      end.uniq
    end

    # Exclude CLERK_AUTHORIZED_PARTIES from the inner verifier so signature,
    # issuer, exp, nbf, and aud are validated first, and origin/azp enforcement
    # runs explicitly against TAX_STAFF_ALLOWED_ORIGINS with an explicit 403.
    def verifier_env
      @env.to_h.except("CLERK_AUTHORIZED_PARTIES")
    end

    def fail_result(status, error, code)
      Result.new(status: status, body: { authorized: false, error: error, code: code })
    end
  end
end
