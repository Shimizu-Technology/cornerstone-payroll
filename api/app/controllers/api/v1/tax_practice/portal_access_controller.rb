# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Staff Portal Access for one Tax client (#985, p3.04): Tax admins only
      # (tax_role admin; a Tax employee gets a logged 403).
      #
      # - index lists every invited, active and revoked link, never
      #   invite_token_digest.
      # - invitations creates a single-use invitation (see
      #   TaxPortal::StaffPortalAccessService for what each authorization basis
      #   needs). The raw token and invite URL are in that 201 response only;
      #   the database keeps the token's SHA-256 digest and the audit entry
      #   neither the token nor the email.
      # - revoke takes effect at once: the link's next portal request is a 404.
      # - While org.tax_practice.client_portal is off, invitations are a logged
      #   403 tax_portal_disabled, so nothing new is sent while the portal is
      #   dark; listing and revoking stay available so admins can always see
      #   and end access.
      # - invitations also emails the invitation in the background
      #   (TaxPortal::InviteBatch.start_single!, the bulk invites' job) when
      #   the firm's client email can go out, and says so in email. A self
      #   invitation replaces the client's expired one in place.
      # - index and invitations include email_hold ({ held, released, reason }
      #   from TaxPortal::EmailHold, #1313), so staff can see when the firm's
      #   client emails are on hold. It names no address and not the raw
      #   configuration.
      #
      # - An invitation citing the consent a client signed when they asked to
      #   share (TaxPortalShareRequest) goes to the address they gave and
      #   closes that request; another address is refused.
      #
      # Every response is Cache-Control: private, no-store.
      class PortalAccessController < BaseController
        before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_tax_admin!
        before_action :set_client
        before_action :set_link, only: :revoke
        before_action :require_client_portal!, only: :invitations

        PERMITTED = %i[
          relationship authorization_basis invited_email authority_document_id tax_return_consent_id authorization_notes
          notification_preference expires_in_days
        ].freeze

        # GET /api/v1/tax_practice/clients/:client_id/portal_access
        def index
          links = TaxClientAccountLink.uncached { links_scope.order(:id).to_a }
          tax_audit("read", resource_type: "TaxClientAccountLink", metadata: { result_count: links.size })
          render json: { links: links.map { |link| summary(link) }, email_hold: email_hold_status }
        end

        # POST /api/v1/tax_practice/clients/:client_id/portal_access/invitations
        # { invitation: { relationship, invited_email, authorization_basis
        #   (non-self), authority_document_id, tax_return_consent_id,
        #   authorization_notes, notification_preference, expires_in_days } }
        def invitations
          body = params[:invitation]
          unless body.respond_to?(:key?)
            return refuse_invite(::TaxPortal::StaffPortalAccessService::Refusal.new(status: :unprocessable_content,
              code: "portal_invite_invalid", error: "Send an invitation object", fields: nil))
          end

          invitation = nil
          refusal = nil
          TaxClientAccountLink.transaction do
            result = ::TaxPortal::StaffPortalAccessService.new(organization: tax_organization, tax_client: @client,
              actor: current_user).invite(body.permit(*PERMITTED).to_h.symbolize_keys, replace: :expired)
            if result.is_a?(::TaxPortal::StaffPortalAccessService::Refusal)
              refusal = result
              raise ActiveRecord::Rollback
            end

            invitation = result
            answered = close_share_request!(invitation.link)
            record_tax_audit!("mutation", resource: invitation.link, metadata: audit_terms(invitation.link)
              .merge(invited: true, share_request_id: answered&.id).compact)
          end
          # Logged after the rollback, so the refusal's entry stays.
          return refuse_invite(refusal) if refusal

          render json: {
            link: summary(invitation.link),
            invite_token: invitation.raw_token,
            invite_url: ::TaxPortal::StaffPortalAccessService.invite_url(tax_organization, invitation.raw_token),
            email_hold: email_hold_status,
            email: queue_invite_email(invitation)
          }, status: :created
        end

        # POST /api/v1/tax_practice/clients/:client_id/portal_access/:id/revoke
        # { reason (optional) }. A link already revoked (including
        # concurrently) is a logged 409.
        def revoke
          reason = params[:reason]
          unless reason.nil? || (reason.is_a?(String) && reason.strip.length <= 500)
            return render_tax_refused(code: "portal_link_invalid", error: "reason must be text up to 500 characters",
              resource_type: "TaxClientAccountLink", metadata: { invalid_fields: %w[revocation_reason] })
          end

          TaxClientAccountLink.transaction do
            @link.lock!
            if @link.revoked?
              record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: @link,
                reason: "Account link is already revoked", metadata: { code: "portal_link_already_revoked" })
              render json: { error: "This account link is already revoked.", code: "portal_link_already_revoked" }, status: :conflict
              next
            end

            @link.revoke!(actor: current_user, reason: reason)
            record_tax_audit!("mutation", resource: @link, metadata: audit_terms(@link).merge(revoked: true))
          end
          return if performed?

          render json: { link: summary(@link) }
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "portal_link_invalid", record: @link)
        end

        private

        # Emails the new invitation in the background, through the same job
        # as bulk invites (TaxPortal::InviteBatch.start_single!), when the
        # firm's client email can go out: { status: queued, batch_id }, or
        # { status: not_sent, code } naming why it can't (staff then send the
        # link themselves).
        def queue_invite_email(invitation)
          ::TaxPortal::InviteBatch.ensure_ready!(tax_organization)
          batch = ::TaxPortal::InviteBatch.start_single!(organization: tax_organization, actor: current_user,
            link: invitation.link, raw_token: invitation.raw_token)
          { status: "queued", batch_id: batch.id }
        rescue ::TaxPortal::InviteBatch::Refused => error
          { status: "not_sent", code: error.code }
        rescue StandardError => error
          PayrollTelemetry.log(:error, "tax_portal_invite_email_queue_failed", organization_id: tax_organization.id,
            error_class: error.class.name)
          { status: "not_sent", code: "queue_failed" }
        end

        # The client's own request to share with someone, answered by an
        # invitation that cites the consent they signed for it.
        def close_share_request!(link)
          return unless link.tax_return_consent_id

          request = TaxPortalShareRequest.for_organization(tax_organization)
            .where(tax_client_id: @client.id, tax_return_consent_id: link.tax_return_consent_id, status: "open").lock.first
          return unless request && request.email == link.invited_email

          request.close!("invited", actor: current_user, link: link)
          request
        end

        def email_hold_status
          ::TaxPortal::EmailHold.status_for(tax_organization).slice(:held, :released, :reason)
        end

        def require_client_portal!
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
            OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY, tax_organization.id
          ])
          return if ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true

          render_tax_denied(:forbidden, reason: "org.tax_practice.client_portal is off", code: "tax_portal_disabled")
        end

        def set_client
          @client = find_tax_record!(TaxClient, params[:client_id])
          @tax_audit_tax_client_id = @client&.id
        end

        def links_scope
          TaxClientAccountLink.for_organization(tax_organization).where(tax_client_id: @client.id)
        end

        def set_link
          id = tax_record_id(params[:id])
          @link = id && TaxClientAccountLink.uncached { links_scope.find_by(id: id) }
          return if @link

          render_tax_denied(:not_found, reason: "Account link not found for this client")
        end

        def summary(link)
          {
            id: link.id, tax_client_id: link.tax_client_id, relationship: link.relationship,
            authorization_basis: link.authorization_basis, status: link.status, invited_email: link.invited_email,
            notification_preference: link.notification_preference, authority_document_id: link.authority_document_id,
            tax_return_consent_id: link.tax_return_consent_id, authorization_notes: link.authorization_notes,
            user_id: link.user_id, invited_by_id: link.invited_by_id, invited_at: (link.last_invited_at || link.created_at).iso8601,
            invite_expires_at: link.invite_expires_at&.iso8601,
            invite_expired: link.invited? && (link.invite_expires_at.nil? || link.invite_expires_at <= Time.current),
            accepted_at: link.accepted_at&.iso8601, revoked_at: link.revoked_at&.iso8601, revoked_by_id: link.revoked_by_id,
            revocation_reason: link.revocation_reason
          }
        end

        # IDs and bases only: never the token, its digest or the email.
        def audit_terms(link)
          {
            relationship: link.relationship, basis: link.authorization_basis,
            authority_document_id: link.authority_document_id, tax_return_consent_id: link.tax_return_consent_id,
            invite_expires_at: link.invite_expires_at&.iso8601
          }.compact
        end

        def refuse_invite(refusal)
          http_status = Rack::Utils.status_code(refusal.status)
          record_tax_audit!("mutation", outcome: "denied", http_status: http_status, reason: refusal.log_reason || refusal.error,
            resource_type: "TaxClientAccountLink", metadata: { code: refusal.code, invalid_fields: refusal.fields }.compact)
          render json: { error: refusal.error, code: refusal.code }, status: refusal.status
        end
      end
    end
  end
end
