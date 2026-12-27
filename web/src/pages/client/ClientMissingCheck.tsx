import { useEffect, useId, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { MissingCheckPanel } from '@/components/client-portal/MissingCheckPanel';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { payRunsPath } from '@/lib/routes';
import { clientPayPeriodsApi, type PayrollHistoryRecord } from '@/services/api';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';

type Payday = Awaited<ReturnType<typeof clientPayPeriodsApi.get>>['pay_period'];

/** Finished paydays this client can open, newest first. */
function finished(rows: PayrollHistoryRecord[]): PayrollHistoryRecord[] {
  return rows.filter(row => row.record_type === 'native' && row.correction_status !== 'voided' &&
    (row.status === 'committed' || row.test_workspace_role === 'baseline'));
}

/** Where Find's "A check didn't arrive?" goes: choose the payday, then the person. */
export function ClientMissingCheck(): ReactElement {
  const { activeCompanyId } = useCompany();
  const selectId = useId();
  const [paydays, setPaydays] = useState<PayrollHistoryRecord[] | null>(null);
  const [listFailed, setListFailed] = useState(false);
  const [chosenId, setChosenId] = useState<number | null>(null);
  const [payday, setPayday] = useState<{ id: number; value: Payday; threadId: number | null } | null>(null);
  const [paydayFailed, setPaydayFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    let active = true;
    setPaydays(null);
    setListFailed(false);
    // The register's list: finished paydays, a practice copy's copied history, no voided runs.
    void clientPayPeriodsApi.list({ register_eligible: true, source: 'cornerstone', sort: 'pay_date', direction: 'desc', per_page: 25 }).then(response => {
      if (!active) return;
      const rows = finished(response.pay_periods);
      setPaydays(rows);
      setChosenId(rows[0]?.id ?? null);
    }).catch(() => { if (active) setListFailed(true); });
    return () => { active = false; };
  }, [activeCompanyId]);

  useEffect(() => {
    if (!chosenId || !activeCompanyId) return undefined;
    let active = true;
    setPaydayFailed(false);
    void clientPayPeriodsApi.get(chosenId, activeCompanyId).then(async response => {
      const value = response.pay_period;
      // The payday's own conversation, when it has one, so the message lands there.
      const threadId = await clientPayrollSubmissionsApi.get(`${value.start_date}_${value.end_date}`)
        .then(result => result.data.thread_id ?? null).catch(() => null);
      if (active) setPayday({ id: chosenId, value, threadId });
    }).catch(() => { if (active) setPaydayFailed(true); });
    return () => { active = false; };
  }, [chosenId, activeCompanyId, attempt]);

  const shown = payday?.id === chosenId ? payday : null;

  return (
    <div>
      <Header title="A check didn't arrive?" description="Choose the payday, then the person, to see how they get paid and the date." />
      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {listFailed ? (
          <p role="alert" className="text-sm text-neutral-700">This page didn&apos;t load. Reload to try again.</p>
        ) : !paydays ? (
          <p role="status" className="text-sm text-neutral-600">Loading paydays…</p>
        ) : paydays.length === 0 ? (
          <Card>
            <CardContent className="p-4 text-sm text-neutral-700 sm:p-6">
              There are no finished paydays yet, so no checks or deposits have gone out.
            </CardContent>
          </Card>
        ) : (
          <>
            <label htmlFor={selectId} className="block max-w-sm text-sm font-medium text-neutral-800">
              Which payday?
              <Select id={selectId} className="mt-1 w-full" value={chosenId ?? ''} onChange={event => setChosenId(Number(event.target.value) || null)}>
                {paydays.map(row => (
                  <option key={row.id} value={row.id}>{formatDate(row.pay_date)} payday, for {formatDateRange(row.start_date, row.end_date)}</option>
                ))}
              </Select>
            </label>
            {paydayFailed ? (
              <div role="alert" className="space-y-2 text-sm text-neutral-700">
                <p>This payday didn&apos;t load.</p>
                <Button type="button" variant="outline" onClick={() => setAttempt(value => value + 1)}>Try again</Button>
              </div>
            ) : shown ? (
              <MissingCheckPanel key={shown.id} payday={shown.value} threadId={shown.threadId} />
            ) : (
              <p role="status" className="text-sm text-neutral-600">Loading this payday…</p>
            )}
            {activeCompanyId && (
              <Link to={payRunsPath(activeCompanyId)} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2">
                Older paydays are in Pay periods
              </Link>
            )}
          </>
        )}
      </div>
    </div>
  );
}
