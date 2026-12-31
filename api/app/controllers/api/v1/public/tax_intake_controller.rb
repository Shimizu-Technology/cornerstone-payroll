# frozen_string_literal: true

module Api
  module V1
    module Public
      # Anonymous Public Personal Tax Intake (#987). No Clerk, no Payroll
      # context: the controller inherits ActionController::API directly and
      # never enters a Payroll scope. A request passes, in this order, or
      # stops at the first refusal:
      #
      # 1. RlsDatabase.verify_isolated_runtime! for the Tax and Website tables
      #    (503 when it fails).
      # 2. The request's Origin resolves through tenant_domain_resolve to a
      #    verified custom domain or active published site host of an
      #    organization site that offers tax_public_intake (404 otherwise).
      # 3. org.tax_practice.public_intake is on and org.tax_practice is
      #    entitled, read through organization_module_runtime_state (403).
      #
      # create stages a submission inside TenantScope.with_public_tax_intake
      # under a uuid generated first: it never creates or changes a tax client
      # or return, and the visitor gets only the submission id and its 24-hour
      # upload token, never whether the email matched an existing client.
      #
      # upload checks the token (signed, bound to this organization and
      # submission, digest-matched, unrevoked, unexpired) and the anonymous
      # caps (15 files, 100 MB in all, 25 MB each; PDF, PNG or JPEG), stores
      # the file in quarantine, stages a pending tax_return_documents row with
      # no client or return, and queues its malware scan after commit. It is
      # refused (503) without a real scanner or configured Tax storage.
      #
      # Every request that reaches the controller's audited checks, refusals
      # included, writes tax_audit_logs as public_intake, never Payroll's
      # audit_logs, and never the answers. Two refusals happen before that and
      # emit structured telemetry instead: PublicTaxIntakeBodyLimit's 413 for
      # an oversized questionnaire (middleware, before the controller) and the
      # 503 when Tax or Website isolation isn't verified.
      class TaxIntakeController < ActionController::API
        include TaxAuditable

        ISOLATION_UNAVAILABLE = {
          error: "Tax intake is temporarily unavailable. Try again shortly.", code: "tax_isolation_unavailable"
        }.freeze
        TAX_MODULE_KEY = "org.tax_practice"
        # PublicTaxIntakeBodyLimit enforces the same cap before parsing,
        # including for a chunked body without Content-Length.
        MAX_BODY_BYTES = PublicTaxIntakeBodyLimit::MAX_BODY_BYTES
        UPLOAD_EXTENSIONS = %w[pdf png jpg jpeg].freeze

        prepend_before_action :require_tax_isolation!
        prepend_before_action { response.headers["Cache-Control"] = "no-store" }
        around_action :reset_current_context, prepend: true
        before_action :set_request_context
        before_action :resolve_intake_organization!

        # POST /api/v1/public/tax_intake/submissions
        # { submission: { first_name, last_name, email, notice_acknowledged,
        #   tax_year, ... see TaxIntakePayload, source: "public_intake" | "kiosk" } }
        def create
          if request.content_length.to_i > MAX_BODY_BYTES
            return render_intake_refused(category: "mutation", fields: %w[submission], status: 413,
              error: "The questionnaire is too large")
          end
          body = params[:submission]
          return render_intake_refused(category: "mutation", fields: %w[submission]) unless body.respond_to?(:to_unsafe_h)

          # A front-desk tablet code skipped the per-IP limit in Rack::Attack,
          # so one made for another organization is refused here.
          office_claims = TaxIntakeOfficeToken.verify(request.headers[TaxIntakeOfficeToken::HEADER])
          if office_claims && office_claims.organization_id != @organization.id
            return render_tax_denied(:forbidden, reason: "Front-desk tablet code belongs to another organization",
              code: "tax_intake_office_token_mismatch", resource_type: "TaxIntakeSubmission")
          end

          answers = body.to_unsafe_h
          source = answers.delete("source").presence || "public_intake"
          return render_intake_refused(category: "mutation", fields: %w[source]) unless TaxIntakeSubmission::SOURCES.include?(source)

          result = TaxIntakePayload.build(answers, organization: @organization)
          return render_intake_refused(category: "mutation", fields: result.errors) unless result.valid?

          submission_id = SecureRandom.uuid
          now = Time.current
          expires_at = now + TaxIntakeSubmission::UPLOAD_TOKEN_TTL
          token, digest = TaxIntakeUploadToken.issue(organization_id: @organization.id, submission_id: submission_id,
            expires_at: expires_at)
          TenantScope.with_public_tax_intake(@organization.id, submission_id) do
            TaxIntakeSubmission.transaction do
              matched_id = matching_client_id(result.email)
              TaxIntakeSubmission.create!(id: submission_id, organization: @organization, source: source, payload: result.payload,
                matched_tax_client_id: matched_id, upload_token_digest: digest, upload_token_expires_at: expires_at,
                submitted_at: now)
              record_tax_audit!("mutation", action: "tax_intake.submission_created", resource_type: "TaxIntakeSubmission",
                resource_id: submission_id, metadata: { tenant_site_id: @tenant_site_id, source: source,
                  front_desk_tablet: office_claims.present? || nil,
                  tax_year: result.payload["tax_year"], matched_existing_client: matched_id.present?,
                  matched_tax_client_id: matched_id }.compact)
            end
          end
          render json: { submission: { id: submission_id, status: "received", upload_token: token,
            upload_token_expires_at: expires_at.iso8601, upload_limits: upload_limits(0, 0) } }, status: :created
        end

        # POST /api/v1/public/tax_intake/submissions/:submission_id/documents
        # multipart: file, category; header X-Tax-Intake-Upload-Token.
        def upload
          submission_id = params[:submission_id].to_s.downcase
          claims = TaxIntakeUploadToken.verify(request.headers[TaxIntakeUploadToken::HEADER])
          unless claims && claims.organization_id == @organization.id && claims.submission_id == submission_id
            return render_tax_denied(:not_found, reason: "Missing or invalid intake upload token", code: "tax_intake_upload_not_found",
              resource_type: "TaxIntakeSubmission")
          end

          file = params[:file]
          unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:size)
            return render_intake_refused(category: "upload", fields: %w[file], error: "Choose a file to upload")
          end
          category = params[:category].presence || "other"
          return render_intake_refused(category: "upload", fields: %w[category]) unless TaxReturnDocument::CATEGORIES.include?(category)

          if (failure = TaxDocumentScanner.readiness_failure || TaxDocumentStorage.configuration_failure)
            return render_intake_unavailable(code: "tax_intake_uploads_unavailable", reason: failure)
          end

          content_type = intake_content_type(file)
          return if performed?

          TenantScope.with_public_tax_intake(@organization.id, submission_id) do
            submission = TaxIntakeSubmission.find_by(id: submission_id)
            unless submission && ActiveSupport::SecurityUtils.secure_compare(submission.upload_token_digest, claims.digest)
              next render_tax_denied(:not_found, reason: "Missing or invalid intake upload token", code: "tax_intake_upload_not_found",
                resource_type: "TaxIntakeSubmission")
            end
            next refuse_closed_upload!(submission) unless submission.upload_open?
            next refuse_upload_limit!(submission) unless submission.upload_room?(file.size)

            document = staged_document(submission, file, category: category, content_type: content_type)
            next render_intake_refused(category: "upload", fields: document.errors.attribute_names.map(&:to_s)) unless document.valid?

            store_and_record!(submission, document, file)
          end
          return if performed?

          enqueue_scan(@document)
          render json: {
            document: { id: @document.id, filename: @document.filename, content_type: @document.content_type,
              byte_size: @document.byte_size, category: @document.category, scan_status: @document.scan_status },
            upload_limits: upload_limits(@submission.upload_files_count, @submission.upload_bytes_total)
          }, status: :created
        end

        private

        def tax_audit_actor_type
          "public_intake"
        end

        def tax_audit_user
          nil
        end

        def reset_current_context
          yield
        ensure
          Current.finish_action
        end

        def require_tax_isolation!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          PayrollTelemetry.log(:error, "tax_isolation_unavailable", error_class: error.class.name,
            controller: controller_path, request_id: request.request_id)
          render json: ISOLATION_UNAVAILABLE, status: :service_unavailable
        end

        def set_request_context
          Current.request_id = request.request_id
          Current.ip_address = request.remote_ip
          Current.user_agent = request.user_agent
        end

        # The site behind the request's Origin, then the organization's switch
        # and entitlement, all read before any Tax scope.
        def resolve_intake_organization!
          site = WebsiteHostRegistry.resolve_origin(request.headers["Origin"])
          unless site && site[:company_id].nil? && site[:active_capabilities].include?(WebsiteHostRegistry::TAX_INTAKE_CAPABILITY)
            return render_tax_denied(:not_found, reason: "Public tax intake isn't offered on this host", code: "tax_intake_unavailable")
          end

          @tenant_site_id = site.fetch(:tenant_site_id)
          @tax_audit_organization_id = site.fetch(:organization_id)
          unless public_intake_enabled?(@tax_audit_organization_id)
            return render_tax_denied(:forbidden, reason: "org.tax_practice.public_intake is off or not entitled",
              code: "tax_intake_disabled", metadata: { tenant_site_id: @tenant_site_id })
          end

          @organization = Organization.find_by(id: @tax_audit_organization_id)
          return if @organization&.active?

          render_tax_denied(:not_found, reason: "Organization is missing or inactive", code: "tax_intake_unavailable")
        end

        def public_intake_enabled?(organization_id)
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) AND ? = ANY (entitled_module_keys) FROM organization_module_runtime_state(?)",
            OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY, TAX_MODULE_KEY, organization_id
          ])
          ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
        end

        # The existing client's id (never anything about them) for staff review.
        def matching_client_id(email)
          sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT tax_intake_match_email_digest(?, ?)", @organization.id, email ])
          ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) }&.to_i
        end

        # The file's type from its bytes: a PDF or photo up to 25 MB, or a
        # logged 422 (returns nil).
        def intake_content_type(file)
          # Refused by name first, so an anonymous caller never reaches the
          # validator's Office/ZIP/OLE parsing.
          unless UPLOAD_EXTENSIONS.include?(File.extname(file.original_filename.to_s).delete_prefix(".").downcase)
            render_intake_refused(category: "upload", fields: %w[file], error: "The file must be a PDF, PNG or JPEG")
            return nil
          end

          content_type = ClientDocumentFileValidator.new(file, max_bytes: TaxIntakeSubmission::MAX_FILE_BYTES,
            max_mb: TaxIntakeSubmission::MAX_FILE_MB).validate!
          return content_type if TaxIntakeSubmission::UPLOAD_CONTENT_TYPES.include?(content_type)

          render_intake_refused(category: "upload", fields: %w[file], error: "The file must be a PDF, PNG or JPEG")
          nil
        rescue ClientDocumentFileValidator::InvalidFile => error
          render_intake_refused(category: "upload", fields: %w[file], error: "The file #{error.message}")
          nil
        end

        def staged_document(submission, file, category:, content_type:)
          filename = display_filename(file.original_filename)
          TaxReturnDocument.new(organization: @organization, tax_intake_submission: submission, category: category,
            client_visible: true, filename: filename, content_type: content_type, byte_size: file.size,
            checksum_sha256: TaxDocumentStorage.sha256_io(file.tempfile), scan_status: "pending", upload_source: "public_intake",
            quarantine_key: TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: @organization.id,
              tax_intake_submission_id: submission.id, filename: filename))
        end

        # Quarantine first, then (with the submission locked and rechecked) the
        # row, the upload counters and the audit entry in one transaction; if
        # anything fails or the token closed meanwhile, the quarantined object
        # is removed.
        def store_and_record!(submission, document, file)
          storage = TaxDocumentStorage.new
          storage.put_quarantine(document.quarantine_key, file.tempfile, content_type: document.content_type,
            checksum: document.checksum_sha256)
        rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
          render_intake_unavailable(code: "tax_intake_storage_unavailable", reason: "Tax document storage is unavailable",
            detail: error.class.name)
        else
          begin
            refusal = nil
            locked = nil
            TaxIntakeSubmission.transaction do
              # FOR UPDATE passes the intake update policy only while the token
              # is open, so a token revoked since the check finds nothing here.
              locked = TaxIntakeSubmission.lock.find_by(id: submission.id)
              refusal = if locked.nil? || !locked.upload_open? then :closed
              elsif !locked.upload_room?(document.byte_size) then :limit
              end
              raise ActiveRecord::Rollback if refusal

              document.save!
              locked.update!(upload_files_count: locked.upload_files_count + 1,
                upload_bytes_total: locked.upload_bytes_total + document.byte_size)
              record_tax_audit!("upload", resource: document, metadata: { tax_intake_submission_id: submission.id,
                category: document.category, byte_size: document.byte_size, content_type: document.content_type,
                scan_status: document.scan_status })
              @submission = locked
            end
          rescue StandardError
            discard_quarantine(storage, document)
            raise
          end
          return @document = document unless refusal

          discard_quarantine(storage, document)
          refusal == :closed ? refuse_closed_upload!(submission) : refuse_upload_limit!(locked)
        end

        def discard_quarantine(storage, document)
          storage.delete(document.quarantine_key)
        rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
          PayrollTelemetry.log(:warn, "tax_intake_storage_cleanup_failed", organization_id: @organization.id,
            error_class: error.class.name, request_id: request.request_id)
        end

        # The upload has committed; a failed enqueue leaves it pending for the
        # recovery sweep.
        def enqueue_scan(document)
          ScanTaxReturnDocumentJob.perform_later(document.id, document.organization_id)
        rescue StandardError => error
          PayrollTelemetry.log(:error, "tax_document_scan_enqueue_failed", tax_return_document_id: document.id,
            organization_id: document.organization_id, error_class: error.class.name)
        end

        def refuse_closed_upload!(submission)
          render_tax_denied(:forbidden, event_category: "upload", reason: "The intake upload token is revoked or expired",
            code: "tax_intake_upload_closed", resource_type: "TaxIntakeSubmission", resource_id: submission.id)
        end

        def refuse_upload_limit!(submission)
          record_tax_audit!("upload", outcome: "denied", http_status: 422, reason: "Intake upload limit reached",
            resource_type: "TaxIntakeSubmission", resource_id: submission.id,
            metadata: { code: "tax_intake_upload_limit", upload_files_count: submission.upload_files_count })
          render json: { error: "This submission has reached its upload limit.", code: "tax_intake_upload_limit",
            upload_limits: upload_limits(submission.upload_files_count, submission.upload_bytes_total) },
            status: :unprocessable_content
        end

        # A refused request (422), logged with the invalid field names only.
        def render_intake_refused(category:, fields:, error: "Check the highlighted fields and try again",
                                  status: :unprocessable_content)
          fields = fields.map(&:to_s).uniq.sort
          http_status = Rack::Utils.status_code(status)
          record_tax_audit!(category, outcome: "denied", http_status: http_status, reason: error, resource_type: "TaxIntakeSubmission",
            metadata: { code: "tax_intake_invalid", invalid_fields: fields })
          render json: { error: error, code: "tax_intake_invalid", fields: fields }, status: http_status
        end

        # A 503 written to tax_audit_logs before it's rendered.
        def render_intake_unavailable(code:, reason:, detail: nil)
          record_tax_audit!("upload", outcome: "error", http_status: 503, reason: reason, resource_type: "TaxIntakeSubmission",
            metadata: { code: code, error_class: detail }.compact)
          render json: { error: "Uploads are temporarily unavailable. Try again shortly.", code: code }, status: :service_unavailable
        end

        def upload_limits(files_count, bytes_total)
          {
            max_files: TaxIntakeSubmission::MAX_FILES, max_total_bytes: TaxIntakeSubmission::MAX_TOTAL_BYTES,
            max_file_bytes: TaxIntakeSubmission::MAX_FILE_BYTES, allowed_content_types: TaxIntakeSubmission::UPLOAD_CONTENT_TYPES,
            files_remaining: TaxIntakeSubmission::MAX_FILES - files_count,
            bytes_remaining: TaxIntakeSubmission::MAX_TOTAL_BYTES - bytes_total
          }
        end

        # The file's own name without any path or control characters.
        def display_filename(name)
          base = File.basename(name.to_s.tr("\\", "/")).gsub(/[[:cntrl:]]/, "").squish
          base = "upload" if base.blank? || base.match?(/\A\.+\z/)
          base.last(255)
        end
      end
    end
  end
end
