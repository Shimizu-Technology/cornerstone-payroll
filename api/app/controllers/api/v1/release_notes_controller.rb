# frozen_string_literal: true

module Api
  module V1
    # Signed-in "What's new" read API for firm staff and client portal users.
    # Visibility filtering runs server-side against organization, audience,
    # capabilities, platform entitlements, and module switches.
    class ReleaseNotesController < ApplicationController
      include CompanyRlsScoped

      DEFAULT_PER_PAGE = 20
      MAX_PER_PAGE = 50
      MAX_PAGE = 10_000
      MAX_MARK_READ_IDS = ReleaseNotes::Visibility::MAX_MARK_READ_IDS

      before_action :require_release_notes_user!

      # GET /api/v1/release_notes
      def index
        visibility = policy.visibility
        regular = visibility.visible_regular_notes
        earlier = visibility.visible_earlier_changes

        page = parse_positive_int(params[:page], default: 1, max: MAX_PAGE)
        per_page = parse_positive_int(params[:per_page], default: DEFAULT_PER_PAGE, max: MAX_PER_PAGE).clamp(1, MAX_PER_PAGE)
        total_count = regular.size
        total_pages = total_count.zero? ? 1 : (total_count.to_f / per_page).ceil
        offset = (page - 1) * per_page
        page_items = offset >= total_count ? [] : (regular.slice(offset, per_page) || [])

        payload = {
          release_notes: page_items.map { |note| ReleaseNotes::Presenter.as_json(note, unread: visibility.note_unread?(note)) },
          earlier_changes: earlier.map { |note| ReleaseNotes::Presenter.as_json(note, unread: false) },
          pagination: {
            page: page,
            per_page: per_page,
            total_count: total_count,
            total_pages: total_pages,
            has_more: page < total_pages
          },
          unread_count: visibility.unread_count
        }
        payload[:snapshot_unread_note_ids] = visibility.snapshot_unread_note_ids if page == 1

        render json: payload
      end

      # GET /api/v1/release_notes/unread_count
      def unread_count
        visibility = policy.visibility
        count = visibility.unread_count

        render json: {
          unread_count: count,
          has_unread: count.positive?,
          major_note: ReleaseNotes::Presenter.major_banner_json(visibility.major_banner_note)
        }
      end

      # POST /api/v1/release_notes/mark_read
      def mark_read
        visibility = policy.visibility

        if params[:dismiss_major_note_id].present?
          note_id = parse_positive_int(params[:dismiss_major_note_id], default: nil)
          unless note_id && visibility.dismiss_major_note!(note_id)
            return render json: { error: "Release note not found" }, status: :not_found
          end
        else
          raw_ids = params[:note_ids].is_a?(Array) ? params[:note_ids] : []
          if raw_ids.length > MAX_MARK_READ_IDS
            return render json: { error: "Too many note_ids (maximum #{MAX_MARK_READ_IDS})" },
              status: :unprocessable_content
          end

          visibility.mark_read!(note_ids: raw_ids)
        end

        count = visibility.unread_count
        render json: {
          unread_count: count,
          has_unread: count.positive?,
          major_note: ReleaseNotes::Presenter.major_banner_json(visibility.major_banner_note)
        }
      end

      # GET /api/v1/release_notes/:id/screenshots/:screenshot_id
      def screenshot
        response.headers["Cache-Control"] = "private, no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"

        note_id = parse_positive_int(params[:id], default: nil)
        screenshot_id = parse_positive_int(params[:screenshot_id], default: nil)
        return render json: { error: "Screenshot not found" }, status: :not_found unless note_id && screenshot_id

        note = ReleaseNote.active.for_organization(policy.organization).find_by(id: note_id)
        return render json: { error: "Screenshot not found" }, status: :not_found unless policy.can_view_screenshot?(note)

        attachment = note.release_note_screenshots.find_by(id: screenshot_id)
        return render json: { error: "Screenshot not found" }, status: :not_found unless attachment

        bytes = ReleaseNotes::ScreenshotStorageService.new.download(attachment)
        return render json: { error: "Screenshot not found" }, status: :not_found unless bytes

        send_data bytes,
          filename: attachment.safe_filename,
          type: attachment.content_type,
          disposition: "inline"
      rescue R2StorageService::DownloadError, R2StorageService::ConfigurationError => e
        Rails.logger.warn("[ReleaseNotes::Screenshot] Download failed for screenshot #{attachment&.id}: #{e.class}: #{e.message}")
        render json: { error: "Screenshot could not be loaded right now" }, status: :bad_gateway
      end

      private

      def policy
        @policy ||= ReleaseNotePolicy.new(current_user, company: current_company)
      end

      def require_release_notes_user!
        unless current_user
          return render json: { error: "Not authenticated" }, status: :unauthorized
        end

        return if policy.can_view_feed?

        render json: { error: "Release notes are not available for this account" }, status: :forbidden
      end

      def rls_system_reason
        return unless current_user&.staff_member?

        "Evaluate release note visibility across the staff member's accessible companies"
      end

      def parse_positive_int(raw, default:, max: nil)
        return default if raw.blank?

        str = raw.to_s.strip
        return default unless str.match?(/\A[1-9]\d*\z/)
        return max if max && (str.length > max.to_s.length || str.to_i > max)
        return default if max.nil? && str.length > 18

        str.to_i
      end
    end
  end
end
