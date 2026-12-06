# frozen_string_literal: true

module PlatformEntitlements
  # Canonical organization lock helper shared by entitlement writers.
  # Encapsulated here so rebasing onto OrganizationLock is a single-line swap.
  module Locking
    private

    def lock_organization(organization_id, mode:)
      clause = case mode
      when :for_no_key_update then "FOR NO KEY UPDATE"
      when :for_share then "FOR SHARE"
      else
        raise ArgumentError, "Unsupported organization lock mode: #{mode.inspect}"
      end

      Organization.lock(clause).find(organization_id)
    end
  end
end
