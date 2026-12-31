import type { ReactElement } from 'react';
import type { ClientLoans } from '@/hooks/useClientLoans';
import type { ClientLoanDeduction } from '@/services/payrollSubmissions';
import { formatCurrency } from '@/lib/utils';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';

// The loan's own installment and how often it's taken; nothing about one payday.
function takenText(loan: ClientLoanDeduction): string {
  const often = loan.schedule === 'second_payday_of_month' ? 'second payday of the month' : 'every payday';
  return loan.amount == null ? often[0].toUpperCase() + often.slice(1) : `${formatCurrency(Number(loan.amount))} ${loan.schedule === 'second_payday_of_month' ? 'on the ' : ''}${often}`;
}

/**
 * Who has a loan taken out of their pay, beside the changes a client can add,
 * so they can stop or change one with "Deduction or insurance". It shows each
 * loan's amount per payday and how often, which the Installment Loans report
 * doesn't. Never what a loan is for or a staff note.
 */
export function ClientLoansList({ loans, failed }: ClientLoans): ReactElement | null {
  const viewOnly = useClientViewOnly();
  if (viewOnly) return null;
  // The same height as the closed list, whatever the answer turns out to be.
  if (failed || !loans?.length) return <p role="status" className="flex min-h-[3.875rem] items-center text-sm text-neutral-600">
    {failed ? 'Couldn’t load who has a loan taken out of pay. Reload the page to try again.' : loans ? 'No loans are on payroll yet. A new loan you send shows here once it’s added.' : 'Loading who has a loan taken out of pay…'}
  </p>;

  return <details className="rounded-md border border-neutral-200 bg-white px-3 py-2">
    <summary className="flex min-h-11 cursor-pointer items-center font-semibold text-neutral-900">Loans taken out of pay ({loans.length})</summary>
    <ul className="divide-y divide-neutral-100 pb-1" aria-label="Loans taken out of pay">
      {loans.map((loan, index) => <li key={`${loan.employee_id}-${index}`} className="flex flex-col gap-0.5 py-2 text-sm sm:flex-row sm:items-baseline sm:justify-between sm:gap-4">
        <span className="min-w-0 font-medium text-neutral-900 [overflow-wrap:anywhere]">{loan.employee_name}</span>
        <span className="text-neutral-700 sm:text-right">{takenText(loan)} · <span className="font-medium text-neutral-900">{formatCurrency(Number(loan.left))} left</span></span>
      </li>)}
    </ul>
    <p className="pb-1 text-xs text-neutral-600">What’s left counts finished payrolls only, as in the Installment Loans report. To stop or change a loan, add “Deduction or insurance” above.</p>
  </details>;
}
