# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Organization-scoped authoring, approval, publishing, and private
      # screenshot management for "What's new" release notes.
      #
      # Capabilities (StaffRolePolicy):
      # - manage_release_notes (super_admin, org_admin): list, create, edit,
      #   delete draft, upload/view/delete screenshots, publish, unpublish, import_drafts
      # - approve_release_notes (super_admin): approve client_portal notes
      class ReleaseNotesController < BaseController
        STALE_NOTE_MESSAGE = "This note changed since you opened it, review it again"

        skip_before_action :enforce_company_access!
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :forbid_view_as!
        before_action :forbid_write_maintenance!, except: %i[index show screenshot]
        before_action :set_target_organization
        before_action :set_release_note, only: %i[show update destroy approve publish unpublish create_screenshot screenshot destroy_screenshot]

        # GET /api/v1/admin/release_notes
        def index
          skip_default_audit_log!
          scope = ReleaseNote.for_organization(@target_organization)
            .includes(:release_note_screenshots, :approved_by, :created_by, :updated_by, :published_by)
            .order(released_on: :desc, updated_at: :desc, id: :desc)

          if params[:status].present? && ReleaseNote::STATUSES.include?(params[:status].to_s)
            scope = scope.where(status: params[:status].to_s)
          end
          if params[:audience].present? && ReleaseNote::ACTIVE_AUDIENCES.include?(params[:audience].to_s)
            scope = scope.where(audience: params[:audience].to_s)
          end

          policy = ReleaseNotePolicy.new(current_user, organization: @target_organization)
          render json: {
            release_notes: scope.map { |note| ReleaseNotes::Presenter.admin_json(note) },
            gate_options: ReleaseNotes::Presenter.gate_options,
            permissions: {
              can_approve: policy.can_approve?
            }
          }
        end

        # GET /api/v1/admin/release_notes/:id
        def show
          skip_default_audit_log!
          render json: {
            release_note: ReleaseNotes::Presenter.admin_json(@release_note)
          }
        end

        # POST /api/v1/admin/release_notes
        def create
          skip_default_audit_log!
          attrs = release_note_params.to_h
          note = ReleaseNote.new(
            attrs.merge(
              organization: @target_organization,
              status: "draft",
              created_by: current_user,
              updated_by: current_user
            )
          )

          unless note.save
            return render json: { error: note.errors.full_messages.to_sentence, details: note.errors.messages },
              status: :unprocessable_content
          end

          record_audit!(note, "release_notes#create", metadata: {
            audience: note.audience,
            category: note.category,
            status: note.status,
            external_key: note.external_key
          }.compact)

          render json: { release_note: ReleaseNotes::Presenter.admin_json(note.reload) }, status: :created
        end

        # PATCH /api/v1/admin/release_notes/:id
        def update
          skip_default_audit_log!
          attrs = release_note_params.to_h
          error_response = nil

          @release_note.with_lock do
            previous_status = @release_note.status
            previous_audience = @release_note.audience

            if @release_note.published? && attrs.key?("audience") && attrs["audience"].to_s != @release_note.audience
              error_response = {
                json: { error: "Unpublish this release note before changing its audience" },
                status: :unprocessable_content
              }
              next
            end

            if @release_note.client_portal? && @release_note.published? && !can_approve_notes?
              error_response = {
                json: {
                  error: "Only super admins can edit a published client-facing note. Unpublish it first to edit as a draft."
                },
                status: :forbidden
              }
              next
            end

            @release_note.assign_attributes(attrs.merge(updated_by: current_user))
            approval_reset = false

            if @release_note.client_portal?
              if @release_note.approved? && @release_note.changed?
                @release_note.status = "draft"
                @release_note.approved_by = nil
                @release_note.approved_at = nil
                approval_reset = true
              elsif @release_note.published? && @release_note.changed? && can_approve_notes?
                @release_note.approved_by = current_user
                @release_note.approved_at = Time.current
              end
            elsif @release_note.approved?
              # Moving an approved client note to firm_staff returns it to draft.
              @release_note.status = "draft"
              @release_note.approved_by = nil
              @release_note.approved_at = nil
              approval_reset = true
            end

            unless @release_note.save
              error_response = {
                json: { error: @release_note.errors.full_messages.to_sentence, details: @release_note.errors.messages },
                status: :unprocessable_content
              }
              next
            end

            record_audit!(@release_note, "release_notes#update", metadata: {
              previous_status: previous_status,
              status: @release_note.status,
              previous_audience: previous_audience,
              audience: @release_note.audience,
              approval_reset: approval_reset
            })
          end

          return render(**error_response) if error_response

          render json: { release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload) }
        rescue ActiveRecord::StaleObjectError
          render json: {
            error: STALE_NOTE_MESSAGE,
            code: "stale_release_note",
            release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload)
          }, status: :conflict
        end

        # DELETE /api/v1/admin/release_notes/:id
        def destroy
          skip_default_audit_log!
          storage_keys = []
          error_response = nil

          @release_note.with_lock do
            unless @release_note.draft?
              error_response = {
                json: { error: "Unpublish or return this release note to draft before deleting it" },
                status: :unprocessable_content
              }
              next
            end

            storage_keys = @release_note.release_note_screenshots.pluck(:storage_key)
            note_id = @release_note.id
            note_title = @release_note.title
            org_id = @release_note.organization_id
            audience = @release_note.audience

            @release_note.destroy!

            AuditLog.record!(
              user: current_user,
              organization_id: org_id,
              company_id: nil,
              action: "release_notes#destroy",
              record_type: "ReleaseNote",
              record_id: note_id,
              subject_name: note_title,
              event_category: "activity",
              metadata: { audience: audience, deleted_screenshots: storage_keys.size }
            )
          end

          return render(**error_response) if error_response

          storage = ReleaseNotes::ScreenshotStorageService.new
          storage_keys.each { |key| storage.delete_object(key) }

          head :no_content
        end

        # POST /api/v1/admin/release_notes/:id/approve
        def approve
          skip_default_audit_log!
          expected_lock_version = parse_expected_lock_version
          if expected_lock_version.nil? || expected_lock_version == :invalid
            return render json: { error: "lock_version is required to approve a release note" },
              status: :unprocessable_content
          end

          error_response = nil

          @release_note.with_lock do
            unless @release_note.client_portal?
              error_response = {
                json: { error: "Only client-facing release notes require approval" },
                status: :unprocessable_content
              }
              next
            end

            if @release_note.lock_version != expected_lock_version
              error_response = {
                json: {
                  error: STALE_NOTE_MESSAGE,
                  code: "stale_release_note",
                  release_note: ReleaseNotes::Presenter.admin_json(@release_note)
                },
                status: :conflict
              }
              next
            end

            previous_status = @release_note.status
            @release_note.approve!(by: current_user)

            record_audit!(@release_note, "release_notes#approve", metadata: {
              audience: @release_note.audience,
              previous_status: previous_status,
              status: @release_note.status
            })
          end

          return render(**error_response) if error_response

          render json: { release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence, details: e.record.errors.messages },
            status: :unprocessable_content
        end

        # POST /api/v1/admin/release_notes/:id/publish
        def publish
          skip_default_audit_log!
          error_response = nil

          @release_note.with_lock do
            if @release_note.published?
              error_response = {
                json: {
                  error: "Release note is already published",
                  code: "already_published",
                  release_note: ReleaseNotes::Presenter.admin_json(@release_note)
                },
                status: :conflict
              }
              next
            end

            previous_status = @release_note.status
            @release_note.publish!(by: current_user)

            record_audit!(@release_note, "release_notes#publish", metadata: {
              audience: @release_note.audience,
              previous_status: previous_status,
              status: @release_note.status
            })
          end

          return render(**error_response) if error_response

          render json: { release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence, details: e.record.errors.messages },
            status: :unprocessable_content
        end

        # POST /api/v1/admin/release_notes/:id/unpublish
        def unpublish
          skip_default_audit_log!
          error_response = nil

          @release_note.with_lock do
            unless @release_note.published?
              error_response = {
                json: { error: "Release note is not published" },
                status: :unprocessable_content
              }
              next
            end

            previous_status = @release_note.status
            @release_note.unpublish!(by: current_user)

            record_audit!(@release_note, "release_notes#unpublish", metadata: {
              audience: @release_note.audience,
              previous_status: previous_status,
              status: @release_note.status
            })
          end

          return render(**error_response) if error_response

          render json: { release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence, details: e.record.errors.messages },
            status: :unprocessable_content
        end

        # POST /api/v1/admin/release_notes/import_drafts
        def import_drafts
          skip_default_audit_log!
          raw_notes = params[:notes].presence || params[:release_notes].presence || params[:release_note]
          raw_notes = raw_notes.map(&:to_unsafe_h) if raw_notes.is_a?(Array) && raw_notes.all? { |item| item.is_a?(ActionController::Parameters) }
          raw_notes = raw_notes.to_unsafe_h if raw_notes.is_a?(ActionController::Parameters)

          importer = ReleaseNotes::DraftImporter.new(
            organization: @target_organization,
            user: current_user,
            publish_staff: params[:publish_staff]
          )
          result = importer.import!(raw_notes)

          render json: {
            created: result.created.map { |note| ReleaseNotes::Presenter.admin_json(note) },
            skipped: result.skipped.map { |note| ReleaseNotes::Presenter.admin_json(note) },
            counts: {
              created: result.created.size,
              skipped: result.skipped.size
            }
          }, status: result.created.any? ? :created : :ok
        rescue ReleaseNotes::DraftImporter::InvalidInput => e
          render json: { error: e.message }, status: :unprocessable_content
        rescue ReleaseNotes::DraftImporter::ConflictError => e
          render json: { error: e.message, code: "import_conflict" }, status: :conflict
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence, details: e.record.errors.messages },
            status: :unprocessable_content
        end

        # POST /api/v1/admin/release_notes/:id/screenshots
        def create_screenshot
          skip_default_audit_log!
          storage = ReleaseNotes::ScreenshotStorageService.new
          screenshot = nil
          error_response = nil

          begin
            @release_note.with_lock do
              if @release_note.client_portal? && @release_note.published? && !can_approve_notes?
                error_response = {
                  json: {
                    error: "Only super admins can modify screenshots on a published client-facing note. Unpublish it first."
                  },
                  status: :forbidden
                }
                next
              end

              screenshot = storage.attach!(
                note: @release_note,
                file: params[:file],
                caption: params[:caption],
                uploaded_by: current_user
              )

              if @release_note.client_portal? && @release_note.approved? && !can_approve_notes?
                @release_note.revoke_approval!(by: current_user)
              else
                @release_note.touch_for_media_change!(by: current_user)
              end

              record_audit!(@release_note, "release_notes#upload_screenshot", metadata: {
                screenshot_id: screenshot.id,
                content_type: screenshot.content_type,
                byte_size: screenshot.byte_size
              })
            end
          rescue StandardError
            storage.delete_object(screenshot.storage_key) if screenshot&.storage_key.present?
            raise
          end

          return render(**error_response) if error_response

          render json: {
            release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload),
            screenshot_id: screenshot.id
          }, status: :created
        rescue ReleaseNotes::ScreenshotStorageService::InvalidImage => e
          render json: { error: e.message }, status: :unprocessable_content
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence, details: e.record.errors.messages },
            status: :unprocessable_content
        rescue R2StorageService::UploadError, R2StorageService::ConfigurationError => e
          render json: { error: e.message }, status: :unprocessable_content
        end

        # GET /api/v1/admin/release_notes/:id/screenshots/:screenshot_id
        def screenshot
          skip_default_audit_log!
          response.headers["X-Content-Type-Options"] = "nosniff"

          screenshot_id = parse_positive_id(params[:screenshot_id])
          attachment = screenshot_id ? @release_note.release_note_screenshots.find_by(id: screenshot_id) : nil
          return render json: { error: "Screenshot not found" }, status: :not_found unless attachment

          bytes = ReleaseNotes::ScreenshotStorageService.new.download(attachment)
          return render json: { error: "Screenshot not found" }, status: :not_found unless bytes

          send_data bytes,
            filename: attachment.safe_filename,
            type: attachment.content_type,
            disposition: "inline"
        rescue R2StorageService::DownloadError, R2StorageService::ConfigurationError => e
          Rails.logger.warn("[ReleaseNotes::AdminScreenshot] Download failed for screenshot #{attachment&.id}: #{e.class}: #{e.message}")
          render json: { error: "Screenshot could not be loaded right now" }, status: :bad_gateway
        end

        # DELETE /api/v1/admin/release_notes/:id/screenshots/:screenshot_id
        def destroy_screenshot
          skip_default_audit_log!
          storage_key = nil
          error_response = nil

          @release_note.with_lock do
            if @release_note.client_portal? && @release_note.published? && !can_approve_notes?
              error_response = {
                json: {
                  error: "Only super admins can modify screenshots on a published client-facing note. Unpublish it first."
                },
                status: :forbidden
              }
              next
            end

            screenshot_id = parse_positive_id(params[:screenshot_id])
            attachment = screenshot_id ? @release_note.release_note_screenshots.find_by(id: screenshot_id) : nil
            unless attachment
              error_response = {
                json: { error: "Screenshot not found" },
                status: :not_found
              }
              next
            end

            storage_key = attachment.storage_key
            deleted_id = attachment.id
            attachment.destroy!

            if @release_note.client_portal? && @release_note.approved? && !can_approve_notes?
              @release_note.revoke_approval!(by: current_user)
            else
              @release_note.touch_for_media_change!(by: current_user)
            end

            record_audit!(@release_note, "release_notes#delete_screenshot", metadata: {
              screenshot_id: deleted_id
            })
          end

          return render(**error_response) if error_response

          ReleaseNotes::ScreenshotStorageService.new.delete_object(storage_key) if storage_key.present?

          render json: { release_note: ReleaseNotes::Presenter.admin_json(@release_note.reload) }
        end

        private

        def rls_system_reason
          "Manage organization release notes"
        end

        def forbid_view_as!
          return unless Current.view_as_grant

          render json: {
            error: "Release notes administration cannot be accessed while viewing as another user.",
            code: "view_as_forbidden"
          }, status: :forbidden
        end

        def forbid_write_maintenance!
          render_write_maintenance if WriteMaintenance.enabled?
        end

        def set_target_organization
          raw_header = request.headers["X-Organization-Id"].presence
          if raw_header
            org_id = parse_positive_id(raw_header)
            unless org_id
              return render json: { error: "Organization not found" }, status: :not_found
            end

            unless current_user.super_admin? || org_id == current_user.organization_id
              return render json: { error: "You do not have access to this organization" }, status: :forbidden
            end

            @target_organization = Organization.find_by(id: org_id)
          else
            @target_organization = current_user.organization
          end

          return if @target_organization

          render json: { error: "Organization not found" }, status: :not_found
        end

        def set_release_note
          note_id = parse_positive_id(params[:id])
          @release_note = if note_id
            ReleaseNote.for_organization(@target_organization)
              .includes(:release_note_screenshots, :approved_by, :created_by, :updated_by, :published_by)
              .find_by(id: note_id)
          end
          return if @release_note

          render json: { error: "Release note not found" }, status: :not_found
        end

        def can_approve_notes?
          ReleaseNotePolicy.new(current_user, organization: @target_organization).can_approve?
        end

        def release_note_params
          source = params[:release_note].is_a?(ActionController::Parameters) ? params.require(:release_note) : params
          source.permit(
            :title,
            :what_changed,
            :why,
            :where_label,
            :where_path,
            :who_it_affects,
            :audience,
            :category,
            :released_on,
            :module_switch_key,
            :platform_module_key,
            :required_capability,
            :major,
            :external_key
          )
        end

        def record_audit!(note, action, metadata: {})
          AuditLog.record!(
            user: current_user,
            organization_id: note.organization_id,
            company_id: nil,
            action: action,
            record_type: "ReleaseNote",
            record_id: note.id,
            subject_name: note.title,
            event_category: "activity",
            metadata: metadata
          )
        end

        def parse_expected_lock_version
          raw = params[:lock_version]
          raw = params.dig(:release_note, :lock_version) if raw.nil? && params[:release_note].is_a?(ActionController::Parameters)
          return nil if raw.nil? || raw.to_s.strip.empty?

          str = raw.to_s.strip
          return :invalid unless str.match?(/\A\d{1,9}\z/)

          str.to_i
        end

        def parse_positive_id(raw)
          str = raw.to_s.strip
          return nil unless str.match?(/\A[1-9]\d{0,18}\z/)

          value = str.to_i
          value <= (2**63 - 1) ? value : nil
        end
      end
    end
  end
end
