import { useEffect, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { formatDate } from '@/lib/utils';
import { finished, usualDeductionsTaken } from '@/lib/usual-deductions-taken';
import { payrollHistoryApi, type PayrollHistoryRecord } from '@/services/api';

/** The years to look in: each one the run's dates touch, and the next or last one over, since a period worked in December is often paid in January. */
function yearsToCheck(payDate: string, ...dates: string[]): number[] {
  const year = Number(payDate.slice(0, 4));
  const month = Number(payDate.slice(5, 7));
  const near = [year, ...dates.filter(isDate).map((date) => Number(date.slice(0, 4))).filter((other) => Math.abs(other - year) === 1)];
  return [...new Set([...near, ...(month === 12 ? [year + 1] : month === 1 ? [year - 1] : [])])].sort();
}

const isDate = (date: string): boolean => /^\d{4}-\d{2}-\d{2}$/.test(date) && Number(date.slice(0, 4)) >= 2000;

/** On a bonus or other extra run: whether another payday in the same pay period already takes loans and retirement. */
export function UsualDeductionsNotice({ companyId, startDate, endDate, payDate, runId, included }: {
  companyId: number; startDate: string; endDate: string; payDate: string; runId?: number; included: boolean;
}): ReactElement | null {
  const years = isDate(payDate) ? yearsToCheck(payDate, startDate, endDate).join() : '';
  const [loaded, setLoaded] = useState<{ key: string; runs: PayrollHistoryRecord[]; missing: boolean } | null>(null);
  const key = `${companyId}:${years}`;
  useEffect(() => {
    if (!years) return;
    let current = true;
    void Promise.allSettled(years.split(',').map(year =>
      payrollHistoryApi.list({ year: Number(year), source: 'cornerstone', per_page: 100, sort: 'pay_date', direction: 'desc' }, companyId)))
      .then(lists => {
        if (current) setLoaded({ key, runs: lists.flatMap(list => list.status === 'fulfilled' ? list.value.data : []), missing: lists.some(list => list.status === 'rejected') });
      });
    return () => { current = false; };
  }, [companyId, key, years]);

  const found = loaded?.key === key ? loaded : null;
  const other = found ? usualDeductionsTaken(found.runs, { start_date: startDate, end_date: endDate, pay_date: payDate, id: runId }) : null;
  if (other) {
    const taken = `Loans, retirement and other usual deductions ${finished(other) ? 'were already taken' : 'are already set to come out'} on the ${formatDate(other.pay_date)} payday for this pay period.`;
    return included
      ? <Alert className="mt-3">{taken} They’ll come out again on this one. Untick the box above unless that’s what you want.</Alert>
      : <p role="status" className="mt-3 text-sm text-neutral-700">{taken} This run leaves them out.</p>;
  }
  if (!included) return null;
  return <Alert className="mt-3">Loans, retirement and other usual deductions will come out of this run too. Extra runs usually leave them out.
    {found?.missing && ' We couldn’t check whether another payday in this pay period already took them.'}</Alert>;
}
