# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The organization's Tax Practice settings (#978): the transmittal
      # number prefix, the firm details printed on Tax PDFs, the default tax
      # year and which transmittal changes add a notification. Tax admins
      # only, to read and to change.
      #
      # A read never writes: an organization without saved settings gets the
      # defaults (saved: false). An edit locks the organization's settings row
      # (creating it if missing), so it waits for any transmittal being
      # numbered and never loses a concurrent edit. An edit that changes
      # nothing is logged as a read and saves nothing.
      class PracticeSettingsController < BaseController
        before_action :require_tax_admin!

        # GET /api/v1/tax_practice/settings
        def show
          tax_audit("read", resource_type: "TaxPracticeSetting")
          render json: { settings: TaxTransmittalPayload.settings(TaxPracticeSetting.current_for(tax_organization), organization: tax_organization) }
        end

        # PATCH /api/v1/tax_practice/settings
        def update
          setting = nil
          changed = TaxPracticeSetting.transaction do
            setting = TaxPracticeSetting.lock_for!(tax_organization)
            setting.assign_normalized(setting_params)
            # Leaves no defaults row behind for an edit that changes nothing.
            raise ActiveRecord::Rollback unless setting.changed?

            setting.save!
            record_tax_audit!("mutation", resource: setting,
              metadata: { changed_fields: (setting.saved_changes.keys - %w[id updated_at created_at]).sort })
            true
          end
          unless changed
            setting = TaxPracticeSetting.current_for(tax_organization)
            tax_audit("read", resource_type: "TaxPracticeSetting", metadata: { unchanged: true })
          end
          render json: { settings: TaxTransmittalPayload.settings(setting, organization: tax_organization) }
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_practice_settings_invalid", record: error.record)
        end

        private

        def setting_params
          params.require(:settings).permit(*TaxPracticeSetting::EDITABLE)
        end
      end
    end
  end
end
