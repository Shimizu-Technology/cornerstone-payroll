# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Clients who asked, in the Tax Client Portal, to share their profile
      # with someone (p2.57, TaxPortalShareRequest), waiting for the firm.
      #
      # - index lists the requests still waiting, for every Tax staff role:
      #   the whole organization's, or one client's with client_id. The
      #   person's email is there for Tax admins only, who send invitations.
      # - dismiss closes one without inviting anyone (Tax admins). The client's
      #   signed consent is theirs and stays as it is.
      #
      # Inviting is PortalAccessController#invitations, which closes the
      # request. The audit log gets IDs only.
      class PortalShareRequestsController < BaseController
        MAX_REQUESTS = 200

        before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_tax_admin!, only: :dismiss

        # GET /api/v1/tax_practice/portal_share_requests?client_id=
        def index
          scope = TaxPortalShareRequest.for_organization(tax_organization).waiting_at(Time.current)
            .joins(:tax_client).merge(TaxClient.where(archived_at: nil))
          if params[:client_id].present?
            client = find_tax_record!(TaxClient, params[:client_id])
            return unless client

            @tax_audit_tax_client_id = client.id
            scope = scope.where(tax_client_id: client.id)
          end

          requests = scope.includes(:tax_client, :tax_return_consent).order(:created_at, :id).limit(MAX_REQUESTS).to_a
          tax_audit("read", resource_type: "TaxPortalShareRequest", metadata: { result_count: requests.size })
          render json: { share_requests: requests.map { |request| row(request) }, can_invite: current_tax_grant.admin? }
        end

        # POST /api/v1/tax_practice/portal_share_requests/:id/dismiss
        def dismiss
          request = find_tax_record!(TaxPortalShareRequest, params[:id])
          return unless request

          @tax_audit_tax_client_id = request.tax_client_id
          TaxPortalShareRequest.transaction do
            request.lock!
            unless request.status == "open"
              render_tax_refused(code: "share_request_closed", error: "This request was already answered. Reload the page.",
                record: request)
              next
            end

            request.close!("dismissed", actor: current_user)
            record_tax_audit!("mutation", resource: request, metadata: { dismissed: true,
              tax_return_consent_id: request.tax_return_consent_id })
          end
          return if performed?

          render json: { share_request: { id: request.id, status: request.status } }
        end

        private

        def row(request)
          consent = request.tax_return_consent
          {
            id: request.id, tax_client_id: request.tax_client_id, client_name: request.tax_client.display_name,
            person_name: request.person_name, email: (request.email if current_tax_grant.admin?),
            relationship: request.relationship, link_relationship: request.link_relationship,
            tax_return_consent_id: consent.id, tax_year: consent.tax_year, consent_expires_at: consent.expires_at.iso8601,
            requested_at: request.created_at.iso8601
          }
        end
      end
    end
  end
end
