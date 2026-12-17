import type { ReactElement } from 'react';
import { clientPayrollStatus, payDateLabel } from '@/lib/clientPayrollStatus';
import { formatDate } from '@/lib/display-date';

/**
 * Where a client's next payroll stands. Before Cornerstone creates the pay
 * period, the date is only expected from the schedule and nothing is being
 * prepared, so it says what happens next instead of a status.
 */
export function OpenPeriodStatus({ period }: { period: { pay_date?: string | null; client_payroll_status: string } }): ReactElement {
  const started = period.client_payroll_status !== 'not_started';
  const payDate = period.pay_date
    ? `${payDateLabel(period.client_payroll_status)} ${formatDate(period.pay_date)}`
    : 'Pay date to be set';
  if (started) return <p className="text-sm">{payDate} · {clientPayrollStatus(period.client_payroll_status)}</p>;
  return (
    <>
      <p className="text-sm">{payDate}</p>
      <p className="text-sm">Cornerstone hasn’t started this payroll yet. The pay date is set when they do.</p>
    </>
  );
}
