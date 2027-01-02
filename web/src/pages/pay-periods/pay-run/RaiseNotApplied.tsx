import type { ReactElement } from 'react';
import { Link } from 'react-router';
import type { PayPeriod } from '@/types';

/** On a person's row: the client asked for a raise with these files and nobody has approved or declined it, so the old rate is used. */
export function RaiseNotApplied({ payPeriod, companyId, employeeId, name, onClick }: {
  payPeriod: Pick<PayPeriod, 'client_raises_waiting'>; companyId: number; employeeId: number; name?: string; onClick?: React.MouseEventHandler<HTMLAnchorElement>;
}): ReactElement | null {
  const raise = payPeriod.client_raises_waiting?.find(entry => entry.employee_id === employeeId);
  if (!raise) return null;
  return <Link onClick={onClick} to={`/companies/${companyId}/payroll-submissions/${raise.period_id}#next-step`}
    aria-label={`Raise asked for, not applied${name ? `: decide ${name}’s raise` : ''}`}
    className="inline-flex min-h-11 items-center font-semibold text-warning-800 underline sm:min-h-0">Raise asked for, not applied</Link>;
}
