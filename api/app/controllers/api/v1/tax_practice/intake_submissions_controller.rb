# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The Intake Match Review queue (#987): staged Public Personal Tax
      # Intake submissions, for every Tax staff role.
      #
      # - index lists the organization's submissions (pending review by
      #   default, newest first), each with the existing client its email
      #   matched, if any. show adds the answers (birth dates and bank numbers
      #   masked) and the staged documents.
      # - approve_new, keep_separate, merge and reject review a pending
      #   submission under a row lock, in one transaction with its audit
      #   entry, through TaxIntakeReview: the upload token is revoked first,
      #   then the client and return are created or merged (merge takes
      #   tax_client_id, defaulting to the matched client, and
      #   replace_bank_details, and rechecks the client under its own lock),
      #   bank numbers move off the payload, and the live, non-infected staged
      #   documents are attached (or, on reject, tombstoned and their stored
      #   objects removed after commit). A reviewed submission is final (409).
      class IntakeSubmissionsController < BaseController
        PER_PAGE = 25
        MAX_PER_PAGE = 100
        STATUS_FILTERS = (TaxIntakeSubmission::STATUSES + %w[all]).freeze
        BOOLEANS = { true => true, false => false, "true" => true, "false" => false }.freeze

        before_action :set_submission, except: :index

        # GET /api/v1/tax_practice/intake_submissions?status=&page=&per_page=
        def index
          status = params[:status].presence || TaxIntakeSubmission::PENDING_STATUS
          return refuse_filter(:status) unless STATUS_FILTERS.include?(status)

          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          page = bounded_integer(params[:page], 1, 10_000) || 1
          scope = TaxIntakeSubmission.for_organization(tax_organization)
          scope = scope.where(status: status) unless status == "all"
          rows = scope.newest_first.offset((page - 1) * per_page).limit(per_page + 1).to_a
          more = rows.size > per_page
          rows = rows.first(per_page)
          matched = matched_clients(rows)
          tax_audit("read", resource_type: "TaxIntakeSubmission", metadata: { status: status, page: page, result_count: rows.size })
          render json: {
            submissions: rows.map { |row| TaxIntakeSubmissionPayload.summary(row, matched_client: matched[row.matched_tax_client_id]) },
            meta: { page: page, per_page: per_page, has_more: more }
          }
        end

        # GET /api/v1/tax_practice/intake_submissions/:id
        def show
          tax_audit("read", resource: @submission, metadata: { status: @submission.status })
          render json: { submission: detail }
        end

        # POST /api/v1/tax_practice/intake_submissions/:id/approve_new
        def approve_new
          review!(:approve_new)
        end

        # POST /api/v1/tax_practice/intake_submissions/:id/keep_separate
        def keep_separate
          review!(:keep_separate)
        end

        # POST /api/v1/tax_practice/intake_submissions/:id/merge
        # { tax_client_id (default: the matched client), replace_bank_details }
        def merge
          client = find_tax_record!(TaxClient, params[:tax_client_id].presence || @submission.matched_tax_client_id)
          return unless client

          @tax_audit_tax_client_id = client.id
          if client.archived? || client.internal? || !client.individual?
            return render_tax_refused(code: "tax_intake_merge_target_invalid", resource_type: "TaxIntakeSubmission",
              error: "Merge into an active individual client", metadata: { tax_intake_submission_id: @submission.id })
          end
          replace = params.key?(:replace_bank_details) ? BOOLEANS[params[:replace_bank_details]] : false
          if replace.nil?
            return render_tax_refused(code: "tax_intake_review_invalid", resource_type: "TaxIntakeSubmission",
              error: "replace_bank_details must be true or false", metadata: { invalid_fields: %w[replace_bank_details] })
          end

          review!(:merge, client, replace_bank_details: replace)
        end

        # POST /api/v1/tax_practice/intake_submissions/:id/reject
        def reject
          review!(:reject)
        end

        private

        def set_submission
          id = params[:id].to_s.downcase
          @submission = TaxIntakeSubmission.for_organization(tax_organization).find_by(id: id) if id.match?(TenantScope::UUID)
          return if @submission

          render_tax_denied(:not_found, reason: "Intake submission not found in this organization")
        end

        def review!(outcome, *args, **options)
          review = TaxIntakeReview.new(submission: @submission, organization: tax_organization, reviewer: current_user)
          TaxIntakeSubmission.transaction do
            @submission.lock!
            next refuse_reviewed! unless @submission.pending_review?

            matched_id = @submission.matched_tax_client_id
            review.public_send("#{outcome}!", *args, **options)
            record_tax_audit!("mutation", action: "tax_intake.#{outcome}", resource: @submission, tax_client_id: review.tax_client&.id,
              metadata: { status: @submission.status, tax_client_id: review.tax_client&.id, tax_return_id: review.tax_return&.id,
                matched_tax_client_id: matched_id, attached_document_count: review.attached_document_ids.size,
                discarded_object_count: review.discarded_keys.size, bank_details_moved: review.bank_details_moved,
                upload_revoked: true }.compact)
          end
          return if performed?

          # A new client, or the client an intake was merged into, reaches the
          # practice company's choices once the Tax Practice timekeeping
          # master is on (p4.05).
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization) unless outcome == :reject
          purged = outcome == :reject ? purge_discarded!(review.discarded_document_ids, review.discarded_keys) : nil
          render json: { submission: detail, storage_purged: purged }.compact
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_intake_review_invalid", record: error.record,
            metadata: { tax_intake_submission_id: @submission.id })
        rescue TaxIntakeReview::Refused => error
          render_tax_refused(code: error.code, resource_type: "TaxIntakeSubmission", error: error.message,
            metadata: { tax_intake_submission_id: @submission.id })
        end

        def refuse_reviewed!
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: @submission,
            reason: "The intake submission was already reviewed", metadata: { status: @submission.status, code: "tax_intake_already_reviewed" })
          render json: { error: "This submission was already reviewed.", code: "tax_intake_already_reviewed",
            status: @submission.status }, status: :conflict
        end

        # Runs after the rejection has committed. Removes the stored objects of
        # the documents this rejection tombstoned, then clears exactly those
        # documents' keys, logged as a second mutation. Returns whether the
        # submission's uploads now hold no stored objects at all: false when a
        # removal, the key clear or its audit entry failed (the keys stay for
        # TaxQuarantineCleanupJob, logged to telemetry), or when an upload the
        # cleanup tombstoned earlier still holds a key for its leftover pass.
        # A failure here never turns the committed rejection into an error.
        def purge_discarded!(document_ids, keys)
          if keys.any?
            storage = TaxDocumentStorage.new
            keys.each { |key| storage.delete(key) }
            TaxReturnDocument.transaction do
              TaxReturnDocument.for_organization(tax_organization).where(id: document_ids, tax_intake_submission_id: @submission.id)
                .where.not(deleted_at: nil).update_all(storage_key: nil, quarantine_key: nil, updated_at: Time.current)
              record_tax_audit!("mutation", action: "tax_intake.reject_storage_purged", resource: @submission,
                metadata: { storage_purged: true, object_count: keys.size })
            end
          end
          TaxReturnDocument.for_organization(tax_organization).where(tax_intake_submission_id: @submission.id)
            .where.not(quarantine_key: nil).or(
              TaxReturnDocument.for_organization(tax_organization).where(tax_intake_submission_id: @submission.id)
                .where.not(storage_key: nil)
            ).none?
        rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError,
               ActiveRecord::ActiveRecordError, TaxAuditable::AuditWriteFailed => error
          PayrollTelemetry.log(:warn, "tax_intake_storage_cleanup_failed", organization_id: tax_organization.id,
            error_class: error.class.name, request_id: request.request_id)
          false
        end

        def detail
          documents = TaxReturnDocument.for_organization(tax_organization).where(tax_intake_submission_id: @submission.id)
            .live.includes(:uploaded_by).ordered.to_a
          TaxIntakeSubmissionPayload.detail(@submission, matched_client: matched_clients([ @submission ])[@submission.matched_tax_client_id],
            documents: documents)
        end

        def matched_clients(rows)
          ids = rows.filter_map(&:matched_tax_client_id).uniq
          return {} if ids.empty?

          TaxClient.for_organization(tax_organization).where(id: ids).index_by(&:id)
        end

        def refuse_filter(key)
          tax_audit("read", resource_type: "TaxIntakeSubmission", metadata: { invalid_filter: key.to_s })
          render json: { error: "Invalid #{key}", code: "invalid_filter" }, status: :unprocessable_content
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
