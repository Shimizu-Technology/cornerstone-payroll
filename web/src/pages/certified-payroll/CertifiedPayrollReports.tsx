import { useEffect, useState, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { useAuth } from '@/contexts/AuthContext';
import { saveBlob } from '@/lib/save-blob';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedReportRecord,
  type CertifiedReportsResponse,
  type CertifiedReportStatus,
  type CertifiedReportWdReference,
  type CertifiedReportWeek,
  type PortalExportsSummary,
} from '@/services/certified-payroll';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';
import { ReviseReportPanel } from './ReviseReportPanel';
import { SignatureSummary, SignReportPanel } from './SignReportPanel';
import { modificationLabel, shortDate, wh347Filename } from './labels';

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
  blocked_correction: 'Needs support review',
  waiting_on_earlier: 'Waiting on an earlier week',
};

type ReportSnapshot = NonNullable<CertifiedReportRecord['snapshot']>;
type ReportWorker = ReportSnapshot['workers'][number];
type ReportRow = ReportSnapshot['rows'][number];

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

function weekLabel(start: string, end: string): string {
  return `${shortDate(start)} – ${shortDate(end)}`;
}

// "A", "A and B", "A, B and C".
function listText(items: string[]): string {
  return items.length < 3 ? items.join(' and ') : `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`;
}

function referenceText(reference: CertifiedReportWdReference): string {
  return `${reference.wd_number} ${modificationLabel(reference.modification_number)}`;
}

function hours(value: string): string {
  return Number(value).toFixed(2);
}

function weekdayLabels(snapshot: ReportSnapshot): string[] {
  return snapshot.days.map((day) => {
    const [year, month, date] = day.split('-').map(Number);
    return new Date(year, month - 1, date).toLocaleDateString('en-US', { weekday: 'short' });
  });
}

// ISO dates compare as strings.
function coversOtherWeeks(worker: ReportWorker, weekStart: string, weekEnd: string): boolean {
  return (worker.all_work.paycheck_covers ?? []).some((cover) => cover.start_date < weekStart || cover.end_date > weekEnd);
}

export function CertifiedPayrollReports(): ReactElement {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();
  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedReportsResponse | null | undefined>();
  // The project the operator asked for; null means the server's default.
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
  // While another project is loading (or failed to load), the page shows none of the old project's weeks or actions.
  const projectPending = project !== null && projectId !== null && project.id !== projectId;
  const openWeeks = (data?.weeks ?? []).filter((week) => week.state !== 'reported');
  // The oldest buildable week gets Build. The server already marks a week that must wait as waiting_on_earlier;
  // a week that can't be built (waiting on a payroll, blocked on a correction) never holds later weeks.
  const nextWeek = [...openWeeks].reverse().find((week) => week.state === 'ready' || week.state === 'no_work_needed');

  async function build(week: CertifiedReportWeek): Promise<void> {
    if (!project) return;
    setBuilding(week.week_starting_on);
    try {
      const { report } = await certifiedPayrollApi.buildReport(companyId, project.id, week.week_starting_on);
      notify({ tone: 'success', message: `Report ${report.label} built for the week of ${shortDate(report.week_starting_on)}.` });
      setOpenReportId(report.id);
      setAttempt((value) => value + 1);
    } catch (problem) {
      notify({ tone: 'error', message: message(problem, 'The report could not be built.') });
      // 409/422: the weeks changed under the operator (another build, a payroll, a setting); show them as they are now.
      if (problem instanceof ApiError && (problem.status === 409 || problem.status === 422)) setAttempt((value) => value + 1);
    } finally {
      setBuilding(null);
    }
  }

  function retry(): void {
    setError('');
    setAttempt((value) => value + 1);
  }

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Weekly certified reports"
        description="One numbered report per project per week, built from committed payrolls. Download each report on Form WH-347, and have your certifying official sign it."
      />
      <div className="mx-auto max-w-6xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && (
          <Alert tone="error">
            <span className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <span>{error}</span>
              <Button variant="secondary" className="min-h-11" onClick={retry}>Try again</Button>
            </span>
          </Alert>
        )}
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
                  value={String(projectId ?? project.id)}
                  onChange={(event) => { setOpenReportId(null); setError(''); setProjectId(Number(event.target.value)); }}
                  options={data.projects.map((row) => ({ value: String(row.id), label: `${row.code} · ${row.name}` }))}
                />
              </div>
            )}
            {projectPending ? (
              !error && <p role="status" className="text-sm text-neutral-600">Loading the project's weekly reports…</p>
            ) : (
              <ProjectWeeks
                companyId={companyId}
                data={data}
                project={project}
                openWeeks={openWeeks}
                nextWeek={nextWeek}
                building={building}
                openReportId={openReportId}
                onBuild={build}
                onToggleReport={(reportId) => setOpenReportId(openReportId === reportId ? null : reportId)}
                onChanged={(done) => { notify({ tone: 'success', message: done }); setAttempt((value) => value + 1); }}
                onStale={() => setAttempt((value) => value + 1)}
              />
            )}
          </>
        )}
      </div>
    </div>
  );
}

function ProjectWeeks({
  companyId, data, project, openWeeks, nextWeek, building, openReportId, onBuild, onToggleReport, onChanged, onStale,
}: {
  companyId: number;
  data: CertifiedReportsResponse;
  project: NonNullable<CertifiedReportsResponse['project']>;
  openWeeks: CertifiedReportWeek[];
  nextWeek: CertifiedReportWeek | undefined;
  building: string | null;
  openReportId: number | null;
  onBuild: (week: CertifiedReportWeek) => Promise<void>;
  onToggleReport: (reportId: number) => void;
  onChanged: (done: string) => void;
  onStale: () => void;
}): ReactElement {
  return (
    <>
      <p className="text-sm text-neutral-700">
        <span className="font-medium text-neutral-950">{project.code}</span> · {project.name}. Next report number:{' '}
        <span className="font-medium text-neutral-950">#{project.next_payroll_sequence_number}</span>.{' '}
        {project.requires_no_work_reports ? 'Idle weeks get a No Work report.' : 'Idle weeks are skipped.'}
      </p>

      <Card>
        <CardHeader><CardTitle>Weeks to report</CardTitle></CardHeader>
        <CardContent className="space-y-4">
          {openWeeks.length === 0 ? (
            <p className="text-sm text-neutral-600">Every week with committed covered work has a report.</p>
          ) : (
            <ul className="divide-y divide-neutral-100">
              {openWeeks.map((week) => {
                const isNext = nextWeek?.week_starting_on === week.week_starting_on;
                return (
                  <li key={week.week_starting_on} className="flex flex-col gap-2 py-4 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0 space-y-2">
                      <p className="font-medium text-neutral-950">Week of {weekLabel(week.week_starting_on, week.week_ending_on)}</p>
                      {week.partial && (
                        <p className="text-sm text-neutral-600">
                          A workweek change leaves this week only {listText(week.held_ranges
                            .map((range) => (range.start === range.end ? shortDate(range.start) : weekLabel(range.start, range.end))))}.
                        </p>
                      )}
                      <div className="flex flex-wrap items-center gap-2">
                        <Badge variant={week.state === 'ready' || week.state === 'no_work_needed' ? 'info' : 'outline'}>{WEEK_STATE_LABELS[week.state]}</Badge>
                        {week.message && <span className="text-sm text-neutral-600">{week.message}</span>}
                      </div>
                    </div>
                    {data.can_manage && isNext && (
                      <Button
                        onClick={() => { void onBuild(week); }}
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
            <ul className="space-y-4">
              {data.reports.map((report) => (
                <li key={report.id} className="rounded-xl border border-neutral-200">
                  <button
                    type="button"
                    aria-expanded={openReportId === report.id}
                    onClick={() => onToggleReport(report.id)}
                    className="flex min-h-11 w-full flex-col gap-2 rounded-xl p-4 text-left hover:bg-neutral-50 sm:flex-row sm:items-center sm:justify-between"
                  >
                    <span className="min-w-0">
                      <span className="block font-medium text-neutral-950">Report {report.label} · week of {weekLabel(report.week_starting_on, report.week_ending_on)}</span>
                      <span className="block text-sm text-neutral-600">
                        {report.no_work_performed
                          ? 'No work performed on this project this week.'
                          : `${report.totals?.workers ?? 0} worker${report.totals?.workers === 1 ? '' : 's'} · project gross $${report.totals?.project_gross ?? '0.00'}`}
                      </span>
                      {report.late_note && <span className="block text-sm text-neutral-600">{report.late_note}</span>}
                      {report.correction_notice && <span className="block text-sm font-medium text-warning-800">{report.correction_notice}</span>}
                    </span>
                    <span className="flex flex-wrap gap-2">
                      <Badge variant={STATUS_VARIANTS[report.status]}>{STATUS_LABELS[report.status]}</Badge>
                      {report.no_work_performed && <Badge variant="outline">No Work</Badge>}
                      {report.final_report && <Badge variant="info">Final</Badge>}
                      {report.late_after_report_id !== null && <Badge variant="outline">Late</Badge>}
                      {report.correction_notice && <Badge variant="warning">Needs revision</Badge>}
                    </span>
                  </button>
                  {openReportId === report.id && (
                    <ReportDetail
                      companyId={companyId}
                      reportId={report.id}
                      canManage={data.can_manage}
                      portalExports={data.portal_exports}
                      projectId={project.id}
                      onChanged={onChanged}
                      onStale={onStale}
                    />
                  )}
                </li>
              ))}
            </ul>
          )}
        </CardContent>
      </Card>
    </>
  );
}

function ReportDetail({ companyId, reportId, canManage, portalExports, projectId, onChanged, onStale }: {
  companyId: number;
  reportId: number;
  canManage: boolean;
  /** Portal exports (CP-2.2); absent or off hides the Export action. */
  portalExports?: PortalExportsSummary;
  projectId: number;
  onChanged: (done: string) => void;
  /** The report changed under the operator: reload the list too. */
  onStale: () => void;
}): ReactElement {
  const [report, setReport] = useState<CertifiedReportRecord | null>(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.getReport(companyId, reportId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setReport(result.report); } })
      .catch((problem: unknown) => { if (!controller.signal.aborted) setError(message(problem, 'The report could not be loaded.')); });
    return () => controller.abort();
  }, [companyId, reportId, attempt]);

  async function run(key: string, action: () => Promise<{ report: CertifiedReportRecord }>, done: string): Promise<void> {
    setBusy(key);
    setError('');
    try {
      const result = await action();
      setReport(result.report);
      setAttempt((value) => value + 1);
      onChanged(done);
    } catch (problem) {
      setError(message(problem, 'That change could not be saved.'));
      // 409: the report changed (or can't take this step); show it as it is now so the operator reviews it again.
      if (problem instanceof ApiError && problem.status === 409) {
        setAttempt((value) => value + 1);
        onStale();
      }
    } finally {
      setBusy(null);
    }
  }

  async function downloadPdf(target: CertifiedReportRecord, original = false): Promise<void> {
    if (busy) return;
    setBusy(original ? 'signed-original' : 'pdf');
    setError('');
    try {
      const { blob, filename } = original
        ? await certifiedPayrollApi.downloadSignedReportPdf(companyId, target.id)
        : await certifiedPayrollApi.downloadReportPdf(companyId, target.id);
      saveBlob(blob, filename || wh347Filename(target));
    } catch (problem) {
      setError(message(problem, 'The WH-347 could not be downloaded.'));
    } finally {
      setBusy(null);
    }
  }

  if (error && !report) return <div className="border-t border-neutral-100 p-4"><Alert tone="error">{error}</Alert></div>;
  if (!report?.snapshot) return <p role="status" className="border-t border-neutral-100 p-4 text-sm text-neutral-600">Loading the report…</p>;

  const snapshot = report.snapshot;
  const isDraft = report.status === 'draft';
  // From the server, by week order (a late report has a higher number but an earlier week).
  const laterReportLabel = report.later_report_label ?? null;
  const finalBlocked = !report.final_report && laterReportLabel !== null;
  const signedCopy = report.status !== 'superseded' && Boolean(report.signature);
  return (
    <div className="space-y-4 border-t border-neutral-100 p-4">
      {error && <Alert tone="error">{error}</Alert>}
      {report.stale && (
        <Alert tone="warning">
          {report.message ?? 'Payroll data for this week changed since this report was built.'}{' '}
          {isDraft ? 'Rebuild it before marking it ready.' : report.status === 'ready_for_signature' ? 'Reopen it and rebuild it.' : 'It needs a revision.'}
        </Alert>
      )}
      {report.correction_notice && <Alert tone="warning">{report.correction_notice}</Alert>}
      {report.late_note && <p className="text-sm text-neutral-700">{report.late_note}</p>}
      {report.revision_note && <p className="text-sm text-neutral-700">{report.revision_note}</p>}
      {report.revision_reason && <p className="text-sm text-neutral-700">Revised: {report.revision_reason}</p>}
      <dl className="grid gap-2 text-sm sm:grid-cols-3">
        <div><dt className="text-neutral-600">Wage determinations</dt><dd className="font-medium text-neutral-950">{report.wd_references.map(referenceText).join(', ') || 'None'}</dd></div>
        <div><dt className="text-neutral-600">Hours (straight / overtime)</dt><dd className="font-medium text-neutral-950">{hours(snapshot.totals.st_hours)} / {hours(snapshot.totals.ot_hours)}</dd></div>
        <div><dt className="text-neutral-600">Project gross</dt><dd className="font-medium text-neutral-950">${snapshot.totals.project_gross}</dd></div>
      </dl>

      <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
        <Button variant="secondary" className="min-h-11" loading={busy === 'pdf'} loadingLabel="Preparing PDF…"
          disabled={Boolean(report.pdf_unavailable_reason)}
          aria-describedby={`pdf-note-${report.id}`} onClick={() => { void downloadPdf(report); }}>
          {signedCopy ? 'Download signed WH-347' : 'Download WH-347 (PDF)'}
        </Button>
        <p id={`pdf-note-${report.id}`} className="text-sm text-neutral-600">
          {report.pdf_unavailable_reason
            ?? (report.status === 'superseded'
              ? 'Every page is marked SUPERSEDED: a later revision replaces this report.'
              : signedCopy
                ? (report.signature?.signing_method === 'wet' ? 'The ink-signed scan, exactly as it was uploaded.' : 'The signed form, exactly as it was stored when signed.')
                : 'Every page is marked DRAFT until the report is signed.')}
        </p>
      </div>

      {report.signature && <SignatureSummary signature={report.signature} />}
      {report.signature && report.status === 'superseded' && (
        <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
          <Button variant="secondary" className="min-h-11" loading={busy === 'signed-original'} loadingLabel="Preparing file…"
            onClick={() => { void downloadPdf(report, true); }}>
            Download signed original
          </Button>
          <p className="text-sm text-neutral-600">The form as it was signed, before the revision replaced it.</p>
        </div>
      )}
      {canManage && report.status === 'ready_for_signature' && !report.stale && (
        <SignReportPanel companyId={companyId} report={report}
          onSigned={(signed, method) => {
            setReport(signed);
            setAttempt((value) => value + 1);
            onChanged(method === 'wet' ? `Report ${signed.label} is signed in ink.` : `Report ${signed.label} is signed.`);
          }}
          onStale={(reason) => {
            setError(reason);
            setAttempt((value) => value + 1);
            onStale();
          }}
        />
      )}
      {portalExports?.on && (
        <PortalExportAction companyId={companyId} projectId={projectId} report={report} portalExports={portalExports} />
      )}

      {canManage && (
        <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
          {isDraft && (
            <>
              <Button variant="secondary" className="min-h-11" loading={busy === 'rebuild'} loadingLabel="Rebuilding…"
                onClick={() => { void run('rebuild', () => certifiedPayrollApi.reportAction(companyId, report.id, 'rebuild', report.version), `Report ${report.label} rebuilt from committed payroll.`); }}>
                Rebuild from payroll
              </Button>
              <Button variant="secondary" className="min-h-11" loading={busy === 'final'} disabled={finalBlocked}
                aria-describedby={finalBlocked ? `final-blocked-${report.id}` : undefined}
                onClick={() => { void run('final', () => certifiedPayrollApi.setReportFinal(companyId, report.id, !report.final_report, report.version),
                  report.final_report ? `Report ${report.label} is no longer marked Final.` : `Report ${report.label} is marked Final.`); }}>
                {report.final_report ? 'Unmark Final' : 'Mark as Final report'}
              </Button>
              {report.revision_kind && report.stale && report.conversion_sha256 && (() => {
                const target = report.revision_kind === 'non_money' ? 'correction' : 'non_money';
                const digest = report.conversion_sha256;
                return (
                  <Button variant="secondary" className="min-h-11" loading={busy === 'convert'} loadingLabel="Rebuilding…"
                    onClick={() => { void run('convert', () => certifiedPayrollApi.rebuildAsKind(companyId, report.id, report.version, target, digest),
                      target === 'correction' ? `Report ${report.label} rebuilt as a pay correction.` : `Report ${report.label} rebuilt as a label or statement revision.`); }}>
                    {target === 'correction' ? 'Rebuild as a pay correction' : 'Rebuild as a label or statement revision'}
                  </Button>
                );
              })()}
              <Button className="min-h-11" loading={busy === 'ready'} loadingLabel="Checking…" disabled={report.stale}
                onClick={() => { void run('ready', () => certifiedPayrollApi.reportAction(companyId, report.id, 'ready', report.version), `Report ${report.label} is ready for signature.`); }}>
                Mark ready for signature
              </Button>
            </>
          )}
          {isDraft && finalBlocked && (
            <p id={`final-blocked-${report.id}`} className="text-sm text-neutral-600 sm:basis-full">
              Report {laterReportLabel} covers a later week, so only the project's last report can be marked Final.
            </p>
          )}
          {(report.status === 'signed' || report.status === 'submitted') && (
            <div className="sm:basis-full">
              <ReviseReportPanel companyId={companyId} report={report}
                onRevised={(revision) => {
                  setAttempt((value) => value + 1);
                  onChanged(`${revision.label} is a draft. Check it, mark it ready and sign it again.`);
                }}
                onStale={(reason) => {
                  setError(reason);
                  setAttempt((value) => value + 1);
                  onStale();
                }}
              />
            </div>
          )}
          {report.status === 'ready_for_signature' && (
            <Button variant="secondary" className="min-h-11" loading={busy === 'reopen'}
              onClick={() => { void run('reopen', () => certifiedPayrollApi.reportAction(companyId, report.id, 'reopen', report.version), `Report ${report.label} is a draft again.`); }}>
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

// The report as a file for the prime contractor's portal (CP-2.2): Custom CSV today.
function PortalExportAction({ companyId, projectId, report, portalExports }: {
  companyId: number;
  projectId: number;
  report: CertifiedReportRecord;
  portalExports: PortalExportsSummary;
}): ReactElement {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const mapping = portalExports.mappings.find((row) => row.portal_type === 'custom_csv' && row.available);
  const reason = report.export_unavailable_reason ?? null;

  async function exportFile(): Promise<void> {
    if (busy || !mapping) return;
    setBusy(true);
    setError('');
    try {
      const { blob, filename } = await certifiedPayrollApi.exportReport(companyId, report.id, mapping.portal_type);
      saveBlob(blob, filename || `Certified_${report.project_code}_Payroll_${report.payroll_sequence_number}.csv`);
    } catch (problem) {
      setError(message(problem, 'The export could not be prepared.'));
    } finally {
      setBusy(false);
    }
  }

  if (!mapping) {
    return (
      <p className="text-sm text-neutral-600">
        To export this report for a contractor portal,{' '}
        <Link to={`/companies/${companyId}/certified-payroll/projects/${projectId}`} className="font-medium text-primary-700 underline">
          set up the Custom CSV export on the project
        </Link>.
      </p>
    );
  }

  return (
    <div className="space-y-2">
      {error && <Alert tone="error">{error}</Alert>}
      <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
        <Button variant="secondary" className="min-h-11" loading={busy} loadingLabel="Preparing export…" disabled={Boolean(reason)}
          aria-describedby={`export-note-${report.id}`} onClick={() => { void exportFile(); }}>
          Export for portal (Custom CSV)
        </Button>
        <p id={`export-note-${report.id}`} className="text-sm text-neutral-600">
          {reason ?? `Up to ${mapping.max_rows_per_file} rows a file; a bigger week downloads as a ZIP of several files.${
            mapping.include_pii ? ' Includes full SSNs and home contact details.' : ''}`}
        </p>
      </div>
    </div>
  );
}

// Phones: each day's straight-time (and overtime) hours in a 7-column strip.
function DailyStrip({ row, labels }: { row: ReportRow; labels: string[] }): ReactElement {
  return (
    <dl className="grid grid-cols-7 gap-2 text-center text-xs" aria-label={`Daily hours for ${row.worker_name}, ${row.classification_name}`}>
      {row.daily.map((day, index) => {
        const worked = Number(day.st_hours) + Number(day.ot_hours) > 0;
        return (
          <div key={day.date} className="min-w-0">
            <dt className="text-neutral-600">{labels[index]}</dt>
            <dd className={`tabular-nums ${worked ? 'font-medium text-neutral-950' : 'text-neutral-500'}`}>
              {worked ? hours(day.st_hours) : '–'}
              {Number(day.ot_hours) > 0 && <span className="block text-amber-800">+{hours(day.ot_hours)} OT</span>}
            </dd>
          </div>
        );
      })}
    </dl>
  );
}

function ReportRows({ snapshot }: { snapshot: ReportSnapshot }): ReactElement {
  const days = weekdayLabels(snapshot);
  const weekStart = snapshot.days[0];
  const weekEnd = snapshot.days[snapshot.days.length - 1];
  return (
    <div className="space-y-4">
      {/* Phones: one card per row, with the week's days. */}
      <ul className="space-y-4 lg:hidden">
        {snapshot.rows.map((row) => (
          <li key={row.entry_number} className="space-y-2 rounded-lg bg-neutral-50 p-4 text-sm">
            <p className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{row.worker_name}</p>
            <p className="text-neutral-700">{row.classification_name}{row.apprentice ? ' (apprentice)' : ''} · ${row.basic_rate_display}/hr</p>
            <DailyStrip row={row} labels={days} />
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
              <th scope="col" className="py-2 pr-4">Worker</th>
              <th scope="col" className="py-2 pr-4">Classification</th>
              {days.map((day, index) => <th key={snapshot.days[index]} scope="col" className="px-2 py-2 text-right">{day}</th>)}
              <th scope="col" className="px-2 py-2 text-right">ST / OT</th>
              <th scope="col" className="px-2 py-2 text-right">Rate (ST / OT)</th>
              <th scope="col" className="px-2 py-2 text-right">Cash in lieu</th>
              <th scope="col" className="py-2 pl-2 text-right">Project gross</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-neutral-100">
            {snapshot.rows.map((row) => (
              <tr key={row.entry_number}>
                <td className="py-2 pr-4 font-medium text-neutral-950">{row.worker_name}</td>
                <td className="py-2 pr-4">{row.classification_name}{row.apprentice ? ' (apprentice)' : ''}</td>
                {row.daily.map((day) => (
                  <td key={day.date} className="px-2 py-2 text-right tabular-nums">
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
            <li key={worker.employee_id} className="flex flex-col gap-2 rounded-lg bg-neutral-50 p-4 sm:flex-row sm:flex-wrap sm:justify-between">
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
