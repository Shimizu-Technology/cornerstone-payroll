# frozen_string_literal: true

module PlatformEntitlements
  class OrganizationView
    attr_reader :organization, :record

    def initialize(organization, record)
      @organization = organization
      @record = record
    end

    def assigned?
      record.present?
    end

    def legacy?
      !assigned?
    end

    def enforcement_mode
      record&.enforcement_mode || ADVISORY
    end

    def enforced?
      enforcement_mode == ENFORCED
    end

    def enabled_module_keys
      record ? Array(record.enabled_module_keys) : []
    end

    def module_keys
      record ? record.module_keys : []
    end

    def entitled?(module_key)
      module_keys.include?(module_key)
    end

    def permits?(module_key)
      !enforced? || entitled?(module_key)
    end

    # A legacy organization's client limit is organizations.client_limit; an
    # assigned one keeps both in step, with the entitlement as the source.
    def limits
      stored = record ? record.limits.to_h : {}
      {
        "client_limit" => stored.key?("client_limit") ? stored["client_limit"] : organization&.client_limit,
        "staff_seat_limit" => stored["staff_seat_limit"],
        "seasonal_seat_limit" => stored.fetch("seasonal_seat_limit", OrganizationEntitlement::DEFAULT_SEASONAL_SEAT_LIMIT),
        "custom_domain_limit" => stored["custom_domain_limit"]
      }
    end

    def seasonal_seats_active_until
      record&.seasonal_seats_active_until
    end

    def version
      record&.version
    end

    def effective_on
      record&.effective_on
    end
  end
end
