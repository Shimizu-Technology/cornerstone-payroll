# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Documents on the acting client's published Tax returns (#984).
      #
      # - index lists the return's client_visible documents that scanned
      #   clean, plus the client's own portal uploads in any scan state.
      # - create uploads a supporting document (multipart: file, category,
      #   description) of up to 50 MB into quarantine for malware scanning.
      #   It's refused on a return that doesn't take documents
      #   (documents_upload_disabled) and for view-only links
      #   (portal_view_only_link), both 403, and when no real scanner or Tax
      #   storage is configured (503). With document_request_id and ask_round
      #   it answers that request (TaxPortal::DocumentRequestAnswer); the
      #   response says what happened to it. A request that isn't on this
      #   return is a 404 and nothing is stored.
      # - download returns a short-lived signed link to a clean file only; any
      #   other scan status is refused (409, as for staff) with no link.
      #
      # An unpublished return or a document the client can't see is the same
      # uniform 404 as a missing one, in SQL too. Every request, refusal and
      # download attempt writes tax_audit_logs with IDs only.
      class DocumentsController < BaseController
        MAX_LISTED = 200

        before_action :set_published_return

        # GET /api/v1/tax_portal/returns/:return_id/documents
        def index
          documents = listed_documents.ordered.limit(MAX_LISTED + 1).to_a
          truncated = documents.size > MAX_LISTED
          documents = documents.first(MAX_LISTED)
          tax_audit("read", resource_type: "TaxReturnDocument", metadata: { tax_return_id: @tax_return.id,
            result_count: documents.size })
          render json: { documents: documents.map { |document| ::TaxPortal::DocumentPayload.summary(document, user: current_user) },
            meta: { truncated: truncated } }
        end

        # POST /api/v1/tax_portal/returns/:return_id/documents
        def create
          if ::TaxPortal::LinkPermissions.view_only?(current_portal_link)
            return render_tax_denied(:forbidden, event_category: "upload", resource: @tax_return,
              code: ::TaxPortal::LinkPermissions::VIEW_ONLY_CODE, reason: "View-only portal links can't upload documents")
          end
          unless @tax_return.documents_enabled
            return render_tax_denied(:forbidden, event_category: "upload", resource: @tax_return, code: "documents_upload_disabled",
              reason: "Document uploads are turned off for this return")
          end

          answer = requested_answer
          outcome = request = nil
          document = ::TaxPortal::DocumentUploadService.new(tax_return: @tax_return, user: current_user, file: params[:file],
            category: params[:category], description: params[:description]).call do |saved|
            outcome, request = answer.settle!(saved) if answer
            record_tax_audit!("upload", resource: saved, metadata: { tax_return_id: @tax_return.id, category: saved.category,
              byte_size: saved.byte_size, content_type: saved.content_type, upload_source: saved.upload_source,
              scan_status: saved.scan_status, tax_document_request_id: request&.id, request_outcome: outcome }.compact)
            next unless outcome == "received"

            record_tax_audit!("mutation", action: "api/v1/tax_portal/document_requests#received", resource: request,
              metadata: { tax_return_id: @tax_return.id, tax_return_document_id: saved.id, status: request.status,
                ask_round: request.ask_round, changed_fields: %w[received_at received_via status tax_return_document_id] })
          end
          body = { document: ::TaxPortal::DocumentPayload.summary(document, user: current_user) }
          if answer
            body[:document_request] = { outcome: outcome,
              request: (::TaxPortal::DocumentRequestPayload.summary(request) unless request.cancelled?) }
          end
          render json: body, status: :created
        rescue ::TaxPortal::DocumentRequestAnswer::NotFound
          render_tax_denied(:not_found, event_category: "upload", resource_type: "TaxDocumentRequest",
            code: "document_request_not_found", reason: "Document request not found on this return",
            metadata: { tax_return_id: @tax_return.id })
        rescue ::TaxPortal::DocumentUploadService::Refused => error
          record_tax_audit!("upload", outcome: "denied", http_status: 422, reason: error.message, resource_type: "TaxReturnDocument",
            metadata: { tax_return_id: @tax_return.id, code: error.code, invalid_fields: error.fields.presence }.compact)
          render json: { error: error.message, code: error.code }, status: :unprocessable_content
        rescue ::TaxPortal::DocumentUploadService::Unavailable => error
          record_tax_audit!("upload", outcome: "error", http_status: 503, reason: error.message, resource_type: "TaxReturnDocument",
            metadata: { tax_return_id: @tax_return.id, code: error.code, error_class: error.detail }.compact)
          render json: { error: error.message, code: error.code }, status: :service_unavailable
        rescue ActiveRecord::StatementInvalid => error
          raise unless error.cause.is_a?(PG::InsufficientPrivilege)

          # The return was unpublished or closed to documents since it was read.
          render_tax_denied(:not_found, event_category: "upload", resource_type: "TaxReturn",
            reason: "Tax return not found or not published", metadata: { refused_by: "database_policy" })
        end

        # GET /api/v1/tax_portal/returns/:return_id/documents/:id/download
        # ?disposition=attachment (download, the default) or inline (preview).
        def download
          id = portal_record_id(params[:id])
          document = id && listed_documents.find_by(id: id)
          unless document
            return render_tax_denied(:not_found, event_category: "download", resource_type: "TaxReturnDocument",
              reason: "Tax document not found on this return", metadata: { tax_return_id: @tax_return.id })
          end

          disposition = params[:disposition].presence || "attachment"
          unless TaxDocumentStorage::DISPOSITIONS.include?(disposition)
            record_tax_audit!("download", outcome: "denied", http_status: 422, resource: document, reason: "Unknown disposition",
              metadata: { tax_return_id: @tax_return.id, code: "invalid_disposition" })
            return render json: { error: "Unknown disposition", code: "invalid_disposition" }, status: :unprocessable_content
          end
          purpose = disposition == "inline" ? "preview" : "download"
          unless document.downloadable?
            record_tax_audit!("download", outcome: "denied", http_status: 409, resource: document,
              reason: "Only a clean, scanned file can be opened",
              metadata: { tax_return_id: @tax_return.id, scan_status: document.scan_status, purpose: purpose })
            return render json: { error: "This file can't be opened until its malware scan finds it clean.",
              code: "tax_document_not_clean", scan_status: document.scan_status }, status: :conflict
          end

          url = begin
            TaxDocumentStorage.new.signed_url(document.storage_key, organization_id: document.organization_id,
              filename: document.filename, content_type: document.content_type, disposition: disposition)
          rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::InvalidKeyError => error
            record_tax_audit!("download", outcome: "error", http_status: 503, resource: document,
              reason: "Tax document storage is unavailable",
              metadata: { tax_return_id: @tax_return.id, code: "tax_document_storage_unavailable", error_class: error.class.name })
            return render json: { error: "Tax document storage is unavailable. Try again shortly.",
              code: "tax_document_storage_unavailable" }, status: :service_unavailable
          end
          ttl = TaxDocumentStorage::URL_TTL.to_i
          tax_audit("download", resource: document, metadata: { tax_return_id: @tax_return.id, purpose: purpose, expires_in: ttl })
          render json: { url: url, disposition: disposition, expires_in: ttl, expires_at: ttl.seconds.from_now.iso8601 }
        end

        private

        def set_published_return
          id = portal_record_id(params[:return_id])
          @tax_return = id && TaxReturn.for_organization(current_portal_link.organization_id)
            .find_by(id: id, tax_client_id: current_portal_link.tax_client_id, portal_visible: true)
          return if @tax_return

          render_tax_denied(:not_found, event_category: denial_category, resource_type: "TaxReturn",
            reason: "Tax return not found or not published")
        end

        # The request this upload answers, or nil for a general one.
        def requested_answer
          return nil if params[:document_request_id].blank?

          ::TaxPortal::DocumentRequestAnswer.find!(tax_return: @tax_return, id: portal_record_id(params[:document_request_id]),
            ask_round: portal_record_id(params[:ask_round]))
        end

        def listed_documents
          TaxReturnDocument.portal_listed.for_organization(current_portal_link.organization_id)
            .where(tax_return_id: @tax_return.id, tax_client_id: current_portal_link.tax_client_id)
        end

        def denial_category
          { "create" => "upload", "download" => "download" }.fetch(action_name, "read")
        end
      end
    end
  end
end
