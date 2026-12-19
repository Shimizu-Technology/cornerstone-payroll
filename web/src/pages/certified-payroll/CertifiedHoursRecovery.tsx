import { useEffect, useState } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { payrollItemPath } from '@/lib/routes';
import { payrollItemsApi } from '@/services/api';
import { certifiedPayrollApi, type CertifiedHoursRecoveryRow } from '@/services/certified-payroll';

const PAYCHECK_TEXT: Record<CertifiedHoursRecoveryRow['paycheck'], string> = {
  none: 'No paycheck yet',
  ordinary: 'Paid ordinarily',
  certified: 'Paid from certified hours',
};

const key = (row: CertifiedHoursRecoveryRow) => `${row.pay_period_id}:${row.employee_id}`;

/**
 * Staff recovery while certified payroll is off (docs/certified-payroll/CALCULATION_DESIGN.md §5.6): certified hours
 * left on open payrolls can be removed, with a reason, so the payroll can be paid ordinarily or deleted. A paycheck
 * paid from certified hours also needs Reset, which is on the paycheck.
 */
export function CertifiedHoursRecovery({ companyId }: { companyId: number }) {
  const [rows, setRows] = useState<CertifiedHoursRecoveryRow[] | null>(null);
  const [canManage, setCanManage] = useState(false);
  const [error, setError] = useState('');
  const [removing, setRemoving] = useState<string | null>(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState('');
  const [reload, setReload] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.listHoursRecovery(companyId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setRows(result.rows); setCanManage(result.can_manage); } })
      .catch((problem: unknown) => {
        if (!controller.signal.aborted) setError(problem instanceof Error ? problem.message : 'Certified hours on open payrolls could not be loaded.');
      });
    return () => controller.abort();
  }, [companyId, reload]);

  async function remove(row: CertifiedHoursRecoveryRow): Promise<void> {
    if (reason.trim() === '') return;
    setBusy(true);
    setError('');
    try {
      await payrollItemsApi.discardCertifiedHours(row.pay_period_id, [ row.employee_id ], reason.trim(), companyId);
      setNotice(`${row.name}'s certified hours were removed from the ${row.start_date} to ${row.end_date} payroll.`);
      setRemoving(null);
      setReason('');
      setReload((count) => count + 1);
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'That didn\'t work. Try again.');
    } finally {
      setBusy(false);
    }
  }

  if (rows === null && !error) return null;
  if (rows !== null && rows.length === 0 && !notice) return null;

  return (
    <Card>
      <CardHeader><CardTitle>Certified hours on open payrolls</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        <p className="text-sm text-neutral-700">
          These payrolls still hold certified hours. Remove them to pay the payroll ordinarily or delete it. A paycheck paid
          from certified hours also needs Reset certified pay, on the paycheck.
        </p>
        {notice && <Alert tone="success">{notice}</Alert>}
        {error && <Alert tone="error">{error}</Alert>}
        <ul className="divide-y divide-neutral-200">
          {(rows ?? []).map((row) => (
            <li key={key(row)} className="space-y-2 py-3">
              <div className="flex flex-wrap items-start justify-between gap-2">
                <div className="min-w-0 text-sm">
                  <p className="font-medium text-neutral-950 break-words">{row.name}</p>
                  <p className="text-neutral-600">{row.start_date} to {row.end_date} · {row.hours} hours · {PAYCHECK_TEXT[row.paycheck]}</p>
                </div>
                <div className="flex flex-wrap gap-2">
                  {row.paycheck === 'certified' && row.payroll_item_id !== null && (
                    <Link to={payrollItemPath(companyId, row.pay_period_id, row.payroll_item_id)}
                      className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
                      Open the paycheck to reset
                    </Link>
                  )}
                  {canManage && removing === null && (
                    <Button type="button" variant="outline" className="min-h-11" onClick={() => { setRemoving(key(row)); setNotice(''); }}>
                      Remove certified hours
                    </Button>
                  )}
                </div>
              </div>
              {removing === key(row) && (
                <div className="space-y-3 rounded-xl border border-warning-200 bg-warning-50 p-3" role="group" aria-label={`Remove ${row.name}'s certified hours`}>
                  <p className="text-sm text-neutral-800">
                    This removes {row.name}&apos;s certified hours from this payroll. The paycheck stays. Continue?
                  </p>
                  <label className="block text-sm font-medium text-neutral-800">
                    Reason (required)
                    <textarea className="mt-1 block min-h-20 w-full rounded-md border border-neutral-300 p-2 text-sm" value={reason}
                      onChange={(event) => setReason(event.target.value)} aria-label="Reason" />
                  </label>
                  <div className="flex flex-wrap gap-2">
                    <Button type="button" className="min-h-11" disabled={busy || reason.trim() === ''} onClick={() => void remove(row)}>
                      {busy ? 'Working…' : 'Remove certified hours'}
                    </Button>
                    <Button type="button" variant="outline" className="min-h-11" disabled={busy} onClick={() => { setRemoving(null); setReason(''); }}>
                      Cancel
                    </Button>
                  </div>
                </div>
              )}
            </li>
          ))}
        </ul>
      </CardContent>
    </Card>
  );
}
