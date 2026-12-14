import { useEffect, useState } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { useAuth } from '@/contexts/AuthContext';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedHoursResponse,
  type HoursPayPeriod,
} from '@/services/certified-payroll';
import { CertifiedHoursRecovery } from './CertifiedHoursRecovery';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';
import { HoursEditor } from './HoursEditor';
import { HoursImportPanel } from './HoursImportPanel';
import { dayLabel, formatHours, hoursValue, periodDates } from './hours-grid';

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

function periodLabel(period: HoursPayPeriod): string {
  const status = period.voided ? 'voided' : period.correction_run ? `correction, ${period.status}` : period.status;
  return `${period.start_date} to ${period.end_date} (${status})`;
}

/**
 * Certified hours for one pay period (BUILD_PLAN CP-1.1): who worked which days, on which project and as which
 * classification. The weekly grid edits one employee at a time; the CSV import loads many at once. Both replace
 * the employee's lines on the period, and both are refused once the period is approved or committed.
 */
export function CertifiedPayrollHours() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();

  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedHoursResponse | null | undefined>();
  const [error, setError] = useState('');
  const [payPeriodId, setPayPeriodId] = useState<number | null>(null);
  const [editing, setEditing] = useState<number | null>(null);
  const [importing, setImporting] = useState(false);

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.listHours(companyId, payPeriodId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(message(problem, 'Certified hours could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, payPeriodId]);

  function choosePeriod(value: string) {
    setEditing(null);
    setImporting(false);
    setPayPeriodId(Number(value));
  }

  function saved(result: CertifiedHoursResponse, done: string) {
    setData(result);
    setEditing(null);
    setImporting(false);
    notify({ tone: 'success', message: done });
  }

  const period = data?.pay_period ?? null;
  const dates = period ? periodDates(period.start_date, period.end_date) : [];
  const canEdit = Boolean(data?.can_manage && period?.open);
  const names = new Map(data?.employees.map((employee) => [employee.id, employee.name]) ?? []);
  const withHours = [...new Set(data?.entries.map((entry) => entry.employee_id) ?? [])];

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Certified hours"
        description="Hours by day, project and classification for each worker. Payroll uses them to apply prevailing wage rates and fill the weekly certified report."
      />
      <div className="mx-auto max-w-6xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading certified hours…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}
        {data === null && !isClient && <CertifiedHoursRecovery companyId={companyId} />}

        {data && data.pay_periods.length === 0 && (
          <Card><CardContent className="py-6 text-sm text-neutral-700">Create a pay period first. Certified hours are entered on a pay period.</CardContent></Card>
        )}

        {data && period && (
          <>
            <div className="max-w-md">
              <Select label="Pay period" value={String(period.id)} onChange={(event) => choosePeriod(event.target.value)}>
                {data.pay_periods.map((option) => <option key={option.id} value={option.id}>{periodLabel(option)}</option>)}
              </Select>
            </div>
            {period.locked_message && <Alert tone="info">{period.locked_message}</Alert>}
            {data.schedule_alignment_warning && <Alert tone="warning">{data.schedule_alignment_warning}</Alert>}

            <Card>
              <CardHeader>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <CardTitle>Hours by worker</CardTitle>
                  {canEdit && editing === null && !importing && (
                    <div className="flex flex-wrap gap-2">
                      <Button type="button" className="min-h-11" onClick={() => setEditing(-1)}>Enter hours</Button>
                      <Button type="button" variant="outline" className="min-h-11" onClick={() => setImporting(true)}>Import CSV</Button>
                    </div>
                  )}
                </div>
              </CardHeader>
              <CardContent className="space-y-4">
                {withHours.length === 0 ? (
                  <p className="text-sm text-neutral-600">No certified hours on this pay period yet.</p>
                ) : (
                  <div className="max-w-full overflow-x-auto">
                    <table className="w-full text-left text-sm" aria-label="Hours by worker and day">
                      <thead>
                        <tr className="border-b border-neutral-200 text-xs text-neutral-600">
                          <th scope="col" className="py-1 pr-3 font-medium">Worker</th>
                          {dates.map((date) => <th key={date} scope="col" className="py-1 pr-3 font-medium whitespace-nowrap">{dayLabel(date)}</th>)}
                          <th scope="col" className="py-1 pr-3 font-medium">Total</th>
                          {canEdit && <th scope="col" className="py-1 font-medium"><span className="sr-only">Actions</span></th>}
                        </tr>
                      </thead>
                      <tbody>
                        {withHours.map((employeeId) => {
                          const mine = data.entries.filter((entry) => entry.employee_id === employeeId);
                          const day = (date: string) => mine.filter((entry) => entry.work_date === date).reduce((sum, entry) => sum + hoursValue(entry.hours_worked), 0);
                          const total = mine.reduce((sum, entry) => sum + hoursValue(entry.hours_worked), 0);
                          const name = names.get(employeeId) ?? `Employee ${employeeId}`;
                          return (
                            <tr key={employeeId} className="border-b border-neutral-100">
                              <th scope="row" className="py-1 pr-3 font-medium [overflow-wrap:anywhere]">{name}</th>
                              {dates.map((date) => <td key={date} className="py-1 pr-3 tabular-nums">{day(date) ? formatHours(day(date)) : '—'}</td>)}
                              <td className="py-1 pr-3 font-medium tabular-nums">{formatHours(total)}</td>
                              {canEdit && (
                                <td className="py-1">
                                  <Button type="button" variant="outline" className="min-h-11" disabled={editing !== null || importing}
                                    onClick={() => setEditing(employeeId)} aria-label={`Edit hours for ${name}`}>Edit</Button>
                                </td>
                              )}
                            </tr>
                          );
                        })}
                      </tbody>
                    </table>
                  </div>
                )}
                {data.warnings.length > 0 && (
                  <Alert tone="warning">
                    <p className="font-medium">Rates to fix before approval</p>
                    <ul className="mt-1 list-disc pl-5">
                      {[...new Set(data.warnings.map((warning) => warning.message))].map((text) => <li key={text}>{text}</li>)}
                    </ul>
                  </Alert>
                )}
                {!data.can_manage && <Badge variant="outline">Read only</Badge>}
              </CardContent>
            </Card>

            {canEdit && editing !== null && (
              <HoursEditor
                key={`${period.id}-${editing}`}
                companyId={companyId}
                data={data}
                period={period}
                initialEmployeeId={editing === -1 ? null : editing}
                onSaved={(result, name) => saved(result, `Saved hours for ${name}.`)}
                onCancel={() => setEditing(null)}
              />
            )}
            {canEdit && importing && (
              <HoursImportPanel
                companyId={companyId}
                period={period}
                onImported={(result, summary) => saved(result, summary)}
                onCancel={() => setImporting(false)}
              />
            )}
          </>
        )}
      </div>
    </div>
  );
}
