# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Account links on the acting link's taxpayer profile (#985, p3.04).
      #
      # - Every active link lists the profile's invited, active and revoked
      #   links (masked emails, never invite_token_digest) with
      #   can_manage_links and a per-link can_revoke.
      # - Revoking follows TaxPortal::ActingLinkAuthority: the taxpayer's self
      #   link, or an entity officer of a business client, revokes non-self
      #   links. form_8821 and sec_7216_disclosure_consent links get a logged
      #   403 portal_view_only_link, other bases 403
      #   portal_authority_insufficient, and a self link (the acting one
      #   included) 403 portal_self_link_admin_only, so a taxpayer never locks
      #   themselves out; a Tax admin revokes it from Staff Portal Access.
      #
      # The portal scope holds SELECT only on account links (so a compromised
      # portal request can't activate a pending link), so the action runs as
      # the Tax system scope pinned to the link's organization and client
      # (ActingLinkAuthority.within), after the acting link and its authority
      # are checked, and the revocation is audited in its transaction.
      class AccountLinksController < BaseController
        before_action :load_acting_profile

        # GET /api/v1/tax_portal/account_links
        def index
          links = TaxClientAccountLink.uncached do
            ::TaxPortal::LinkManagementService.links_for(current_portal_link).order(:id)
              .limit(::TaxPortal::LinkManagementService::MAX_LINKS).to_a
          end
          tax_audit("read", resource_type: "TaxClientAccountLink", metadata: { result_count: links.size,
            link_id: current_portal_link.id })
          render json: {
            can_manage_links: @authority.manage_links_decision.allowed?,
            links: links.map { |link| link_summary(link) }
          }
        end

        # POST /api/v1/tax_portal/account_links/:id/revoke { reason (optional) }
        # Takes effect at once: the revoked link's next portal request is a
        # 404. A link already revoked (including concurrently) is a logged 409.
        def revoke
          decision = @authority.manage_links_decision
          return deny(decision) unless decision.allowed?

          target_id = portal_record_id(params[:id])
          target = target_id && TaxClientAccountLink.uncached do
            ::TaxPortal::LinkManagementService.links_for(current_portal_link).find_by(id: target_id)
          end
          return render_tax_denied(:not_found, reason: "Account link not found for this profile") unless target

          decision = @authority.link_revocation_decision(target)
          return deny(decision, target) unless decision.allowed?

          reason = params[:reason]
          unless reason.nil? || (reason.is_a?(String) && reason.strip.length <= 500)
            return refuse(:unprocessable_content, target, code: "portal_link_invalid", error: "reason must be text up to 500 characters")
          end

          TaxClientAccountLink.transaction do
            target.lock!
            if target.revoked?
              refuse(:conflict, target, code: "portal_link_already_revoked", error: "This account link is already revoked.")
              next
            end

            target.revoke!(actor: current_user, reason: reason)
            record_tax_audit!("mutation", resource: target, metadata: audit_terms(target).merge(revoked: true))
          end
          return if performed?

          render json: { link: link_summary(target) }
        rescue ActiveRecord::RecordInvalid
          refuse(:unprocessable_content, target, code: "portal_link_invalid", error: "Validation failed")
        end

        private

        def with_tax_portal_scope(&)
          ::TaxPortal::ActingLinkAuthority.within(current_portal_link, action: tax_audit_action, &)
        end

        def load_acting_profile
          @tax_client = TaxClient.find_by(id: current_portal_link.tax_client_id,
            organization_id: current_portal_link.organization_id, archived_at: nil, system_kind: nil)
          return render_tax_denied(:not_found, reason: "Tax client profile not found") unless @tax_client

          @authority = ::TaxPortal::ActingLinkAuthority.new(link: current_portal_link, tax_client: @tax_client)
        end

        def link_summary(link)
          ::TaxPortal::LinkManagementService.portal_summary(link, acting_link: current_portal_link, authority: @authority)
        end

        def audit_terms(target)
          {
            relationship: target.relationship, target_basis: target.authorization_basis,
            link_id: current_portal_link.id, acting_basis: @authority.basis
          }.compact
        end

        def deny(decision, target = nil)
          attributes = target ? { resource: target } : { resource_type: "TaxClientAccountLink" }
          render_tax_denied(:forbidden, reason: decision.reason, code: decision.code, **attributes,
            metadata: { link_id: current_portal_link.id, acting_basis: @authority.basis,
              target_relationship: target&.relationship }.compact)
        end

        def refuse(status, target, code:, error:)
          record_tax_audit!("mutation", outcome: "denied", http_status: Rack::Utils.status_code(status), reason: error,
            resource: target, metadata: { code: code, link_id: current_portal_link.id })
          render json: { error: error, code: code }, status: status
        end
      end
    end
  end
end
