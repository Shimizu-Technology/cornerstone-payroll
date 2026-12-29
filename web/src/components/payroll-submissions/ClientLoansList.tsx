import { useEffect, useState, type ReactElement } from 'react';
import { clientPayrollSubmissionsApi, type ClientLoanDeduction } from '@/services/payrollSubmissions';
import { formatCurrency } from '@/lib/utils';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';

// The loan's own installment and how often it's taken; nothing about one payday.
function takenText(loan: ClientLoanDeduction): string {
  const often = loan.schedule === 'second_payday_of_month' ? 'second payday of the month' : 'every payday';
  return loan.amount == null ? often[0].toUpperCase() + often.slice(1) : `${formatCurrency(Number(loan.amount))} ${loan.schedule === 'second_payday_of_month' ? 'on the ' : ''}${often}`;
}

/**
 * Who has a loan taken out of their pay, beside "Add a change", so a client
 * can stop or change one with a Deduction row. It shows each loan's amount per
 * payday and how often, which the Installment Loans report doesn't, so it is
 * for logins that can send payroll changes: a view-only login never asks for
 * it (the server refuses one too). Never what a loan is for or a staff note.
 */
export function ClientLoansList(): ReactElement | null {
  const viewOnly = useClientViewOnly();
  const [loans, setLoans] = useState<ClientLoanDeduction[] | null>(null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (viewOnly) return;
    let live = true;
    clientPayrollSubmissionsApi.loans()
      .then(data => { if (live) setLoans(data); })
      .catch(() => { if (live) setFailed(true); });
    return () => { live = false; };
  }, [viewOnly]);

  if (viewOnly) return null;
  if (failed) return <p className="text-sm text-neutral-600">Couldn’t load who has a loan taken out of pay. Reload the page to try again.</p>;
  if (!loans || loans.length === 0) return null;

  return <details className="rounded-md border border-neutral-200 bg-white px-3 py-2">
    <summary className="flex min-h-11 cursor-pointer items-center font-semibold text-neutral-900">Loans taken out of pay ({loans.length})</summary>
    <ul className="divide-y divide-neutral-100 pb-1" aria-label="Loans taken out of pay">
      {loans.map((loan, index) => <li key={`${loan.employee_id}-${index}`} className="flex flex-col gap-0.5 py-2 text-sm sm:flex-row sm:items-baseline sm:justify-between sm:gap-4">
        <span className="min-w-0 font-medium text-neutral-900 [overflow-wrap:anywhere]">{loan.employee_name}</span>
        <span className="text-neutral-700 sm:text-right">{takenText(loan)} · <span className="font-medium text-neutral-900">{formatCurrency(Number(loan.left))} left</span></span>
      </li>)}
    </ul>
    <p className="pb-1 text-xs text-neutral-600">What’s left counts finished payrolls only, as in the Installment Loans report. To stop or change a loan, add a Deduction change.</p>
  </details>;
}
