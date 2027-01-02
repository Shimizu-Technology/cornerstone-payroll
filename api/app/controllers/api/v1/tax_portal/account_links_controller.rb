# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Account links on the acting link's taxpayer profile (#985, p3.04).
      #
      # - A link that manages links (TaxPortal::ActingLinkAuthority: the
      #   taxpayer's self link, or an entity officer of a business client)
      #   lists the profile's invited, active and revoked links (masked
      #   emails, never invite_token_digest) and revokes non-self links other
      #   than its own. Every other link sees only itself. Each link says
      #   whether its person can see these taxes now (access).
      # - Refusals are logged 403s: portal_view_only_link (form_8821,
      #   sec_7216_disclosure_consent), portal_authority_insufficient,
      #   portal_self_link_admin_only, portal_own_link_admin_only. A Tax admin
      #   revokes those from Staff Portal Access.
      #
      # - index also lists the people the taxpayer asked to share with and the
      #   firm hasn't answered, or decided not to invite (TaxPortalShareRequest).
      #   Only a link with the taxpayer's own authority gets them.
      #
      # The portal scope reads active links only and may update just the
      # acting link's notification_preference (a trigger-guarded UPDATE,
      # #984): it can't activate, revoke or re-point a link directly. A
      # revocation happens only through after_portal_scope, once the acting
      # link's authority check has passed. The authority check
      # runs in the portal scope; only an allowed listing or revocation then
      # runs in the Tax system scope, pinned to the link's organization and
      # client (TaxPortalLinkSystemStep), and a revocation is audited in its
      # transaction.
      class AccountLinksController < BaseController
        include TaxPortalLinkSystemStep

        MAX_SHARE_REQUESTS = 50

        before_action :load_acting_profile

        # GET /api/v1/tax_portal/account_links
        def index
          requests = share_requests
          unless @authority.manage_links_decision.allowed?
            own = TaxClientAccountLink.uncached { profile_links.find_by(id: current_portal_link.id) }
            tax_audit("read", resource_type: "TaxClientAccountLink", metadata: { result_count: own ? 1 : 0,
              link_id: current_portal_link.id, own_link_only: true })
            return render json: { can_manage_links: false, links: link_summaries([ own ].compact),
              share_requests: requests }
          end

          after_portal_scope do
            links = TaxClientAccountLink.uncached do
              profile_links.order(:id).limit(::TaxPortal::LinkManagementService::MAX_LINKS).to_a
            end
            record_tax_audit!("read", resource_type: "TaxClientAccountLink", metadata: { result_count: links.size,
              link_id: current_portal_link.id })
            render json: { can_manage_links: true, links: link_summaries(links), share_requests: requests }
          end
        end

        # POST /api/v1/tax_portal/account_links/:id/revoke { reason (optional) }
        # Takes effect at once: the revoked link's next portal request is a
        # 404. A link already revoked (including concurrently) is a logged 409.
        def revoke
          decision = @authority.manage_links_decision
          return deny(decision) unless decision.allowed?

          reason = params[:reason]
          unless reason.nil? || (reason.is_a?(String) && reason.strip.length <= 500)
            return refuse(:unprocessable_content, nil, code: "portal_link_invalid", error: "reason must be text up to 500 characters")
          end

          target_id = portal_record_id(params[:id])
          after_portal_scope { revoke_link(target_id, reason) }
        end

        private

        def load_acting_profile
          @tax_client = TaxClient.find_by(id: current_portal_link.tax_client_id,
            organization_id: current_portal_link.organization_id, archived_at: nil, system_kind: nil)
          return render_tax_denied(:not_found, reason: "Tax client profile not found") unless @tax_client

          @authority = ::TaxPortal::ActingLinkAuthority.new(link: current_portal_link, tax_client: @tax_client)
        end

        # Read in the portal scope, whose policy holds the same authority rule.
        # An invited person is already in the list of links, except for a joint
        # return spouse, who sees only their own link.
        def share_requests
          return [] unless @authority.taxpayer_decision.allowed?

          statuses = @authority.manage_links_decision.allowed? ? %w[open dismissed] : %w[open invited dismissed]
          TaxPortalShareRequest.where(organization_id: current_portal_link.organization_id, status: statuses,
            tax_client_id: current_portal_link.tax_client_id)
            .joins(:tax_return_consent).merge(TaxReturnConsent.active_at(Time.current))
            .order(created_at: :desc, id: :desc).limit(MAX_SHARE_REQUESTS).map do |request|
              { id: request.id, person_name: request.person_name, email: request.email, relationship: request.relationship,
                status: request.status == "open" ? "waiting" : request.status, consent_id: request.tax_return_consent_id,
                requested_at: request.created_at.iso8601 }
            end
        end

        def profile_links
          ::TaxPortal::LinkManagementService.links_for(current_portal_link)
        end

        def revoke_link(target_id, reason)
          target = target_id && TaxClientAccountLink.uncached { profile_links.find_by(id: target_id) }
          return render_tax_denied(:not_found, reason: "Account link not found for this profile") unless target

          decision = @authority.link_revocation_decision(target)
          return deny(decision, target) unless decision.allowed?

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

          render json: { link: link_summaries([ target ]).first }
        rescue ActiveRecord::RecordInvalid
          refuse(:unprocessable_content, target, code: "portal_link_invalid", error: "Validation failed")
        end

        def link_summaries(links)
          ::TaxPortal::LinkManagementService.portal_summaries(links, acting_link: current_portal_link, authority: @authority)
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
          attributes = target ? { resource: target } : { resource_type: "TaxClientAccountLink" }
          record_tax_audit!("mutation", outcome: "denied", http_status: Rack::Utils.status_code(status), reason: error,
            **attributes, metadata: { code: code, link_id: current_portal_link.id })
          render json: { error: error, code: code }, status: status
        end
      end
    end
  end
end
