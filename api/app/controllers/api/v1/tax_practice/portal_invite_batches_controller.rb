# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Portal invites at scale (TaxPortal::InviteBatch): Tax admins only.
      #
      # Choose clients one of two ways in preview and create:
      # - { tax_client_ids: [..] }: those clients (a selection or a page).
      # - { filter: { q, client_type, portal_status } }: every active client
      #   matching the Clients list's filters who has an email and no portal
      #   access yet.
      # resend_pending: true also replaces invitations still waiting.
      #
      # - preview: what a batch would do now (counts only); changes nothing.
      # - create: { request_key, ... } starts the batch (202) and the job
      #   sends it. The same request_key returns the same batch (200).
      #   Refused with 422 and a code while invites can't be emailed
      #   (tax_portal_disabled, email_held, email_not_configured,
      #   portal_address_missing), when another batch is running
      #   (already_running, 409), or with nothing to send.
      # - latest: the newest bulk batch of the last day, or null.
      # - show: a batch's progress and one page of per-client results,
      #   problems first ({ outcome, page }).
      #
      # Responses name clients and outcomes only: never an email address or a
      # token. Every response is Cache-Control: private, no-store.
      class PortalInviteBatchesController < BaseController
        before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_tax_admin!

        # POST /api/v1/tax_practice/portal_invite_batches/preview
        def preview
          selection = read_selection
          return unless selection

          counts = ::TaxPortal::InviteBatch.preview(organization: tax_organization, **selection)
          tax_audit("read", resource_type: "TaxPortalInviteBatch", metadata: { preview: true, total: counts[:total],
            mode: selection[:client_ids] ? "selection" : "filter" })
          render json: { preview: counts, readiness: readiness }
        rescue ::TaxPortal::InviteBatch::Refused => error
          refuse(error)
        end

        # POST /api/v1/tax_practice/portal_invite_batches
        def create
          request_key = params[:request_key]
          unless request_key.is_a?(String) && request_key.match?(TaxPortalInviteBatch::REQUEST_KEY)
            return refuse(::TaxPortal::InviteBatch::Refused.new("Send a request key", code: "request_key_invalid"))
          end

          selection = read_selection
          return unless selection

          batch, replayed = ::TaxPortal::InviteBatch.start!(organization: tax_organization, actor: current_user,
            request_key: request_key, **selection)
          render json: { batch: batch.summary }, status: replayed ? :ok : :accepted
        rescue ::TaxPortal::InviteBatch::Refused => error
          refuse(error)
        end

        # GET /api/v1/tax_practice/portal_invite_batches/latest
        def latest
          batch = ::TaxPortal::InviteBatch.latest(tax_organization)
          batch&.nudge!
          tax_audit("read", resource_type: "TaxPortalInviteBatch", resource_id: batch&.id, metadata: { latest: true })
          render json: { batch: batch&.summary, readiness: readiness }
        end

        # GET /api/v1/tax_practice/portal_invite_batches/:id
        def show
          id = tax_record_id(params[:id])
          batch = id && ::TaxPortal::InviteBatch.find(tax_organization, id)
          return render_tax_denied(:not_found, reason: "Portal invite batch not found in this organization") unless batch

          outcome = params[:outcome].presence
          unless outcome.nil? || ::TaxPortal::InviteBatch::OUTCOMES.include?(outcome)
            return render json: { error: "Unknown outcome filter", code: "outcome_invalid" }, status: :unprocessable_content
          end

          page = bounded_page(params[:page])
          batch.nudge!
          items, total = batch.result_page(outcome: outcome, page: page)
          tax_audit("read", resource_type: "TaxPortalInviteBatch", resource_id: batch.id,
            metadata: { result_count: items.size, outcome: outcome }.compact)
          render json: { batch: batch.summary, results: items,
            meta: { page: page, per_page: ::TaxPortal::InviteBatch::RESULTS_PER_PAGE, total: total } }
        end

        private

        # { client_ids:, filter:, resend_pending: } or nil after rendering a 422.
        def read_selection
          resend = params[:resend_pending]
          unless resend.nil? || resend == true || resend == false
            return invalid_selection("resend_pending must be true or false")
          end

          ids = params[:tax_client_ids]
          filter = params[:filter]
          if !ids.nil? == !filter.nil?
            return invalid_selection("Send tax_client_ids or filter, not both")
          end

          if ids
            parsed = ids.is_a?(Array) ? ids.map { |value| tax_record_id(value) } : [ nil ]
            return invalid_selection("tax_client_ids must be client IDs") if parsed.empty? || parsed.any?(&:nil?)

            return { client_ids: parsed, filter: nil, resend_pending: resend == true }
          end

          return invalid_selection("filter must be an object") unless filter.respond_to?(:key?)

          client_type = filter[:client_type].presence
          portal_status = filter[:portal_status].presence
          query = filter[:q]
          unless (client_type.nil? || TaxClient::CLIENT_TYPES.include?(client_type)) &&
              (portal_status.nil? || ::TaxPortal::ClientPortalStatus.valid?(portal_status)) && (query.nil? || query.is_a?(String))
            return invalid_selection("Unknown filter")
          end

          { client_ids: nil, filter: { q: query, client_type: client_type, portal_status: portal_status }, resend_pending: resend == true }
        end

        def invalid_selection(message)
          render json: { error: message, code: "selection_invalid" }, status: :unprocessable_content
          nil
        end

        def bounded_page(value)
          page = value.to_s.match?(/\A\d{1,5}\z/) ? value.to_i : 1
          page.positive? ? page : 1
        end

        def readiness
          ::TaxPortal::InviteBatch.ensure_ready!(tax_organization)
          { ready: true }
        rescue ::TaxPortal::InviteBatch::Refused => error
          { ready: false, code: error.code, message: error.message }
        end

        def refuse(error)
          status = error.code == "already_running" ? :conflict : :unprocessable_content
          record_tax_audit!("mutation", outcome: "denied", http_status: Rack::Utils.status_code(status), reason: error.message,
            resource_type: "TaxPortalInviteBatch", metadata: { code: error.code })
          render json: { error: error.message, code: error.code }, status: status
        end
      end
    end
  end
end
