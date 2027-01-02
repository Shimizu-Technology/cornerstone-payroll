# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # The acting contact's own email notification preference (#984), kept on
      # their tax_client_account_links row, so a spouse or representative never
      # changes the taxpayer's master record. { notification_preference:
      # "email" | "action_needed" | "none" }; action_needed is only emails
      # about something to do or a return that is ready. emails_on_hold says the
      # firm's client emails aren't going out at all, whatever the cause
      # (TaxReturns::StageNotice.gate_reason, the gate they pass), so the page
      # doesn't promise one.
      #
      # View-only links (Form 8821, §7216 disclosure consent) can read it but
      # never change it (403 portal_view_only_link). In SQL the portal may
      # update only its acting link, and only this column.
      class PreferencesController < BaseController
        # GET /api/v1/tax_portal/preferences
        def show
          link = acting_link
          return render_link_not_found("read") unless link

          tax_audit("read", resource: link)
          render json: { preferences: payload(link) }
        end

        # PATCH /api/v1/tax_portal/preferences
        def update
          if ::TaxPortal::LinkPermissions.view_only?(current_portal_link)
            return render_tax_denied(:forbidden, event_category: "mutation", resource_type: "TaxClientAccountLink",
              resource_id: current_portal_link.id.to_s, code: ::TaxPortal::LinkPermissions::VIEW_ONLY_CODE,
              reason: "View-only portal links can't change preferences")
          end

          value = requested_preference
          unless TaxClientAccountLink::NOTIFICATION_PREFERENCES.include?(value)
            record_tax_audit!("mutation", outcome: "denied", http_status: 422, reason: "Unknown notification preference",
              resource_type: "TaxClientAccountLink", resource_id: current_portal_link.id.to_s,
              metadata: { code: "invalid_notification_preference", invalid_fields: %w[notification_preference] })
            return render json: { error: "notification_preference must be email, action_needed or none",
              code: "invalid_notification_preference" }, status: :unprocessable_content
          end

          link = nil
          TaxClientAccountLink.transaction do
            # One locked read, so a link revoked meanwhile is a logged 404.
            link = acting_links.lock.find_by(id: current_portal_link.id)
            next unless link

            link.update!(notification_preference: value)
            next unless link.saved_change_to_notification_preference?

            record_tax_audit!("mutation", resource: link, metadata: { changed_fields: %w[notification_preference],
              notification_preference: link.notification_preference })
          end
          return render_link_not_found("mutation") unless link

          tax_audit("read", resource: link, metadata: { unchanged: true }) unless link.saved_changes?
          render json: { preferences: payload(link) }
        end

        private

        def acting_link
          acting_links.find_by(id: current_portal_link.id)
        end

        def acting_links
          TaxClientAccountLink.for_organization(current_portal_link.organization_id).active
            .where(tax_client_id: current_portal_link.tax_client_id)
        end

        def requested_preference
          body = params[:preferences].respond_to?(:key?) ? params[:preferences] : params
          body[:notification_preference].to_s.strip.downcase
        end

        def payload(link)
          {
            link_id: link.id, notification_preference: link.notification_preference,
            options: TaxClientAccountLink::NOTIFICATION_PREFERENCES,
            editable: !::TaxPortal::LinkPermissions.view_only?(current_portal_link),
            emails_on_hold: ::TaxReturns::StageNotice.gate_reason(portal_organization).present?
          }
        end

        def render_link_not_found(category)
          render_tax_denied(:not_found, event_category: category, resource_type: "TaxClientAccountLink",
            reason: "Acting Tax Client Portal link not found or inactive")
        end
      end
    end
  end
end
