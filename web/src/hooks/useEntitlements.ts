import { useAuth } from '@/contexts/AuthContext';
import { isStaffEntitlements, type AuthEntitlements, type StaffAuthEntitlements } from '@/services/platform-entitlements';
import { supportToken } from '@/support/grant';

export interface EntitlementAccess {
  /** The server's role-scoped summary from /auth/me; undefined until it loads or when the role gets none. */
  entitlements: AuthEntitlements | null | undefined;
  /** Plan, payer and limits: only in a staff summary. Client, employee and tax_only logins never get one. */
  staff: StaffAuthEntitlements | null;
  /** A support view (View-As): the summary describes the viewed user and every write is refused. */
  viewAs: boolean;
  /** Whether the summary's company is this one. /auth/me answers for the company selected when it loaded. */
  describesCompany: (companyId: number | null | undefined) => boolean;
  /** False only when the server says a company module is enforced and not in the plan. */
  permitsCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean;
  /** False only when the server says an organization module is enforced and not entitled. */
  permitsOrganizationModule: (moduleKey: string) => boolean;
}

/**
 * Entitlements from /auth/me for navigation and read-only summaries, with no
 * extra request. Unknown answers permit: the API enforces every module, so a
 * missing or stale summary only ever leaves a link visible, never hides one
 * the user is entitled to.
 */
export function useEntitlements(): EntitlementAccess {
  const { entitlements } = useAuth();
  const staff = isStaffEntitlements(entitlements) ? entitlements : null;
  const summaryCompanyId = staff ? staff.company_id : null;

  const describesCompany = (companyId: number | null | undefined) =>
    Boolean(staff && companyId && summaryCompanyId === companyId);

  return {
    entitlements,
    staff,
    viewAs: Boolean(supportToken),
    describesCompany,
    permitsCompanyModule: (moduleKey, companyId) => {
      if (!staff || !describesCompany(companyId) || staff.enforcement_mode !== 'enforced') return true;
      return (staff.company_modules ?? []).includes(moduleKey);
    },
    permitsOrganizationModule: (moduleKey) => {
      if (!staff || staff.organization_enforcement_mode !== 'enforced') return true;
      return staff.organization_modules.includes(moduleKey);
    },
  };
}
