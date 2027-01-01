# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The organization's Tax Practice settings (#978): the transmittal
      # number prefix, the firm details printed on Tax PDFs, the default tax
      # year and which transmittal changes add a notification. Tax admins
      # only, to read and to change. Also makes front-desk tablet codes.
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
          region_policy_denied = false
          changed = TaxPracticeSetting.transaction do
            setting = TaxPracticeSetting.lock_for!(tax_organization)
            previous_policy = setting.hosting_region_policy
            previous_self_approval = setting.self_approval_policy
            permitted = normalized_setting_params
            setting.assign_normalized(permitted)
            if setting.will_save_change_to_hosting_region_policy? && !current_user.super_admin?
              region_policy_denied = true
              raise ActiveRecord::Rollback
            end
            # Leaves no defaults row behind for an edit that changes nothing.
            raise ActiveRecord::Rollback unless setting.changed?

            setting.save!
            changed_fields = (setting.saved_changes.keys - %w[id updated_at created_at]).sort
            metadata = { changed_fields: changed_fields }
            if changed_fields.include?("hosting_region_policy")
              metadata[:previous_hosting_region_policy] = previous_policy
              metadata[:hosting_region_policy] = setting.hosting_region_policy
            end
            if changed_fields.include?("self_approval_policy")
              metadata[:previous_self_approval_policy] = previous_self_approval
              metadata[:self_approval_policy] = setting.self_approval_policy
            end
            record_tax_audit!("mutation", resource: setting, metadata: metadata)
            true
          end
          if region_policy_denied
            return render_tax_denied(
              :forbidden,
              reason: "Only a platform administrator can change the hosting region policy",
              code: "hosting_region_policy_super_admin_required"
            )
          end
          unless changed
            setting = TaxPracticeSetting.current_for(tax_organization)
            tax_audit("read", resource_type: "TaxPracticeSetting", metadata: { unchanged: true })
          end
          render json: { settings: TaxTransmittalPayload.settings(setting, organization: tax_organization) }
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_practice_settings_invalid", record: error.record)
        end

        # POST /api/v1/tax_practice/settings/front_desk_code
        # A new front-desk tablet code (TaxIntakeOfficeToken). It is shown
        # once and never stored or logged; the audit row records only that a
        # code was made and when it expires.
        def front_desk_code
          token, expires_at = TaxIntakeOfficeToken.issue(organization_id: tax_organization.id)
          record_tax_audit!("mutation", action: "tax_intake.front_desk_code_created", resource_type: "TaxIntakeOfficeToken",
            metadata: { expires_at: expires_at.iso8601 })
          render json: { front_desk_code: { code: token, expires_at: expires_at.iso8601 } }, status: :created
        end

        private

        def setting_params
          params.require(:settings).permit(*TaxPracticeSetting::EDITABLE)
        end

        def normalized_setting_params
          attrs = setting_params.to_h
          if attrs.key?("contractor_notice_acknowledged_at") && attrs["contractor_notice_acknowledged_at"].present?
            attrs["contractor_notice_acknowledged_at"] = Time.current
          end
          attrs
        end
      end
    end
  end
end
