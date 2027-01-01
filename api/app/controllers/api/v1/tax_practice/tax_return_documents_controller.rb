# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The private Tax Documents Vault on a Tax return (#973). Every Tax staff
      # role may list, read, upload, recategorize, show to or hide from the
      # client, open and delete a return's documents.
      #
      # - Uploads (multipart: file, category, description, client_visible) are
      #   up to 50 MB, checked against the allowed types by their bytes, and
      #   land pending in quarantine; client_visible is false unless staff
      #   send true. They're refused (503) without a real malware scanner or
      #   configured Tax storage.
      # - download_url returns a short-lived signed link to the vault copy of a
      #   clean file only; any other scan status is refused (409) and logged.
      # - Delete tombstones the row, then removes its stored objects. A file
      #   that is a §7216 consent's signed copy is never deleted (409).
      #
      # Every request writes tax_audit_logs (never Payroll's audit_logs) with
      # field names and IDs only, never file names or contents.
      class TaxReturnDocumentsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        EDITABLE = %w[category description client_visible].freeze
        BOOLEANS = { true => true, false => false, "true" => true, "false" => false }.freeze

        skip_around_action :with_tax_staff_scope, only: %i[rescan preparer_packet]
        before_action :set_tax_return, except: %i[rescan preparer_packet]
        before_action :set_document, only: %i[show update destroy download_url]

        # GET /api/v1/tax_practice/returns/:tax_return_id/documents
        # Keyset pages: pass meta.next_after_id back as after_id.
        def index
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          after_id = params[:after_id].present? ? tax_record_id(params[:after_id]) : 0
          return refuse_filter(:after_id) unless after_id

          scope = documents.where(TaxReturnDocument.arel_table[:id].gt(after_id))
          if params[:category].present?
            return refuse_filter(:category) unless TaxReturnDocument::CATEGORIES.include?(params[:category])

            scope = scope.where(category: params[:category])
          end
          page = scope.includes(:uploaded_by).ordered.limit(per_page + 1).to_a
          more = page.size > per_page
          page = page.first(per_page)
          tax_audit("read", resource_type: "TaxReturnDocument", metadata: { tax_return_id: @tax_return.id,
            result_count: page.size, category: params[:category].presence }.compact.merge(page_refresh_metadata))
          render json: { documents: page.map { |document| TaxReturnDocumentPayload.summary(document) },
            meta: { per_page: per_page, next_after_id: (page.last.id if more) } }
        end

        # GET /api/v1/tax_practice/returns/:tax_return_id/documents/:id
        def show
          tax_audit("read", resource: @document, metadata: { tax_return_id: @tax_return.id })
          render json: { document: TaxReturnDocumentPayload.summary(@document) }
        end

        # POST /api/v1/tax_practice/returns/:tax_return_id/documents
        def create
          file = params[:file]
          unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:size)
            return render_tax_refused(code: "tax_document_file_required", resource_type: "TaxReturnDocument",
              error: "Choose a file to upload", metadata: { tax_return_id: @tax_return.id })
          end
          visible = boolean_param(params, :client_visible, default: false)
          return unless visible.in?([ true, false ])

          if (failure = TaxDocumentScanner.readiness_failure || TaxDocumentStorage.configuration_failure)
            return render_tax_unavailable(code: "tax_document_uploads_unavailable", error: failure, category: "upload")
          end

          content_type = begin
            ClientDocumentFileValidator.new(file, max_bytes: TaxReturnDocument::MAX_BYTES, max_mb: TaxReturnDocument::MAX_MB)
              .validate!
          rescue ClientDocumentFileValidator::InvalidFile => error
            return render_tax_refused(code: "tax_document_file_invalid", resource_type: "TaxReturnDocument",
              error: "The file #{error.message}", metadata: { tax_return_id: @tax_return.id, invalid_fields: %w[file] })
          end

          document = TaxReturnDocument.new(organization: tax_organization, tax_return: @tax_return,
            tax_client_id: @tax_return.tax_client_id, category: params[:category], description: params[:description],
            client_visible: visible, filename: display_filename(file.original_filename), content_type: content_type,
            byte_size: file.size, checksum_sha256: TaxDocumentStorage.sha256_io(file.tempfile), scan_status: "pending",
            upload_source: "staff", uploaded_by: current_user)
          document.quarantine_key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX,
            organization_id: tax_organization.id, tax_return_id: @tax_return.id, filename: document.filename)
          return render_tax_refused(code: "tax_document_invalid", record: document) unless document.valid?

          store_and_record!(document, file)
          return if performed?

          enqueue_scan(document)
          render json: { document: TaxReturnDocumentPayload.summary(document) }, status: :created
        end

        # PATCH /api/v1/tax_practice/returns/:tax_return_id/documents/:id
        # { document: { category, description, client_visible } }. An edit
        # that changes nothing once normalized (say "W2" for w2) is logged as a
        # read only.
        def update
          body = params[:document]
          unless body.respond_to?(:key?)
            return render_tax_refused(code: "tax_document_invalid", resource_type: "TaxReturnDocument",
              error: "Send a document object", metadata: { tax_return_id: @tax_return.id, tax_return_document_id: @document.id })
          end
          attributes = body.permit(*EDITABLE).to_h
          if body.key?(:client_visible)
            visible = boolean_param(body, :client_visible, default: nil)
            return unless visible.in?([ true, false ])

            attributes["client_visible"] = visible
          end

          TaxReturnDocument.transaction do
            next unless lock_live_document!

            @document.assign_attributes(attributes)
            @document.save!
            changed = (@document.saved_changes.keys - %w[updated_at]).sort
            next if changed.empty?

            record_tax_audit!("mutation", resource: @document, metadata: { tax_return_id: @tax_return.id, changed_fields: changed,
              client_visible: @document.client_visible })
          end
          return if performed?

          tax_audit("read", resource: @document, metadata: { unchanged: true }) unless @document.saved_changes?
          render json: { document: TaxReturnDocumentPayload.summary(@document) }
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "tax_document_invalid", record: @document)
        end

        # POST /api/v1/tax_practice/returns/:tax_return_id/documents/:id/download_url
        # { disposition: "attachment" (download, the default) or "inline"
        # (preview) }.
        def download_url
          disposition = params[:disposition].presence || "attachment"
          unless TaxDocumentStorage::DISPOSITIONS.include?(disposition)
            return render_tax_refused(code: "invalid_disposition", resource_type: "TaxReturnDocument", error: "Unknown disposition",
              metadata: { tax_return_id: @tax_return.id, tax_return_document_id: @document.id })
          end
          purpose = disposition == "inline" ? "preview" : "download"
          unless @document.downloadable?
            record_tax_audit!("download", outcome: "denied", http_status: 409, resource: @document,
              reason: "Only a clean, scanned file can be opened",
              metadata: { tax_return_id: @tax_return.id, scan_status: @document.scan_status, purpose: purpose })
            return render json: { error: "This file can't be opened until its malware scan finds it clean.",
              code: "tax_document_not_clean", scan_status: @document.scan_status }, status: :conflict
          end

          url = begin
            TaxDocumentStorage.new.signed_url(@document.storage_key, organization_id: tax_organization.id,
              filename: @document.filename, content_type: @document.content_type, disposition: disposition)
          rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::InvalidKeyError => error
            return render_tax_unavailable(code: "tax_document_storage_unavailable", category: "download", resource: @document,
              error: "Tax document storage is unavailable. Try again shortly.", detail: error.class.name)
          end
          ttl = TaxDocumentStorage::URL_TTL.to_i
          tax_audit("download", resource: @document, metadata: { tax_return_id: @tax_return.id, purpose: purpose, expires_in: ttl })
          render json: { url: url, disposition: disposition, expires_in: ttl, expires_at: ttl.seconds.from_now.iso8601 }
        end

        # GET /api/v1/tax_practice/returns/:tax_return_id/documents/preparer_packet
        # The return's Preparer packet (TaxReturns::PreparerPacket): a cover
        # page, then its clean documents in a standard order, as one PDF.
        # Anything that can't be added is listed on the cover, never a
        # failure. Over the size or page cap it's a logged 422
        # (tax_preparer_packet_too_large) telling staff to download files one
        # by one. Every download writes an export entry with counts only.
        # The database work (finding the return, reading its documents and
        # everything the cover shows, the audit entry) runs inside the Tax
        # scope; reading the files and merging them runs outside it, so a slow
        # build doesn't hold a database connection with the scope's settings.
        #
        # A build holds a Puma thread for up to the build budget, so only
        # PreparerPacket::MAX_CONCURRENT_BUILDS run at once per process; one
        # more is a logged 429 (tax_preparer_packet_busy) rather than a queue.
        # Before the bytes go out, every included document must still be live
        # on this return: one deleted or purged mid-build is a logged 409
        # (tax_preparer_packet_document_removed) and nothing is sent.
        def preparer_packet
          packet = nil
          document_count = 0
          acquired = false
          # One reference for both the acquire and the release, so they always
          # act on the same semaphore.
          slots = TaxReturns::PreparerPacket::BUILD_SLOTS
          TenantScope.with_tax_staff(tax_organization.id) do
            set_tax_return
            next if performed?

            scope = documents.ordered.to_a
            document_count = scope.size
            next refuse_packet("tax_preparer_packet_empty", "This return has no documents yet.", 0) if scope.empty?

            acquired = slots.try_acquire
            next refuse_packet_busy(document_count) unless acquired

            packet = TaxReturns::PreparerPacket.new(tax_return: @tax_return, documents: scope, generated_by: current_user,
              firm_name: TaxPracticeSetting.current_for(tax_organization).firm_display_name)
          rescue TaxDocumentStorage::ConfigurationError => error
            render_packet_storage_unavailable(error)
          end
          return if performed? || packet.nil?

          result = begin
            packet.build
          rescue TaxReturns::PreparerPacket::TooLarge => error
            return TenantScope.with_tax_staff(tax_organization.id) do
              refuse_packet("tax_preparer_packet_too_large",
                "#{error.message}. Download the documents one at a time from the Documents tab.", document_count)
            end
          rescue TaxDocumentStorage::ConfigurationError => error
            return TenantScope.with_tax_staff(tax_organization.id) { render_packet_storage_unavailable(error) }
          end

          TenantScope.with_tax_staff(tax_organization.id) do
            ids = result.included_document_ids.uniq
            # The same rule as PreparerPacket#belongs_to_return?: this
            # organization, this return, not deleted.
            next refuse_packet_removed(document_count) if documents.where(id: ids).count != ids.size

            record_tax_audit!("export", resource: @tax_return, metadata: { tax_return_id: @tax_return.id, packet: "preparer",
              document_count: document_count, included_count: result.included_count, skipped_count: result.skipped_count,
              excluded_count: result.excluded_count, missing_count: result.missing_count, page_count: result.page_count })
          end
          return if performed?

          send_data result.pdf, filename: result.filename, type: "application/pdf", disposition: "attachment"
          response.headers["Cache-Control"] = "private, no-store"
        ensure
          slots.release if acquired
        end

        # POST /api/v1/tax_practice/returns/:tax_return_id/documents/:id/rescan
        # Re-queues a document whose malware scan ended in error (never infected
        # or clean, and never provides a "mark clean" override).
        def rescan
          ready_to_rescan = false
          TenantScope.with_tax_staff(tax_organization.id) do
            set_tax_return
            break if performed?

            set_document
            break if performed?

            if (failure = TaxDocumentScanner.readiness_failure || TaxDocumentStorage.configuration_failure)
              render_tax_unavailable(code: "tax_document_uploads_unavailable", error: failure, category: "mutation", resource: @document)
              break
            end

            unless @document.scan_status == "error" && @document.quarantine_key.present?
              record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: @document,
                reason: "Only an errored document still in quarantine can be rescanned",
                metadata: { tax_return_id: @tax_return.id, scan_status: @document.scan_status, code: "tax_document_not_rescanable" })
              render json: {
                error: "Only a file whose malware scan failed can be rescanned.",
                code: "tax_document_not_rescanable",
                scan_status: @document.scan_status
              }, status: :conflict
              break
            end

            ready_to_rescan = true
          end
          return if performed? || !ready_to_rescan

          now = Time.current
          updated = begin
            TenantScope.as_tax_system(
              reason: "Reset an errored Tax document to pending for staff-requested rescan",
              actor: current_user,
              organization_id: tax_organization.id,
              action: "tax_document_rescan",
              metadata: { tax_return_id: @tax_return.id, tax_return_document_id: @document.id }
            ) do
              TaxReturnDocument.live
                .where(id: @document.id, organization_id: tax_organization.id, scan_status: "error")
                .where.not(quarantine_key: nil)
                .update_all(scan_status: "pending", scanned_at: nil, updated_at: now) == 1
            end
          rescue ActiveRecord::ActiveRecordError => error
            Rails.error.report(error, handled: true, severity: :error,
              context: { event: "tax_document_rescan_failed", request_id: request.request_id })
            raise TaxAuditable::AuditWriteFailed, "Tax rescan audit write failed"
          end

          reloaded = TenantScope.with_tax_staff(tax_organization.id) do
            documents.includes(:uploaded_by).find_by(id: @document.id)
          end
          unless updated && reloaded
            TenantScope.with_tax_staff(tax_organization.id) do
              if reloaded.nil?
                render_tax_denied(:not_found, reason: "Tax document not found on this return",
                  metadata: { tax_return_id: @tax_return.id, deleted_concurrently: true })
              else
                record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: reloaded,
                  reason: "Document scan status changed before rescan could be queued",
                  metadata: { tax_return_id: @tax_return.id, scan_status: reloaded.scan_status, code: "tax_document_not_rescanable" })
                render json: {
                  error: "Only a file whose malware scan failed can be rescanned.",
                  code: "tax_document_not_rescanable",
                  scan_status: reloaded.scan_status
                }, status: :conflict
              end
            end
            return
          end

          ScanTaxReturnDocumentJob.clear_scan_tracking!(reloaded.id)
          ScanTaxReturnDocumentJob.record_pending_since!(reloaded.id, now)
          enqueue_scan(reloaded, force_upload: true)
          render json: { document: TaxReturnDocumentPayload.summary(reloaded) }
        end

        # DELETE /api/v1/tax_practice/returns/:tax_return_id/documents/:id
        # A request the file answered goes back on the client's list with it
        # (asked_for_again names them for staff); nobody is emailed.
        def destroy
          keys = []
          asked_for_again = []
          TaxReturnDocument.transaction do
            # The return first, like every change to what's asked for on it. A consent being recorded holds its signed
            # file and then needs the return's key, so this lock must not block that (FOR UPDATE would deadlock).
            @tax_return.lock!("FOR NO KEY UPDATE")
            next unless lock_live_document!
            if TaxReturnConsent.uncached { TaxReturnConsent.where(signature_evidence_document_id: @document.id).exists? }
              next refuse_consent_evidence_delete!
            end

            keys = [ @document.storage_key, @document.quarantine_key ].compact
            @document.update!(deleted_at: Time.current, deleted_by: current_user, client_visible: false)
            record_tax_audit!("mutation", resource: @document, metadata: { tax_return_id: @tax_return.id, deleted: true,
              scan_status: @document.scan_status })
            asked_for_again = reopen_document_requests!
          end
          return if performed?

          purged = purge_storage!(keys)
          render json: { document: TaxReturnDocumentPayload.summary(@document).merge(deleted: true), storage_purged: purged,
            asked_for_again: asked_for_again }
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def documents
          @tax_return.documents.for_organization(tax_organization).live
        end

        def set_document
          id = tax_record_id(params[:id])
          @document = id && documents.find_by(id: id)
          return if @document

          render_tax_denied(:not_found, reason: "Tax document not found on this return",
            metadata: { tax_return_id: @tax_return.id })
        end

        # Locks the document FOR UPDATE and re-reads it. A delete that committed
        # since set_document found it gets the same logged 404 as any deleted
        # document, never a trigger error or a change to the tombstone.
        def lock_live_document!
          @document.lock!
          return true unless @document.deleted?

          render_tax_denied(:not_found, reason: "Tax document not found on this return",
            metadata: { tax_return_id: @tax_return.id, deleted_concurrently: true })
          false
        end

        # Returns the requests now needed again; one already asked for again
        # under the same name isn't listed twice.
        def reopen_document_requests!
          again = []
          TaxDocumentRequest.file_lost!(@document, by: current_user, reason: "the file we had was removed") do |request, open|
            record_tax_audit!("mutation", action: "api/v1/tax_practice/tax_document_requests#file_deleted", resource: request,
              metadata: { tax_return_id: @tax_return.id, tax_return_document_id: @document.id, status: request.status,
                still_needed_as: open&.id, changed_fields: %w[status tax_return_document_id] }.compact)
            again << { id: request.id, label: request.label } if request.needed?
          end
          again
        end

        # A §7216 consent's signed document outlives the consent; deleting it
        # is a logged 409 (protect_tax_consent_evidence_document refuses it in
        # PostgreSQL too).
        def refuse_consent_evidence_delete!
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: @document,
            reason: "The document is a §7216 consent's signed copy",
            metadata: { tax_return_id: @tax_return.id, code: "tax_document_is_consent_evidence" })
          render json: { error: "This file is the signed copy of a §7216 consent and is kept.",
            code: "tax_document_is_consent_evidence" }, status: :conflict
        end

        # Quarantine first, then the row and its audit entry in one
        # transaction; if either fails, the quarantined object is removed.
        def store_and_record!(document, file)
          storage = nil
          begin
            storage = TaxDocumentStorage.new
            storage.put_quarantine(document.quarantine_key, file.tempfile, content_type: document.content_type,
              checksum: document.checksum_sha256)
          rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError,
                 TaxDocumentStorage::InvalidKeyError => error
            return render_tax_unavailable(code: "tax_document_storage_unavailable", category: "upload",
              error: "Tax document storage is unavailable. Try again shortly.", detail: error.class.name)
          end

          begin
            TaxReturnDocument.transaction do
              document.save!
              record_tax_audit!("upload", resource: document, metadata: { tax_return_id: @tax_return.id,
                category: document.category, byte_size: document.byte_size, content_type: document.content_type,
                client_visible: document.client_visible, scan_status: document.scan_status })
            end
          rescue StandardError => error
            discard_quarantine(storage, document)
            raise unless error.is_a?(ActiveRecord::RecordInvalid)

            render_tax_refused(code: "tax_document_invalid", record: document)
          end
        end

        def discard_quarantine(storage, document)
          storage.delete(document.quarantine_key)
        rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
          PayrollTelemetry.log(:warn, "tax_document_storage_cleanup_failed", organization_id: tax_organization.id,
            error_class: error.class.name, request_id: request.request_id)
        end

        # The upload has committed; a failed enqueue leaves it pending (and
        # undownloadable) for a retry.
        def enqueue_scan(document, force_upload: false)
          if force_upload
            ScanTaxReturnDocumentJob.perform_later(document.id, document.organization_id, force_upload: true)
          else
            ScanTaxReturnDocumentJob.perform_later(document.id, document.organization_id)
          end
        rescue StandardError => error
          PayrollTelemetry.log(:error, "tax_document_scan_enqueue_failed", tax_return_document_id: document.id,
            organization_id: document.organization_id, error_class: error.class.name)
        end

        # Removes a deleted document's objects, then clears its keys (the only
        # change a deleted row allows), logged as a second mutation. A failed
        # removal keeps the keys for a later cleanup and reports false.
        def purge_storage!(keys)
          return true if keys.empty?

          storage = TaxDocumentStorage.new
          keys.each { |key| storage.delete(key) }
          TaxReturnDocument.transaction do
            @document.update!(storage_key: nil, quarantine_key: nil)
            record_tax_audit!("mutation", resource: @document, metadata: { tax_return_id: @tax_return.id, storage_purged: true })
          end
          true
        rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
          PayrollTelemetry.log(:warn, "tax_document_storage_cleanup_failed", tax_return_document_id: @document.id,
            organization_id: tax_organization.id, error_class: error.class.name)
          false
        end

        # A 503 written to tax_audit_logs before it's rendered.
        def render_tax_unavailable(code:, error:, category:, resource: nil, detail: nil)
          target = resource ? { resource: resource } : { resource_type: "TaxReturnDocument" }
          record_tax_audit!(category, outcome: "error", http_status: 503, reason: error, **target,
            metadata: { tax_return_id: @tax_return.id, code: code, error_class: detail }.compact)
          render json: { error: error, code: code }, status: :service_unavailable
        end

        # true or false from a JSON boolean or "true"/"false"; anything else
        # is a logged 422 (returns nil).
        def boolean_param(source, key, default:)
          return default unless source.key?(key)
          return BOOLEANS.fetch(source[key]) if BOOLEANS.key?(source[key])

          render_tax_refused(code: "tax_document_invalid", resource_type: "TaxReturnDocument",
            error: "#{key} must be true or false", metadata: { tax_return_id: @tax_return.id, invalid_fields: [ key.to_s ] })
          nil
        end

        # The name shown to staff: the file's own name without any path or
        # control characters.
        def display_filename(name)
          base = File.basename(name.to_s.tr("\\", "/")).gsub(/[[:cntrl:]]/, "").squish
          base = "upload" if base.blank? || base.match?(/\A\.+\z/)
          base.last(255)
        end

        # A packet that can't be built (no documents, or over the cap): a
        # logged, denied export and a 422 naming what to do instead.
        def refuse_packet(code, message, document_count)
          record_tax_audit!("export", outcome: "denied", http_status: 422, resource: @tax_return, reason: message,
            metadata: { tax_return_id: @tax_return.id, packet: "preparer", code: code, document_count: document_count })
          render json: { error: message, code: code }, status: :unprocessable_content
        end

        PACKET_BUSY_RETRY_AFTER = 60

        def refuse_packet_busy(document_count)
          message = "Another packet is being made right now. Try again in a minute."
          record_tax_audit!("export", outcome: "denied", http_status: 429, resource: @tax_return, reason: message,
            metadata: { tax_return_id: @tax_return.id, packet: "preparer", code: "tax_preparer_packet_busy",
              document_count: document_count })
          response.headers["Retry-After"] = PACKET_BUSY_RETRY_AFTER.to_s
          render json: { error: message, code: "tax_preparer_packet_busy" }, status: :too_many_requests
        end

        def refuse_packet_removed(document_count)
          message = "A document was removed while the packet was being made. Try again."
          record_tax_audit!("export", outcome: "denied", http_status: 409, resource: @tax_return, reason: message,
            metadata: { tax_return_id: @tax_return.id, packet: "preparer", code: "tax_preparer_packet_document_removed",
              document_count: document_count })
          render json: { error: message, code: "tax_preparer_packet_document_removed" }, status: :conflict
        end

        def render_packet_storage_unavailable(error)
          render_tax_unavailable(code: "tax_document_storage_unavailable", category: "export",
            error: "Tax document storage is unavailable. Try again shortly.", detail: error.class.name)
        end

        def refuse_filter(key)
          tax_audit("read", resource_type: "TaxReturnDocument", metadata: { invalid_filter: key.to_s, tax_return_id: @tax_return.id })
          render json: { error: "Invalid #{key}", code: "invalid_filter" }, status: :unprocessable_content
          nil
        end

        def bounded_integer(value, min, max)
          return nil if value.blank?

          integer = Integer(value.to_s, 10)
          integer if integer.between?(min, max)
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
