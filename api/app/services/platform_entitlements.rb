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
  end
end
