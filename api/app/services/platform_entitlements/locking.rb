# frozen_string_literal: true

module PlatformEntitlements
  # Canonical organization lock helper shared by entitlement writers.
  # Delegates to OrganizationLock so all entitlement writes participate in the
  # per-transaction lock strength lattice and lock-order checks.
  module Locking
    private

    def lock_organization(organization_id, mode:)
      mode_sql = case mode
      when :for_no_key_update then "FOR NO KEY UPDATE"
      when :for_share then "FOR SHARE"
      else
        raise ArgumentError, "Unsupported organization lock mode: #{mode.inspect}"
      end

      OrganizationLock.acquire!(organization_id, mode: mode_sql)
    end
  end
end
