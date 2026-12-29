import { Link } from 'react-router';
import { PayrollLiabilityPanel } from '@/components/payroll/PayrollLiabilityPanel';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import type { PayRunSectionProps } from './usePayRunController';

export function PayRunLiabilities({
  isCommitted,
  liabilityError,
  liabilityLoading,
  liabilityReconciliation,
}: PayRunSectionProps<'liabilities'>) {
  const { activeCompany } = useCompany();
  if (!isCommitted) return null;

  const reconciliation = liabilityReconciliation;
  const canOpenTaxes = reconciliation && reconciliation.status !== 'reversed' &&
    activeCompany?.id === reconciliation.company_id && canWriteCompany(activeCompany);

  return <>
    {canOpenTaxes && (
      <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline"
        to={`/checks-payments?${new URLSearchParams({
          tab: 'taxes-owed', company: String(reconciliation.company_id), payday: String(reconciliation.pay_period_id),
        })}`}>
        See taxes for this payday
      </Link>
    )}
    <PayrollLiabilityPanel reconciliation={reconciliation} loading={liabilityLoading} error={liabilityError} />
  </>;
}
