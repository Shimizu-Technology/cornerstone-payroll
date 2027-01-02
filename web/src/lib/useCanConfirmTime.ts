import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';

/**
 * Whether this person can say which time a committed payroll already paid:
 * an Organization Admin who can change this company. Anyone else is told who can.
 */
export function useCanConfirmTime(companyId?: number | null): boolean {
  const { activeCompany } = useCompany();
  const allowed = useOptionalAuth()?.hasCapability('confirm_payroll_time_source') === true;
  return allowed && !!activeCompany && activeCompany.id === companyId && canWriteCompany(activeCompany);
}
