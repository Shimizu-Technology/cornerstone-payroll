import { useAuth, useOptionalAuth } from '@/contexts/AuthContext';
import {
  isStaffEntitlements, type AuthEntitlements, type LimitedAuthEntitlements, type StaffAuthEntitlements,
} from '@/services/platform-entitlements';
import { supportToken } from '@/support/grant';

export interface EntitlementAccess {
  /** The server's role-scoped summary from /auth/me; undefined until it loads or when the role gets none. */
  entitlements: AuthEntitlements | null | undefined;
  /** Plan, payer and limits: only in a staff summary. Client, employee and tax_only logins never get one. */
  staff: StaffAuthEntitlements | null;
  /** A support view (View-As): the summary describes the viewed user and every write is refused. */
  viewAs: boolean;
  /** Whether the staff summary's company is this one. /auth/me answers for the selected company. */
  describesCompany: (companyId: number | null | undefined) => boolean;
  /** False only when the server says a company module is enforced and not in the plan. */
  permitsCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean;
  /** False only when the server says this organization's module is enforced and not entitled. */
  permitsOrganizationModule: (moduleKey: string, organizationId: number | null | undefined) => boolean;
  /**
   * True only when the server's summary for this company lists the module, so
   * a module that ships dark stays hidden until it is in the plan. Undefined
   * while the summary for this company is still loading, including the moment
   * between selecting another company and its refresh starting.
   */
  entitlesCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean | undefined;
  /**
   * True only when the staff summary describes this organization and lists the
   * module (advisory plans included: permitted is not entitled). Undefined
   * while the summary is loading; false for any other organization.
   */
  entitlesOrganizationModule: (moduleKey: string, organizationId: number | null | undefined) => boolean | undefined;
}

function isLimitedEntitlements(value: AuthEntitlements | null | undefined): value is LimitedAuthEntitlements {
  return Boolean(value && !isStaffEntitlements(value) && 'company_modules' in value);
}

/**
 * Entitlements from /auth/me for navigation and read-only summaries, with no
 * request on render (AuthContext refreshes the summary when the selected
 * client changes). Unknown answers permit: the API enforces every module, so
 * a missing or stale summary only ever leaves a link visible, never hides one
 * the user is entitled to.
 */
export function useEntitlements(): EntitlementAccess {
  return entitlementAccess(useAuth());
}

export function useOptionalEntitlements(): EntitlementAccess {
  return entitlementAccess(useOptionalAuth() ?? {});
}

function entitlementAccess({ entitlements, entitlementsCompanyId, entitlementsRefreshing }: Partial<Pick<
  ReturnType<typeof useAuth>, 'entitlements' | 'entitlementsCompanyId' | 'entitlementsRefreshing'
>>): EntitlementAccess {
  const staff = isStaffEntitlements(entitlements) ? entitlements : null;
  // Client logins: module keys for their selected company, nothing commercial.
  const limited = isLimitedEntitlements(entitlements) ? entitlements : null;

  const describesCompany = (companyId: number | null | undefined) =>
    Boolean(!entitlementsRefreshing && staff && companyId && staff.company_id === companyId);

  return {
    entitlements,
    staff,
    viewAs: Boolean(supportToken),
    describesCompany,
    permitsCompanyModule: (moduleKey, companyId) => {
      if (entitlementsRefreshing) return true;
      if (staff) {
        if (!describesCompany(companyId) || staff.enforcement_mode !== 'enforced') return true;
        return (staff.company_modules ?? []).includes(moduleKey);
      }
      if (!limited || !companyId || limited.enforcement_mode !== 'enforced' || !limited.company_modules) return true;
      if (entitlementsCompanyId !== undefined && entitlementsCompanyId !== companyId) return true;
      return limited.company_modules.includes(moduleKey);
    },
    entitlesCompanyModule: (moduleKey, companyId) => {
      if (!companyId) return false;
      if (entitlementsRefreshing || entitlements === undefined) return undefined;
      // A summary for no company never stands in for this one.
      const describedId = staff ? staff.company_id : entitlementsCompanyId;
      if (describedId === null || describedId === undefined) return false;
      // Another company: the switch to this one hasn't refreshed the summary yet.
      if (describedId !== companyId) return undefined;
      const modules = staff ? staff.company_modules : limited?.company_modules;
      return (modules ?? []).includes(moduleKey);
    },
    entitlesOrganizationModule: (moduleKey, organizationId) => {
      if (!organizationId) return false;
      if (entitlementsRefreshing || entitlements === undefined) return undefined;
      if (!staff || staff.organization_id !== organizationId) return false;
      return staff.organization_modules.includes(moduleKey);
    },
    permitsOrganizationModule: (moduleKey, organizationId) => {
      if (!staff || !organizationId || staff.organization_id !== organizationId) return true;
      if (staff.organization_enforcement_mode !== 'enforced') return true;
      return staff.organization_modules.includes(moduleKey);
    },
  };
}
