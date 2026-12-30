# frozen_string_literal: true

# The company lock chain for a portal thread or message write, shared by the
# staff and client namespaces. A client write goes through
# ClientPortalAccess#client_portal_write_locks, which re-checks the client
# portal entitlement and the person's access inside the lock; a staff write
# keeps the default chain.
module PortalWriteLocks
  extend ActiveSupport::Concern

  private

  def with_portal_write_locks(company, &)
    if is_a?(ClientPortalAccess)
      client_portal_write_locks(company, expected_organization_id: authorized_company_organization_id, &)
    else
      ModuleSwitch.with_open_locks(company, [], expected_organization_id: authorized_company_organization_id, &)
    end
  end
end
