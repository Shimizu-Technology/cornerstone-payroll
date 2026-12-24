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
  type CertifiedReportRecord,
  type CertifiedReportsResponse,
  type CertifiedReportStatus,
  type CertifiedReportWdReference,
  type CertifiedReportWeek,
} from '@/services/certified-payroll';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';
import { shortDate } from './labels';

const STATUS_LABELS: Record<CertifiedReportStatus, string> = {
  draft: 'Draft',
  ready_for_signature: 'Ready for signature',
  signed: 'Signed',
  submitted: 'Submitted',
  superseded: 'Replaced by a revision',
};

const STATUS_VARIANTS: Record<CertifiedReportStatus, 'default' | 'success' | 'warning' | 'info' | 'outline'> = {
  draft: 'warning',
  ready_for_signature: 'info',
  signed: 'success',
  submitted: 'success',
  superseded: 'outline',
};

const WEEK_STATE_LABELS: Record<CertifiedReportWeek['state'], string> = {
  reported: 'Reported',
  ready: 'Ready to report',
  waiting: 'Waiting for payroll',
  no_work_needed: 'No Work report needed',
  not_ready: 'Not ready',
};

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

function weekLabel(start: string, end: string): string {
  return `${shortDate(start)} – ${shortDate(end)}`;
}

function referenceText(reference: CertifiedReportWdReference): string {
  return `${reference.wd_number} Mod ${reference.modification_number}`;
}

function hours(value: string): string {
  return Number(value).toFixed(2);
}

export function CertifiedPayrollReports() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();
  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedReportsResponse | null | undefined>();
  const [projectId, setProjectId] = useState<number | null>(null);
  const [openReportId, setOpenReportId] = useState<number | null>(null);
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [building, setBuilding] = useState<string | null>(null);
  // Another company's project and report ids mean nothing here: start over when the company changes.
  const [loadedCompanyId, setLoadedCompanyId] = useState(companyId);
  if (loadedCompanyId !== companyId) {
    setLoadedCompanyId(companyId);
    setProjectId(null);
    setOpenReportId(null);
    setData(undefined);
    setError('');
  }

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.listReports(companyId, projectId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(message(problem, 'Weekly reports could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, projectId, attempt]);

  const project = data?.project ?? null;
  const openWeeks = (data?.weeks ?? []).filter((week) => week.state !== 'reported');
  // Reports are numbered in week order, so only the oldest open week can be built next.
  const nextWeek = [...openWeeks].reverse().find((week) => week.state === 'ready' || week.state === 'no_work_needed');
  const blockedEarlier = [...openWeeks].reverse().find((week) => week.state === 'waiting');

  async function build(week: CertifiedReportWeek) {
    if (!project) return;
    setBuilding(week.week_starting_on);
    try {
      const { report } = await certifiedPayrollApi.buildReport(companyId, project.id, week.week_starting_on);
      notify({ tone: 'success', message: `Report ${report.label} built for the week of ${shortDate(report.week_starting_on)}.` });
      setOpenReportId(report.id);
      setAttempt((value) => value + 1);
    } catch (problem) {
      notify({ tone: 'error', message: message(problem, 'The report could not be built.') });
    } finally {
      setBuilding(null);
    }
  }

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Weekly certified reports"
        description="One numbered report per project per week, built from committed payrolls. Signing and the WH-347 PDF come in a later release."
      />
      <div className="mx-auto max-w-6xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading weekly reports…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}

        {data && !project && (
          <Card><CardContent className="pt-6 text-sm text-neutral-600">Add a certified payroll project first. Its weekly reports appear here.</CardContent></Card>
        )}

        {data && project && (
          <>
            {data.projects.length > 1 && (
              <div className="max-w-md">
                <Select
                  label="Project"
                  value={String(project.id)}
                  onChange={(event) => { setOpenReportId(null); setProjectId(Number(event.target.value)); }}
                  options={data.projects.map((row) => ({ value: String(row.id), label: `${row.code} · ${row.name}` }))}
                />
              </div>
            )}
            <p className="text-sm text-neutral-700">
              <span className="font-medium text-neutral-950">{project.code}</span> · {project.name}. Next report number:{' '}
              <span className="font-medium text-neutral-950">#{project.next_payroll_sequence_number}</span>.{' '}
              {project.requires_no_work_reports ? 'Idle weeks get a No Work report.' : 'Idle weeks are skipped.'}
            </p>

            <Card>
              <CardHeader><CardTitle>Weeks to report</CardTitle></CardHeader>
              <CardContent className="space-y-3">
                {openWeeks.length === 0 ? (
                  <p className="text-sm text-neutral-600">Every week with committed covered work has a report.</p>
                ) : (
                  <ul className="divide-y divide-neutral-100">
                    {openWeeks.map((week) => {
                      const isNext = nextWeek?.week_starting_on === week.week_starting_on;
                      const blocked = isNext && blockedEarlier && blockedEarlier.week_starting_on < week.week_starting_on;
                      return (
                        <li key={week.week_starting_on} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                          <div className="min-w-0 space-y-1">
                            <p className="font-medium text-neutral-950">Week of {weekLabel(week.week_starting_on, week.week_ending_on)}</p>
                            <div className="flex flex-wrap items-center gap-2">
                              <Badge variant={week.state === 'waiting' || week.state === 'not_ready' ? 'outline' : 'info'}>{WEEK_STATE_LABELS[week.state]}</Badge>
                              {week.message && <span className="text-sm text-neutral-600">{week.message}</span>}
                            </div>
                          </div>
                          {data.can_manage && isNext && !blocked && (
                            <Button
                              onClick={() => build(week)}
                              loading={building === week.week_starting_on}
                              loadingLabel="Building…"
                              className="min-h-11 w-full sm:w-auto"
                            >
                              {week.state === 'no_work_needed' ? 'Build No Work report' : 'Build report'} #{project.next_payroll_sequence_number}
                            </Button>
                          )}
                        </li>
                      );
                    })}
                  </ul>
                )}
              </CardContent>
            </Card>

            <Card>
              <CardHeader><CardTitle>Reports</CardTitle></CardHeader>
              <CardContent>
                {data.reports.length === 0 ? (
                  <p className="text-sm text-neutral-600">No reports yet.</p>
                ) : (
                  <ul className="space-y-3">
                    {data.reports.map((report) => (
                      <li key={report.id} className="rounded-xl border border-neutral-200">
                        <button
                          type="button"
                          aria-expanded={openReportId === report.id}
                          onClick={() => setOpenReportId(openReportId === report.id ? null : report.id)}
                          className="flex min-h-11 w-full flex-col gap-2 rounded-xl p-3 text-left hover:bg-neutral-50 sm:flex-row sm:items-center sm:justify-between"
                        >
                          <span className="min-w-0">
                            <span className="block font-medium text-neutral-950">Report {report.label} · week of {weekLabel(report.week_starting_on, report.week_ending_on)}</span>
                            <span className="block text-sm text-neutral-600">
                              {report.no_work_performed
                                ? 'No work performed on this project this week.'
                                : `${report.totals?.workers ?? 0} worker${report.totals?.workers === 1 ? '' : 's'} · project gross $${report.totals?.project_gross ?? '0.00'}`}
                            </span>
                          </span>
                          <span className="flex flex-wrap gap-2">
                            <Badge variant={STATUS_VARIANTS[report.status]}>{STATUS_LABELS[report.status]}</Badge>
                            {report.no_work_performed && <Badge variant="outline">No Work</Badge>}
                            {report.final_report && <Badge variant="info">Final</Badge>}
                          </span>
                        </button>
                        {openReportId === report.id && (
                          <ReportDetail
                            companyId={companyId}
                            reportId={report.id}
                            canManage={data.can_manage}
                            laterReportLabel={data.reports.find((other) => other.status !== 'superseded' && other.week_starting_on > report.week_starting_on)?.label ?? null}
                            onChanged={(done) => { notify({ tone: 'success', message: done }); setAttempt((value) => value + 1); }}
                          />
                        )}
                      </li>
                    ))}
                  </ul>
                )}
              </CardContent>
            </Card>
          </>
        )}
      </div>
    </div>
  );
}

function ReportDetail({ companyId, reportId, canManage, laterReportLabel, onChanged }: {
  companyId: number;
  reportId: number;
  canManage: boolean;
  /** A live report on a later week: only the project's last report can be Final. */
  laterReportLabel: string | null;
  onChanged: (done: string) => void;
}) {
  const [report, setReport] = useState<CertifiedReportRecord | null>(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.getReport(companyId, reportId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setReport(result.report); } })
      .catch((problem: unknown) => { if (!controller.signal.aborted) setError(message(problem, 'The report could not be loaded.')); });
    return () => controller.abort();
  }, [companyId, reportId, attempt]);

  async function run(key: string, action: () => Promise<{ report: CertifiedReportRecord }>, done: string) {
    setBusy(key);
    setError('');
    try {
      const result = await action();
      setReport(result.report);
      setAttempt((value) => value + 1);
      onChanged(done);
    } catch (problem) {
      setError(message(problem, 'That change could not be saved.'));
    } finally {
      setBusy(null);
    }
  }

  if (error && !report) return <div className="border-t border-neutral-100 p-3"><Alert tone="error">{error}</Alert></div>;
  if (!report?.snapshot) return <p role="status" className="border-t border-neutral-100 p-3 text-sm text-neutral-600">Loading the report…</p>;

  const snapshot = report.snapshot;
  const isDraft = report.status === 'draft';
  const finalBlocked = !report.final_report && laterReportLabel !== null;
  return (
    <div className="space-y-4 border-t border-neutral-100 p-3">
      {error && <Alert tone="error">{error}</Alert>}
      {report.stale && (
        <Alert tone="warning">
          {report.message ?? 'Payroll data for this week changed since this report was built.'}{' '}
          {isDraft ? 'Rebuild it before marking it ready.' : report.status === 'ready_for_signature' ? 'Reopen it and rebuild it.' : 'It needs a revision.'}
        </Alert>
      )}
      {report.revision_reason && <p className="text-sm text-neutral-700">Revised: {report.revision_reason}</p>}
      <dl className="grid gap-2 text-sm sm:grid-cols-3">
        <div><dt className="text-neutral-600">Wage determinations</dt><dd className="font-medium text-neutral-950">{report.wd_references.map(referenceText).join(', ') || 'None'}</dd></div>
        <div><dt className="text-neutral-600">Hours (straight / overtime)</dt><dd className="font-medium text-neutral-950">{hours(snapshot.totals.st_hours)} / {hours(snapshot.totals.ot_hours)}</dd></div>
        <div><dt className="text-neutral-600">Project gross</dt><dd className="font-medium text-neutral-950">${snapshot.totals.project_gross}</dd></div>
      </dl>

      {canManage && (
        <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
          {isDraft && (
            <>
              <Button variant="secondary" className="min-h-11" loading={busy === 'rebuild'} loadingLabel="Rebuilding…"
                onClick={() => run('rebuild', () => certifiedPayrollApi.reportAction(companyId, report.id, 'rebuild'), `Report ${report.label} rebuilt from committed payroll.`)}>
                Rebuild from payroll
              </Button>
              <Button variant="secondary" className="min-h-11" loading={busy === 'final'} disabled={finalBlocked}
                aria-describedby={finalBlocked ? `final-blocked-${report.id}` : undefined}
                onClick={() => run('final', () => certifiedPayrollApi.setReportFinal(companyId, report.id, !report.final_report),
                  report.final_report ? `Report ${report.label} is no longer marked Final.` : `Report ${report.label} is marked Final.`)}>
                {report.final_report ? 'Unmark Final' : 'Mark as Final report'}
              </Button>
              <Button className="min-h-11" loading={busy === 'ready'} loadingLabel="Checking…" disabled={report.stale}
                onClick={() => run('ready', () => certifiedPayrollApi.reportAction(companyId, report.id, 'ready'), `Report ${report.label} is ready for signature.`)}>
                Mark ready for signature
              </Button>
            </>
          )}
          {isDraft && finalBlocked && (
            <p id={`final-blocked-${report.id}`} className="text-sm text-neutral-600 sm:basis-full">
              Report {laterReportLabel} covers a later week, so only the project's last report can be marked Final.
            </p>
          )}
          {report.status === 'ready_for_signature' && (
            <Button variant="secondary" className="min-h-11" loading={busy === 'reopen'}
              onClick={() => run('reopen', () => certifiedPayrollApi.reportAction(companyId, report.id, 'reopen'), `Report ${report.label} is a draft again.`)}>
              Reopen as draft
            </Button>
          )}
        </div>
      )}

      {report.no_work_performed ? (
        <p className="text-sm text-neutral-700">No covered work this week. The report carries no worker rows and is signed like any other week.</p>
      ) : (
        <ReportRows snapshot={snapshot} />
      )}
    </div>
  );
}

type ReportWorker = NonNullable<CertifiedReportRecord['snapshot']>['workers'][number];

// ISO dates compare as strings.
function coversOtherWeeks(worker: ReportWorker, weekStart: string, weekEnd: string): boolean {
  return (worker.all_work.paycheck_covers ?? []).some((cover) => cover.start_date < weekStart || cover.end_date > weekEnd);
}

function ReportRows({ snapshot }: { snapshot: NonNullable<CertifiedReportRecord['snapshot']> }) {
  const weekStart = snapshot.days[0];
  const weekEnd = snapshot.days[snapshot.days.length - 1];
  const days = snapshot.days.map((day) => {
    const [year, month, date] = day.split('-').map(Number);
    return new Date(year, month - 1, date).toLocaleDateString('en-US', { weekday: 'short' });
  });
  return (
    <div className="space-y-4">
      {/* Phones: one card per row. */}
      <ul className="space-y-3 lg:hidden">
        {snapshot.rows.map((row) => (
          <li key={row.entry_number} className="rounded-lg bg-neutral-50 p-3 text-sm">
            <p className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{row.worker_name}</p>
            <p className="text-neutral-700">{row.classification_name}{row.apprentice ? ' (apprentice)' : ''} · ${row.basic_rate_display}/hr</p>
            <p className="text-neutral-700">
              {hours(row.st_hours)} h straight{Number(row.ot_hours) > 0 ? `, ${hours(row.ot_hours)} h overtime at $${row.ot_rate_display}/hr` : ''}
            </p>
            <p className="text-neutral-700">Cash in lieu of fringe ${row.cash_in_lieu_total} · Project gross <span className="font-medium text-neutral-950">${row.project_gross}</span></p>
          </li>
        ))}
      </ul>
      {/* Wider screens: the WH-347 columns. */}
      <div className="hidden overflow-x-auto lg:block">
        <table className="w-full text-left text-sm">
          <caption className="sr-only">Worker rows</caption>
          <thead className="text-xs text-neutral-600">
            <tr>
              <th scope="col" className="py-2 pr-3">Worker</th>
              <th scope="col" className="py-2 pr-3">Classification</th>
              {days.map((day, index) => <th key={snapshot.days[index]} scope="col" className="px-1 py-2 text-right">{day}</th>)}
              <th scope="col" className="px-2 py-2 text-right">ST / OT</th>
              <th scope="col" className="px-2 py-2 text-right">Rate (ST / OT)</th>
              <th scope="col" className="px-2 py-2 text-right">Cash in lieu</th>
              <th scope="col" className="py-2 pl-2 text-right">Project gross</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-neutral-100">
            {snapshot.rows.map((row) => (
              <tr key={row.entry_number}>
                <td className="py-2 pr-3 font-medium text-neutral-950">{row.worker_name}</td>
                <td className="py-2 pr-3">{row.classification_name}{row.apprentice ? ' (apprentice)' : ''}</td>
                {row.daily.map((day) => (
                  <td key={day.date} className="px-1 py-2 text-right tabular-nums">
                    {Number(day.st_hours) + Number(day.ot_hours) > 0 ? `${hours(day.st_hours)}${Number(day.ot_hours) > 0 ? ` +${hours(day.ot_hours)}` : ''}` : '–'}
                  </td>
                ))}
                <td className="px-2 py-2 text-right tabular-nums">{hours(row.st_hours)} / {hours(row.ot_hours)}</td>
                <td className="px-2 py-2 text-right tabular-nums">${row.basic_rate_display}{row.ot_rate_display ? ` / $${row.ot_rate_display}` : ''}</td>
                <td className="px-2 py-2 text-right tabular-nums">${row.cash_in_lieu_total}</td>
                <td className="py-2 pl-2 text-right font-medium tabular-nums">${row.project_gross}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div className="space-y-2">
        <h3 className="text-sm font-semibold text-neutral-950">All work (the whole paycheck)</h3>
        <ul className="space-y-2 text-sm">
          {snapshot.workers.map((worker) => (
            <li key={worker.employee_id} className="flex flex-col gap-1 rounded-lg bg-neutral-50 p-3 sm:flex-row sm:flex-wrap sm:justify-between">
              <span className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{worker.worker_name} · {worker.worker_identifier}</span>
              <span className="tabular-nums text-neutral-700">
                Gross ${worker.all_work.gross} · Deductions ${worker.all_work.deductions.total} · Net ${worker.all_work.net}
              </span>
              {coversOtherWeeks(worker, weekStart, weekEnd) && (
                <span className="text-neutral-600 sm:basis-full">
                  Paycheck for {worker.all_work.paycheck_covers.map((cover) => weekLabel(cover.start_date, cover.end_date)).join(' and ')}.
                  {' '}Full paycheck; it also appears on the other week(s) it covers.
                </span>
              )}
            </li>
          ))}
        </ul>
      </div>
    </div>
  );
}
