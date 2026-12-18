import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, isTestWorkspaceCompany } from '@/lib/company-write-access';
import { supportToken } from '@/support/grant';

export function useCatchUpCompany() {
  const auth = useOptionalAuth();
  const { activeCompany: company, activeCompanyId } = useCompany();
  if (!auth?.hasCapability('catch_up_checks') || supportToken || !company || company.id !== activeCompanyId
    || company.organization_id !== auth.user?.organization_id || isTestWorkspaceCompany(company)
    || company.practice_portal || !canWriteCompany(company)) return null;
  // /companies presents both demo shapes as live. Its rehearsal flag is
  // the raw demo gate (not a module switch) and excludes legacy demos.
  if (company.demo && company.final_pay_rehearsal_enabled !== true) return null;
  return company;
}
