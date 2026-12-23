# frozen_string_literal: true

module ApplicationCable
  class Connection < ActionCable::Connection::Base
    # Revocation identity is stable when a user changes clients or loses access.
    # Company scope remains separately authenticated by the one-time ticket.
    identified_by :current_user
    attr_accessor :current_company, :current_session_ref_sha256, :connected_at

    def connect
      self.connected_at = Time.current
      self.current_user = find_verified_user
      self.current_session_ref_sha256 = auth_disabled? ? nil : cable_ticket_payload&.dig("session_ref_sha256")
      self.current_company = resolve_company
    end

    private

    def find_verified_user
      if auth_disabled?
        preferred = User.includes(:organization).where(role: %w[super_admin admin org_admin]).find(&:payroll_access_allowed?)
        return preferred || User.where.not(role: :website_editor).includes(:organization).find(&:payroll_access_allowed?) || reject_unauthorized_connection
      end

      payload = cable_ticket_payload
      user = User.find_by(id: payload&.dig("user_id"))
      reject_unauthorized_connection unless user&.payroll_access_allowed?
      reject_unauthorized_connection if user.tax_client? || user.website_editor?
      reject_unauthorized_connection unless StagingOutboundPolicy.tester?(user_id: user.id, email: user.email, id: user.clerk_id)

      session_ref_sha256 = payload&.dig("session_ref_sha256")
      if session_ref_sha256.present?
        if W4AssistedSigning.facilitator_session_digest_fenced?(user_id: user.id, session_ref_sha256: session_ref_sha256)
          reject_unauthorized_connection
        end
      elsif W4AssistedSigning.facilitator_fenced_since?(
          user_id: user.id,
          since: payload&.dig("issued_at") || connected_at
        )
        reject_unauthorized_connection
      end

      if MfaPolicy.required_for?(user: user) && !payload["mfa_verified"]
        MfaPolicy.record_denial!(
          user: user, source: "action_cable", subject_name: user.name,
          request_id: request.request_id, ip_address: request.remote_ip, user_agent: request.user_agent
        )
        reject_unauthorized_connection
      end

      user
    end

    def resolve_company
      company_id = cable_ticket_payload&.dig("company_id")
      company_id ||= current_user.company_id

      reject_unauthorized_connection unless current_user.payroll_access_allowed?
      reject_unauthorized_connection unless current_user.can_access_company?(company_id)

      Company.find(company_id)
    end

    def cable_ticket_payload
      @cable_ticket_payload ||= CableTicketService.consume(request.params[:ticket])
    end

    def auth_disabled?
      return false if Rails.env.production?

      ENV["AUTH_ENABLED"] != "true"
    end
  end
end
