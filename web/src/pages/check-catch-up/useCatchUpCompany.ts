import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, isTestWorkspaceCompany } from '@/lib/company-write-access';
import { supportToken } from '@/support/grant';

/** The client, when its past checks can be caught up at all, whoever is signed in. */
export function useCatchUpClient() {
  const auth = useOptionalAuth();
  const { activeCompany: company, activeCompanyId } = useCompany();
  if (!auth || supportToken || !company || company.id !== activeCompanyId
    || company.organization_id !== auth.user?.organization_id || isTestWorkspaceCompany(company)
    || company.practice_portal || !canWriteCompany(company)) return null;
  // /companies presents both demo shapes as live. Its rehearsal flag is
  // the raw demo gate (not a module switch) and excludes legacy demos.
  if (company.demo && company.final_pay_rehearsal_enabled !== true) return null;
  return company;
}

/** The same client, when the person signed in may catch its checks up (firm admins). */
export function useCatchUpCompany() {
  const auth = useOptionalAuth();
  const company = useCatchUpClient();
  return auth?.hasCapability('catch_up_checks') ? company : null;
}
