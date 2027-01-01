# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The documents staff ask a client for on a return (p2.56), for every
      # Tax staff role (TaxReturns::DocumentRequests).
      #
      # - index lists them with whether asking now would email the client, or
      #   why not, and whether the client can see and answer them in the
      #   portal.
      # - create asks for one or several at once; receive marks one in, with a
      #   file already on the return or on paper; cancel says it's no longer
      #   needed; ask_again puts it back to needed (or reminds the client).
      #
      # receive, cancel and ask_again carry the status and ask_round staff
      # were looking at; a request that has changed since is a logged 409
      # (document_request_changed) and nothing changes. Every write returns
      # the whole list again.
      #
      # Audit entries carry IDs and field names only, never what was asked for.
      class TaxDocumentRequestsController < BaseController
        include TaxDocumentRequestWrites

        MAX_LISTED = 200

        before_action :set_tax_return

        # GET /api/v1/tax_practice/returns/:return_id/document_requests
        def index
          payload = state_payload
          tax_audit("read", resource_type: "TaxDocumentRequest", metadata: { tax_return_id: @tax_return.id,
            result_count: payload[:document_requests].size }.merge(page_refresh_metadata))
          render json: payload
        end

        # POST /api/v1/tax_practice/returns/:return_id/document_requests
        # { requests: [{ label, category, note, needed_by }] }
        def create
          items = requested_items
          return unless items

          change(status: :created) do
            service.ask!(items) do |requests, notice|
              requests.each { |request| audit_document_request!(request, %w[category label needed_by note status], notice: notice) }
            end
          end
        end

        # POST /api/v1/tax_practice/returns/:return_id/document_requests/:id/receive
        # { document_id } or { on_paper: true }, with status and ask_round
        def receive
          on_paper = ActiveModel::Type::Boolean.new.cast(params[:on_paper]) == true
          document_id = params[:document_id].present? ? tax_record_id(params[:document_id]) : nil
          if on_paper == params[:document_id].present? || (!on_paper && document_id.nil?)
            return render_tax_refused(code: "received_how_required", resource_type: "TaxDocumentRequest",
              error: "Choose the file, or say it came in on paper", metadata: { tax_return_id: @tax_return.id })
          end

          change do
            service.receive!(tax_record_id(params[:id]), document_id: document_id, expected: expected) do |request|
              audit_document_request!(request, %w[received_at received_via status tax_return_document_id])
            end
          end
        end

        # POST /api/v1/tax_practice/returns/:return_id/document_requests/:id/cancel
        def cancel
          change do
            service.cancel!(tax_record_id(params[:id]), expected: expected) { |request| audit_document_request!(request, %w[cancelled_at status]) }
          end
        end

        # POST /api/v1/tax_practice/returns/:return_id/document_requests/:id/ask_again
        # { reason, needed_by }, with status and ask_round
        def ask_again
          needed_by = params.key?(:needed_by) ? parsed_date(params[:needed_by]) : :unchanged
          return refuse_needed_by if needed_by == :invalid

          change do
            service.ask_again!(tax_record_id(params[:id]), reason: params[:reason], needed_by: needed_by,
              expected: expected) do |request, notice|
              audit_document_request!(request, %w[ask_again_reason ask_round asked_at needed_by status], notice: notice)
            end
          end
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def service
          TaxReturns::DocumentRequests.new(tax_return: @tax_return, actor: current_user)
        end

        def expected
          { status: params[:status].to_s, ask_round: tax_record_id(params[:ask_round]) }
        end

        # The change, then the whole list again; a refusal is logged after its
        # transaction has rolled back.
        def change(status: :ok)
          yield
          render json: state_payload, status: status
        rescue TaxReturns::DocumentRequests::Refused => error
          render_request_refused(error)
        end

        def render_request_refused(error)
          status = Rack::Utils.status_code(error.status)
          record_tax_audit!("mutation", outcome: "denied", http_status: status, resource_type: "TaxDocumentRequest",
            resource_id: error.request_id&.to_s, reason: "Document request refused (#{error.code})",
            metadata: { tax_return_id: @tax_return.id, code: error.code, invalid_fields: error.fields.presence }.compact)
          body = { error: error.message, code: error.code }
          body.merge!(state_payload) if error.status == :conflict
          render json: body, status: error.status
        end

        def state_payload
          requests = TaxDocumentRequest.uncached do
            TaxDocumentRequest.for_organization(tax_organization).where(tax_return_id: @tax_return.id)
              .includes(:tax_return_document, :asked_by, :received_by, :cancelled_by)
              .order(Arel.sql("status = 'needed' DESC"), id: :desc).limit(MAX_LISTED).to_a
          end
          {
            document_requests: requests.sort_by { |request| [ request.needed? ? 0 : 1, request.id ] }
              .map { |request| TaxDocumentRequestPayload.summary(request) },
            email: TaxReturns::DocumentRequestNotice.preview(@tax_return, organization: tax_organization).to_h,
            portal: portal_readiness
          }
        end

        # Whether the client can see these in the portal and send files there.
        # shows_bill: whether showing the return brings its bill along, which
        # staff may have chosen to show before the return was.
        def portal_readiness
          bill = TaxReturns::Bill.for(@tax_return)
          { portal_on: TaxReturns::StageNoticeDelivery.client_portal_on?(tax_organization.id),
            return_shown: @tax_return.portal_visible, uploads_on: @tax_return.documents_enabled,
            client_has_login: TaxReturns::StageNotice.own_portal_logins(tax_organization.id, @tax_return.tax_client_id).exists?,
            shows_bill: @tax_return.bill_shared && !bill.voided? && (bill.fee_cents.positive? || @tax_return.payment_status == "waived") }
        end
      end
    end
  end
end
