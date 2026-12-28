import { InAppLink } from './InAppLink';
import { payRunsPath } from '@/lib/routes';

/**
 * Said where paychecks are not: they're printed, reissued and recorded as
 * issued on each payday's Paychecks tab.
 */
export function PaychecksPointer({ companyId, className = '' }: { companyId: number | null; className?: string }) {
  return (
    <p className={`text-sm text-neutral-600 ${className}`}>
      Paychecks are printed from each payday&apos;s <strong>Paychecks</strong> tab
      {companyId ? <>: <InAppLink className="font-semibold text-primary-700 underline" to={payRunsPath(companyId)}>open pay periods</InAppLink>.</> : '.'}
    </p>
  );
}
