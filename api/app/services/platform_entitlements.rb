# frozen_string_literal: true

# The single read boundary for platform entitlements. Every feature gate asks
# here instead of reading organization_entitlements or company_entitlements
# directly.
#
# A tenant with no current row is legacy/unassigned and stays advisory, even
# a company inside an enforced organization, so live workflows keep running
# until a platform admin assigns a plan. Company-scoped modules enforce on the
# company's mode; organization-scoped modules (and staff seat limits) enforce
# on the organization's mode.
module PlatformEntitlements
  ADVISORY = "advisory"
  ENFORCED = "enforced"
  CLIENT_PORTAL_MODULE = "company.portals_and_hr"

  # Raised by a shared write layer that refuses to turn on (or write to) a
  # module its owning scope is enforced without. Controllers answer 403 with
  # code module_not_entitled. Turning things off never raises it.
  class ModuleNotEntitled < StandardError
    CODE = "module_not_entitled"

    attr_reader :module_key, :switch_key, :enforcement_scope

    def initialize(module_key:, switch_key: nil, enforcement_scope: nil)
      @module_key = module_key
      @switch_key = switch_key
      @enforcement_scope = (enforcement_scope || PlatformModuleCatalog.scope_of(module_key)).to_s
      label = PlatformModuleCatalog.module_definition(module_key)[:label]
      super("#{label} isn't in this #{@enforcement_scope == 'organization' ? 'organization' : 'company'}'s plan.")
    end

    def as_json(*)
      { error: message, code: CODE, module_key: module_key, switch_key: switch_key, enforcement_scope: enforcement_scope }.compact
    end
  end

  class << self
    def for_organization(organization)
      record = OrganizationEntitlement.current.find_by(organization_id: organization.id) if organization
      OrganizationView.new(organization, record)
    end

    def for_company(company, organization_view: nil)
      record = CompanyEntitlement.current.find_by(company_id: company.id) unless company.practice_copy?
      organization_view ||= for_organization(company.organization)
      CompanyView.new(company, record, organization_view)
    end

    # Re-reads the company's entitlements, bypassing the query cache, and
    # raises ModuleNotEntitled unless the switch's owning scope permits it.
    # Writers call this after taking their locks (Organization FOR SHARE,
    # then Company), so a concurrent entitlement write is either fully
    # visible or waits for them.
    def require_switch!(company, switch_key)
      view = ActiveRecord::Base.uncached { for_company(company) }
      return view if view.permits_switch?(switch_key)

      raise ModuleNotEntitled.new(
        module_key: PlatformModuleCatalog.owning_module(switch_key), switch_key: switch_key,
        enforcement_scope: PlatformModuleCatalog.enforcement_scope_for_switch(switch_key)
      )
    end

    # The same for a company-scoped module with no switch of its own (the
    # client portal's write actions).
    def require_module!(company, module_key)
      view = ActiveRecord::Base.uncached { for_company(company) }
      return view if view.permits?(module_key)

      raise ModuleNotEntitled.new(module_key: module_key)
    end

    # The company lock chain for a portal write that staff and client users
    # share. A client write takes Organization FOR SHARE and re-checks the
    # client portal and the person's own access inside the lock; a staff write
    # keeps the default chain.
    def with_portal_write_locks(company, actor:, expected_organization_id:, &)
      return ModuleSwitch.with_open_locks(company, [], expected_organization_id: expected_organization_id, &) unless actor&.client?

      ModuleSwitch.with_open_locks(company, [], expected_organization_id: expected_organization_id, organization_lock: "FOR SHARE") do |locks|
        require_module!(locks.fetch(:company), CLIENT_PORTAL_MODULE)
        UserCompanyAccessLocks.recheck_client!(user: actor, company: locks.fetch(:company))
        yield locks
      end
    end
  end
end
