# frozen_string_literal: true

module CloseoutChecklists
  # Reads and replaces an organization's close-out checklist defaults.
  # Changes apply to runs committed afterwards; existing run items keep the
  # values they were generated with.
  class OrganizationDefaultsService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end

    class << self
      def allowed?(actor, organization)
        OrganizationModuleSwitchService.allowed?(actor, organization)
      end

      def status_for(organization)
        record = OrganizationFulfillmentStepDefault.find_by(organization_id: organization.id)
        {
          organization_id: organization.id,
          organization_name: organization.name,
          generation: generation_status(organization),
          core_step_defaults: record&.core_step_defaults || {},
          resolved_core_steps: resolved_core_steps(record),
          platform_core_step_defaults: Catalog::PLATFORM_CORE_STEP_DEFAULTS,
          custom_item_templates: record&.custom_item_templates || [],
          updated_at: record&.updated_at&.iso8601,
          updated_by_name: record&.updated_by&.then { |user| user.name.presence || user.email },
          catalog: catalog
        }
      end

      # Each of core_step_defaults and custom_item_templates, when given,
      # replaces the stored value as a whole.
      def update!(organization, actor:, core_step_defaults: :unchanged, custom_item_templates: :unchanged)
        Current.prevent_view_as_side_effects!
        raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, organization)
        if core_step_defaults == :unchanged && custom_item_templates == :unchanged
          raise Invalid, "Send core step defaults, custom item templates, or both"
        end

        OrganizationFulfillmentStepDefault.transaction do
          locked_organization = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
          raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(actor, locked_organization)

          record = OrganizationFulfillmentStepDefault.lock.find_or_initialize_by(organization_id: locked_organization.id)
          before = snapshot(record)
          record.core_step_defaults = normalize_core_step_defaults(core_step_defaults) unless core_step_defaults == :unchanged
          record.custom_item_templates = normalize_templates(custom_item_templates) unless custom_item_templates == :unchanged
          next record unless record.new_record? || record.changed?

          record.updated_by = actor
          record.save!
          AuditLog.record!(
            user: actor,
            organization_id: locked_organization.id,
            company_id: nil,
            action: "organization_checklist_defaults#updated",
            record_type: "OrganizationFulfillmentStepDefault",
            record_id: record.id,
            subject_name: locked_organization.name,
            event_category: "configuration",
            metadata: { "before_values" => before, "after_values" => snapshot(record) }
          )
          record
        end
      end

      private

      def generation_status(organization)
        permitted = PlatformEntitlements::FirmOperations.permits?(organization)
        switch_on = OrganizationModuleSwitchService.on?(organization, OrganizationModuleSwitch::FIRM_OPS_KEY)
        { firm_ops_permitted: permitted, firm_ops_switch_on: switch_on, active: permitted && switch_on }
      end

      # What a company without its own step rows gets.
      def resolved_core_steps(record)
        FulfillmentStepDefaultsResolver.call(nil, company_defaults: {}, organization_defaults: record)
          .map { |step| step.except("default_assignee_id") }
      end

      def catalog
        {
          core_step_keys: Catalog::CORE_STEP_KEYS,
          auto_check_signals: Catalog::AUTO_CHECK_SIGNALS,
          categories: Catalog::CATEGORIES,
          due_offset_range: [ Catalog::DUE_OFFSET_RANGE.min, Catalog::DUE_OFFSET_RANGE.max ],
          company_item_key_prefix: Catalog::COMPANY_ITEM_KEY_PREFIX
        }
      end

      def snapshot(record)
        { "core_step_defaults" => record.core_step_defaults, "custom_item_templates" => record.custom_item_templates }
      end

      def normalize_core_step_defaults(value)
        value = plain(value)
        raise Invalid, "Core step defaults must be a JSON object" unless value.is_a?(Hash)

        value.transform_keys(&:to_s).to_h { |step_key, settings| [ step_key, settings.is_a?(Hash) ? settings.transform_keys(&:to_s) : settings ] }
      end

      def normalize_templates(value)
        value = plain(value)
        raise Invalid, "Custom item templates must be a JSON array" unless value.is_a?(Array)

        value.map do |template|
          next template unless template.is_a?(Hash)

          template = template.transform_keys(&:to_s)
          template["label"] = template["label"].strip if template["label"].is_a?(String)
          template["default_enabled"] = true unless template.key?("default_enabled")
          template["auto_check_signal"] = "none" unless template.key?("auto_check_signal")
          template["proof_required"] = false unless template.key?("proof_required")
          template
        end
      end

      def plain(value)
        value = value.to_unsafe_h if value.is_a?(ActionController::Parameters)
        value.is_a?(Array) ? value.map { |entry| plain(entry) } : value
      end
    end
  end
end
