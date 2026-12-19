# frozen_string_literal: true

module PlatformEntitlements
  class CompanyView
    attr_reader :company, :record, :organization_view

    def initialize(company, record, organization_view)
      @company = company
      @record = record
      @organization_view = organization_view
    end

    def practice_copy?
      company.practice_copy?
    end

    def assigned?
      record.present?
    end

    # Legacy / plan not assigned: a real or demo company with no current row.
    def legacy?
      !assigned? && !practice_copy?
    end

    def enforcement_mode
      record&.enforcement_mode || ADVISORY
    end

    def enforced?
      enforcement_mode == ENFORCED
    end

    def plan_key
      record&.plan_key
    end

    def addon_module_keys
      record ? Array(record.addon_module_keys) : []
    end

    def payer_type
      record&.payer_type
    end

    def limits
      record ? record.limits.to_h : {}
    end

    # Company-scoped modules. Core Payroll is always included except on a
    # practice copy, which holds no entitlements.
    def module_keys
      return [] if practice_copy?

      record ? record.module_keys : %w[core.payroll]
    end

    def entitled?(module_key)
      return organization_view.entitled?(module_key) if PlatformModuleCatalog.scope_of(module_key) == :organization

      module_keys.include?(module_key)
    end

    def enforced_for?(scope)
      scope.to_sym == :organization ? organization_view.enforced? : enforced?
    end

    def permits?(module_key)
      !enforced_for?(PlatformModuleCatalog.scope_of(module_key)) || entitled?(module_key)
    end

    # Owning module, or any also_entitled_by module (Firm Operations covers
    # Register Import).
    def switch_entitled?(switch_key)
      definition = PlatformModuleCatalog.switch_definition(switch_key)
      [ definition[:owning_module], *definition[:also_entitled_by] ].any? { |module_key| entitled?(module_key) }
    end

    def switch_enforced?(switch_key)
      enforced_for?(PlatformModuleCatalog.enforcement_scope_for_switch(switch_key))
    end

    def permits_switch?(switch_key)
      !switch_enforced?(switch_key) || switch_entitled?(switch_key)
    end

    COMBINED_STATUSES = %w[not_in_plan entitled_off_readiness_pending entitled_ready active].freeze

    # One switch's entitlement and readiness, as the Package screen shows it.
    # An open switch is active whatever its plan (turning off stays allowed);
    # an advisory scope never reports not_in_plan, so advisory: true tells
    # the screen the plan isn't enforced yet.
    def switch_status(switch_key, on:, readiness_pending:)
      scope = PlatformModuleCatalog.enforcement_scope_for_switch(switch_key)
      mode = scope == :organization ? organization_view.enforcement_mode : enforcement_mode
      combined = if on
        "active"
      elsif !permits_switch?(switch_key)
        "not_in_plan"
      elsif readiness_pending
        "entitled_off_readiness_pending"
      else
        "entitled_ready"
      end
      {
        owning_module: PlatformModuleCatalog.owning_module(switch_key),
        also_entitled_by: PlatformModuleCatalog.switch_definition(switch_key)[:also_entitled_by],
        entitled: switch_entitled?(switch_key), enforcement_mode: mode, enforcement_scope: scope.to_s,
        advisory: mode == ADVISORY, combined_status: combined
      }
    end

    def version
      record&.version
    end

    def effective_on
      record&.effective_on
    end
  end
end
