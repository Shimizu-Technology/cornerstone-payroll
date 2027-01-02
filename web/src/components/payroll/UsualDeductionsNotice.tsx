import { useEffect, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { formatDate } from '@/lib/utils';
import { finished, usualDeductionsTaken } from '@/lib/usual-deductions-taken';
import { payrollHistoryApi, type PayrollHistoryRecord } from '@/services/api';

/** On a bonus or other extra run: whether another payday in the same pay period already takes loans and retirement. */
export function UsualDeductionsNotice({ companyId, startDate, endDate, payDate, runId, included }: {
  companyId: number; startDate: string; endDate: string; payDate: string; runId?: number; included: boolean;
}): ReactElement | null {
  const year = /^\d{4}-\d{2}-\d{2}$/.test(payDate) ? Number(payDate.slice(0, 4)) : null;
  const [loaded, setLoaded] = useState<{ key: string; runs: PayrollHistoryRecord[] | null } | null>(null);
  const key = `${companyId}:${year}`;
  useEffect(() => {
    if (!year || year < 2000) return;
    let current = true;
    payrollHistoryApi.list({ year, source: 'cornerstone', per_page: 100, sort: 'pay_date', direction: 'desc' }, companyId)
      .then(response => { if (current) setLoaded({ key, runs: response.data }); })
      .catch(() => { if (current) setLoaded({ key, runs: null }); });
    return () => { current = false; };
  }, [companyId, key, year]);

  const runs = loaded?.key === key ? loaded.runs : undefined;
  const other = runs ? usualDeductionsTaken(runs, { start_date: startDate, end_date: endDate, pay_date: payDate, id: runId }) : null;
  if (other) {
    const taken = `Loans, retirement and other usual deductions ${finished(other) ? 'were already taken' : 'are already set to come out'} on the ${formatDate(other.pay_date)} payday for this pay period.`;
    return included
      ? <Alert className="mt-3">{taken} They’ll come out again on this one. Untick the box above unless that’s what you want.</Alert>
      : <p role="status" className="mt-3 text-sm text-neutral-700">{taken} This run leaves them out.</p>;
  }
  if (!included) return null;
  return <Alert className="mt-3">Loans, retirement and other usual deductions will come out of this run too. Extra runs usually leave them out.
    {runs === null && ' We couldn’t check whether another payday in this pay period already took them.'}</Alert>;
}
