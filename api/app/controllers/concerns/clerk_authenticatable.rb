# frozen_string_literal: true

# Clerk JWT authentication concern.
# Verifies Bearer tokens using Clerk's JWKS endpoint.
# Following the pattern from Brain Dump / CLERK_AUTH_SETUP_GUIDE.md
module ClerkAuthenticatable
  extend ActiveSupport::Concern

  include MfaEnforceable

  included do
    before_action :authenticate_user!, :enforce_mfa!, unless: :auth_disabled?
    before_action :enforce_tax_client_route_allowlist!
  end

  private

  def authenticate_user!
    token = extract_token
    unless token
      render json: { error: "Authorization header missing" }, status: :unauthorized
      return
    end

    @clerk_token_payload = verify_clerk_token(token)
    unless @clerk_token_payload
      render json: { error: "Invalid or expired token" }, status: :unauthorized
      return
    end
    Current.clerk_impersonated = @clerk_token_payload.key?("act")
    if Current.clerk_impersonated
      @clerk_sign_in_as = Current.clerk_sign_in_as = ClerkSignInAs.from_claim(@clerk_token_payload["act"])
    end

    if TenantSubdomainRegistry.client_origin?(@clerk_token_payload["azp"]) && !allow_client_subdomain_token?
      return render json: { error: "This sign-in is limited to the employee portal" }, status: :forbidden
    end

    portal_origin_token = TaxPortalOriginRegistry.portal_origin?(@clerk_token_payload["azp"])
    if portal_origin_token && !allow_tax_portal_origin_token?
      return render_tax_portal_origin_forbidden
    end

    clerk_id = @clerk_token_payload["sub"]
    unless clerk_id.is_a?(String) && clerk_id.present? && !clerk_id.start_with?("pending_")
      render json: { error: "Invalid Clerk identity" }, status: :unauthorized
      return
    end
    @current_user = User.find_by(clerk_id: clerk_id)

    if StagingOutboundPolicy.staging? && !StagingOutboundPolicy.bindings.value?(clerk_id)
      render json: { error: "Staging access is restricted to named testers" }, status: :forbidden
      return
    end

    if StagingOutboundPolicy.staging? && !@current_user
      render json: { error: "Staging tester has not been explicitly bound" }, status: :forbidden
      return
    end

    if !@current_user && WriteMaintenance.enabled?
      return render_write_maintenance("New Payroll sign-ins are paused during maintenance. Try again shortly using this same sign-in.")
    end

    # A support session (View As, or Clerk's Sign in as) never binds an
    # unbound login to an invitation: that would accept it and activate the
    # link as the person being helped. Every Payroll binding goes through
    # here (PayrollInvitation#bind_from_metadata): Tax Practice, the website
    # editor and cable tickets use this concern; the employee and Tax portals
    # only look a login up.
    return head :unauthorized if !@current_user && (view_as_requested? || Current.clerk_impersonated)

    unless @current_user || portal_origin_token
      denied_user = nil
      @current_user = PayrollInvitation.new.bind_from_metadata(clerk_id, request: request, azp: @clerk_token_payload["azp"]) do |candidate|
        denied_user = candidate if mfa_verification_required_for?(candidate)
        !denied_user
      end
      return deny_mfa!(denied_user) if denied_user
    end
    unless @current_user
      render json: { error: "This Clerk account is not linked to Payroll. Use your invitation or contact your administrator.",
                    code: "payroll_account_unbound" }, status: :unauthorized
      return
    end

    unless StagingOutboundPolicy.tester?(user_id: @current_user.id, email: @current_user.email, id: clerk_id)
      @current_user = nil
      render json: { error: "Staging tester binding does not match" }, status: :forbidden
      return
    end

    if portal_origin_token && !tax_portal_origin_permitted_for?(@current_user, @clerk_token_payload["azp"])
      denied_user = @current_user
      @current_user = nil
      record_tax_client_security_denial(
        denied_user,
        action: "authentication#portal_origin_forbidden",
        http_status: 403,
        reason: "Portal origin token is not permitted for this user or organization",
        code: "tax_portal_origin_forbidden"
      )
      return render_tax_portal_origin_forbidden
    end

    unless @current_user.payroll_access_allowed?
      if allow_tax_portal_only_auth_access? && @current_user.active? &&
          TaxClientAccountLink.active_links_for_user(@current_user.id).any?
        @tax_portal_only_auth_session = true
      else
        @current_user = nil
        return render json: { error: "Account inactive" }, status: :unauthorized
      end
    end

    # Sessions created at or before users.deactivated_at + skew allowance stay
    # refused for portal_employee, tax_only, tax_client, and time_supervisor
    # identities (M4-2, Tax staff #866, #874, #982), and for a demo's own client
    # logins, whose sessions end when their address leaves the demo's list (DemoAccess).
    # Portal-origin and tax-portal-only sessions enforce SessionFence unconditionally (#983).
    # TaxStaffAccess::Verifier independently enforces SharedIdentity::SessionFence
    # for all granted staff roles on Tax verification.
    if (portal_origin_token || @tax_portal_only_auth_session || SharedIdentity::SessionFence.enforced_for?(@current_user)) &&
        SharedIdentity::SessionFence.fenced?(@current_user, @clerk_token_payload)
      fenced_user = @current_user
      @current_user = nil
      return render_session_fenced(fenced_user)
    end

    # A facilitator's bound Clerk session is fenced immediately once an
    # assisted in-person W-4 handoff begins redemption, so any already-issued
    # manager JWT in an open tab is refused before token expiry (W4-4b).
    if W4AssistedSigning.facilitator_session_fenced?(user: @current_user, claims: @clerk_token_payload)
      fenced_user = @current_user
      @current_user = nil
      render_facilitator_session_fenced(fenced_user)
    end
  end

  # The 401 for a session fenced by a deactivation. A surface with its own
  # audit sink (Tax Practice) overrides it to record the refusal there.
  # tax_client refusals always route to tax_audit_logs.
  def render_session_fenced(user)
    record_tax_client_security_denial(
      user,
      action: "authentication#session_fenced",
      http_status: 401,
      reason: "Session predates the login's reactivation",
      code: SharedIdentity::SessionFence::SIGN_IN_AGAIN.fetch(:code)
    )
    render json: SharedIdentity::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
  end

  # The 401 for a facilitator session fenced by an assisted W-4 handoff.
  def render_facilitator_session_fenced(user)
    record_tax_client_security_denial(
      user,
      action: "authentication#facilitator_session_fenced",
      http_status: 401,
      reason: "Session ended for an assisted W-4 handoff",
      code: "session_revoked"
    )
    render json: { error: "Your Payroll session ended for an assisted W-4 handoff. Sign in again.", code: "session_revoked" }, status: :unauthorized
  end

  def render_tax_portal_origin_forbidden
    render json: { error: "This sign-in is limited to the Tax Client Portal", code: "tax_portal_origin_forbidden" }, status: :forbidden
  end

  # Default-deny route allowlist for tax_client logins (#982): permitted only
  # on /api/v1/tax_portal/* and /api/v1/auth/me.
  def enforce_tax_client_route_allowlist!
    user = current_user
    return unless user.is_a?(User) && user.tax_client?
    return if allow_tax_client_route?

    render_tax_client_route_forbidden(user)
  end

  def render_tax_client_route_forbidden(user)
    record_tax_client_security_denial(
      user,
      action: "#{controller_path}##{action_name}",
      http_status: 403,
      reason: "Tax client accounts are restricted to Tax Client Portal routes and /api/v1/auth/me",
      code: "tax_client_route_forbidden"
    )
    render json: { error: "Tax client accounts cannot access this route", code: "tax_client_route_forbidden" }, status: :forbidden
  end

  def record_tax_client_security_denial(user, action:, http_status:, reason:, code:)
    return unless user.is_a?(User) && user.tax_client?

    TaxAuditLog.append!(
      organization_id: user.organization_id,
      actor_type: "tax_client",
      actor_user_id: user.id,
      event_category: "security",
      action: action,
      outcome: "denied",
      http_status: http_status,
      resource_type: "User",
      resource_id: user.id.to_s,
      reason: reason,
      ip_address: request.remote_ip,
      user_agent: request.user_agent,
      request_id: request.request_id,
      metadata: { code: code, path: request.path }
    )
  rescue ActiveRecord::ActiveRecordError, TaxAuditLog::AppendFailed => error
    Rails.logger.warn("[TaxClientSecurity] Failed to record denial for user=#{user.id} code=#{code}: #{error.message}")
  end

  def allow_client_subdomain_token?
    false
  end

  def allow_tax_portal_origin_token?
    false
  end

  def allow_tax_portal_only_auth_access?
    false
  end

  def mfa_policy_surface
    return :tax_portal if @tax_portal_only_auth_session
    return :tax_portal if @clerk_token_payload && TaxPortalOriginRegistry.portal_origin?(@clerk_token_payload["azp"])

    nil
  end

  # Permits a Tax Client Portal origin token for:
  # 1. standalone tax_client logins belonging to that portal host's organization, OR
  # 2. any active user (standalone tax_client or dual-role Payroll user) holding an
  #    active TaxClientAccountLink in that portal host's organization (#983).
  def tax_portal_origin_permitted_for?(user, azp)
    return false unless user.is_a?(User) && user.active?

    origin_org_id = TaxPortalOriginRegistry.enabled_origin_organization_id(azp)
    return false unless origin_org_id.present?
    return true if user.tax_client? && origin_org_id == user.organization_id

    TaxClientAccountLink.active_link_for_user_in_organization?(user_id: user.id, organization_id: origin_org_id)
  end

  def allow_tax_client_route?
    false
  end

  def extract_token
    header = request.headers["Authorization"]
    return nil unless header&.start_with?("Bearer ")
    header.split(" ").last
  end

  def verify_clerk_token(token)
    clerk_token_verifier.verify(token)
  end

  def clerk_token_verifier
    @clerk_token_verifier ||= ClerkTokenVerifier.new
  end

  def current_user
    @current_user
  end
end
