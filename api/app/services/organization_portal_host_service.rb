# frozen_string_literal: true

module OrganizationPortalHostService
  class Error < StandardError; end
  class Forbidden < Error; end
  class Invalid < Error; end
  class Locked < Error; end

  class << self
    def allowed?(actor, organization)
      OrganizationModuleSwitchService.allowed?(actor, organization)
    end

    def status_for(organization)
      label = organization.portal_host_label
      {
        organization_id: organization.id,
        organization_name: organization.name,
        portal_host_label: label,
        portal_base_domain: TaxPortalOriginRegistry.base_domain,
        portal_host: TaxPortalOriginRegistry.portal_host(label),
        portal_origin: TaxPortalOriginRegistry.portal_origin(label),
        locked: organization.portal_host_label_locked?,
        client_portal_active: OrganizationModuleSwitchService.on?(
          organization,
          OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY
        )
      }
    end

    # Atomically configures or updates organizations.portal_host_label under
    # the canonical Organization lock so concurrent activation of
    # org.tax_practice.client_portal can never race a label edit (#982).
    def update!(organization, portal_host_label:, actor:)
      Current.prevent_view_as_side_effects!
      raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, organization)

      normalized = normalize_label_input!(portal_host_label)

      Organization.transaction do
        locked_organization = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, locked_organization)

        if locked_organization.portal_host_label_locked?
          raise Locked, "Portal host label cannot be changed once the Tax Client Portal has been activated."
        end

        previous_label = locked_organization.portal_host_label
        return locked_organization if previous_label == normalized

        locked_organization.update!(portal_host_label: normalized)

        AuditLog.record!(
          user: actor,
          organization_id: locked_organization.id,
          company_id: nil,
          action: "organization_portal_host#update",
          record_type: "Organization",
          record_id: locked_organization.id,
          subject_name: locked_organization.name,
          event_category: "security",
          metadata: {
            "before_values" => { "portal_host_label" => previous_label },
            "after_values" => { "portal_host_label" => locked_organization.portal_host_label }
          }
        )

        locked_organization
      end
    rescue ActiveRecord::RecordNotUnique
      raise Invalid, "Portal host label has already been taken"
    end

    private

    def normalize_label_input!(value)
      return nil if value.nil?
      raise Invalid, "Portal host label must be a string" unless value.is_a?(String)

      value.strip.downcase.presence
    end
  end
end
