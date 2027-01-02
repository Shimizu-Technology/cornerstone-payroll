import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, ChartColumn, FileSpreadsheet, FileText, LoaderCircle } from 'lucide-react';
import { workDurationParts } from '@/lib/work-duration';
import { EmployeeApiError, type EmployeeApi, type WorkSummaryFormat } from './api';
import { useReadySession } from './contexts';
import { saveAttachment } from './download';
import { focusHeadingOnNextScreen } from './focus';
import { Card, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData, type DataState, type LoadErrorKind } from './useEmployeeData';
import { workSummaryFilename, type WorkSummaryAmount, type WorkSummaryState } from './work-summary-contracts';

/** The worker's pay-period work summary in the employee app (p2.04). */
export const WORK_SUMMARY_PATH = '/clock/summary';

function durationLabel(minutes: number): string {
  const { negative, hours, minutes: rest } = workDurationParts(minutes * 60);
  const sign = negative ? '−' : '';
  if (hours === 0) return `${sign}${rest} min`;
  return rest === 0 ? `${sign}${hours} h` : `${sign}${hours} h ${rest} min`;
}

function downloadProblem(error: unknown): string {
  const kind = error instanceof EmployeeApiError ? error.kind : null;
  if (kind === 'offline') return "You're offline. Connect, then download again.";
  if (kind === 'network') return "We couldn't reach the server. Try the download again.";
  if (kind === 'not_found' || kind === 'resource_not_found') return "This summary isn't available anymore.";
  if (kind === 'invalid') return 'This period list is out of date. Reload to refresh the period list.';
  return "We couldn't download this summary. Try again.";
}

/** Time clock says "Waiting for approval" for the same hours, so this page does too. The PDF and CSV keep the API's label. */
function statusLabel(status: WorkSummaryState['statuses'][number]): string {
  return status.key === 'pending' ? 'Waiting for approval' : status.label;
}

/** The amounts by status that aren't zero, for one row: "1.00 Approved · 0.50 Waiting for approval". */
function statusLine(byStatus: Record<string, WorkSummaryAmount>, statuses: WorkSummaryState['statuses']): string | null {
  if (statuses.length < 2) return null;
  const parts = statuses.filter((status) => byStatus[status.key]?.minutes).map((status) => `${byStatus[status.key].hours} ${statusLabel(status)}`);
  return parts.length > 0 ? parts.join(' · ') : null;
}

function Downloads({ data, download, onSessionError }: {
  data: WorkSummaryState;
  download: (format: WorkSummaryFormat) => Promise<Blob>;
  onSessionError?: (error: EmployeeApiError) => void;
}): ReactElement {
  const [working, setWorking] = useState<WorkSummaryFormat | null>(null);
  const [problem, setProblem] = useState<string | null>(null);

  const start = (format: WorkSummaryFormat): void => {
    setWorking(format);
    setProblem(null);
    download(format).then((blob) => {
      saveAttachment(blob, workSummaryFilename(data, format));
      setWorking(null);
    }, (error: unknown) => {
      setWorking(null);
      if (onSessionError && isSessionError(error)) onSessionError(error);
      else setProblem(downloadProblem(error));
    });
  };

  // Fixed labels: the icon turns into a spinner, so the buttons never move (UI-07).
  return (
    <div>
      <div className="emp-summary-downloads">
        <EmpButton variant="secondary" className="emp-btn-small" disabled={working !== null} aria-busy={working === 'csv'} onClick={() => start('csv')}>
          {working === 'csv' ? <LoaderCircle aria-hidden="true" className="size-4 motion-safe:animate-spin" /> : <FileSpreadsheet aria-hidden="true" className="size-4" />}
          Download CSV
        </EmpButton>
        <EmpButton variant="secondary" className="emp-btn-small" disabled={working !== null} aria-busy={working === 'pdf'} onClick={() => start('pdf')}>
          {working === 'pdf' ? <LoaderCircle aria-hidden="true" className="size-4 motion-safe:animate-spin" /> : <FileText aria-hidden="true" className="size-4" />}
          Download PDF
        </EmpButton>
      </div>
      <div className="emp-summary-feedback">
        {working && <p role="status" className="sr-only">Preparing your {working.toUpperCase()}…</p>}
        {problem && <FormMessage tone="bad">{problem}</FormMessage>}
      </div>
    </div>
  );
}

function Breakdown({ data }: { data: WorkSummaryState }): ReactElement {
  if (data.clients.length === 0) return <p className="text-neutral-600">No hours recorded in this period.</p>;
  return (
    <ul className="emp-summary-clients" aria-label="Hours by client">
      {data.clients.map((client, clientIndex) => (
        <li key={`${clientIndex}:${client.name}`} className="emp-summary-client">
          <div className="emp-summary-row emp-summary-row-client">
            <span className="min-w-0 [overflow-wrap:anywhere]">
              {client.name}
              {client.internal && <span className="emp-summary-tag">Internal</span>}
            </span>
            <span className="emp-summary-hours">{client.hours} h</span>
          </div>
          {client.categories.map((category, categoryIndex) => (
            <div key={`${categoryIndex}:${category.name}`} className="emp-summary-category">
              <div className="emp-summary-row emp-summary-row-category">
                <span className="min-w-0 [overflow-wrap:anywhere]">{category.name}</span>
                <span className="emp-summary-hours">{category.hours} h</span>
              </div>
              <ul aria-label={`${client.name}, ${category.name}`}>
                {category.tasks.map((task, taskIndex) => {
                  const statuses = statusLine(task.byStatus, data.statuses);
                  return (
                    <li key={`${taskIndex}:${task.name}`} className="emp-summary-task">
                      <div className="emp-summary-row">
                        <span className="min-w-0 [overflow-wrap:anywhere]">{task.name}</span>
                        <span className="emp-summary-hours">{task.hours} h</span>
                      </div>
                      {statuses && <p className="emp-summary-status">{statuses}</p>}
                    </li>
                  );
                })}
              </ul>
            </div>
          ))}
        </li>
      ))}
    </ul>
  );
}

/**
 * The summary itself: the period picker, the grand total by status and source,
 * the client, category and task breakdown, the downloads and the notes. Every
 * number comes from the API as it is, so it matches the CSV and the PDF.
 */
function WorkSummaryView({ state, period, onSelectPeriod, onRetry, download, onSessionError }: {
  state: DataState<WorkSummaryState> | { status: 'unavailable' };
  period: string | null;
  onSelectPeriod: (key: string) => void;
  onRetry: () => void;
  download: (period: string, format: WorkSummaryFormat) => Promise<Blob>;
  onSessionError?: (error: EmployeeApiError) => void;
}): ReactElement {
  const data = state.status === 'ready' ? state.data : null;
  const selected = data?.period.key ?? period ?? '';
  // Where the hours came from, only when they came from more than one place.
  const sources = data?.sources.filter((source) => data.totals.bySource[source.key].minutes !== 0) ?? [];
  const earlier = data?.periods.filter((row) => row.startDate < data.period.startDate).sort((a, b) => b.startDate.localeCompare(a.startDate))[0];
  const downloadPeriod = useCallback((format: WorkSummaryFormat) => download(selected, format), [download, selected]);

  return (
    <>
      <Card>
        <div className="emp-field">
          <label htmlFor="emp-summary-period" className="emp-label">Pay period</label>
          <select id="emp-summary-period" className="emp-input min-h-11" value={selected} disabled={!data}
            onChange={(event) => onSelectPeriod(event.target.value)}>
            {!data && <option value={selected}>Loading…</option>}
            {data?.periods.map((row) => (
              <option key={row.key} value={row.key}>{row.label}{row.current ? ' (current)' : ''}</option>
            ))}
          </select>
        </div>
      </Card>

      {state.status === 'loading' && <Card><SkeletonRows rows={4} label="Loading your hours" /></Card>}
      {state.status === 'error' && <Card><LoadProblem kind={state.kind} onRetry={onRetry} what="your hours" /></Card>}
      {state.status === 'unavailable' && (
        <Card>
          <div className="flex flex-col items-start gap-2" role="alert">
            <p className="text-neutral-700">Your hours can&apos;t be shown right now.</p>
            <EmpButton variant="secondary" className="emp-btn-small" onClick={onRetry}>Try again</EmpButton>
          </div>
        </Card>
      )}

      {data && (
        <>
          <Card title="Total">
            {data.totals.minutes === 0 ? (
              <div className="space-y-2">
                <p className="font-semibold text-neutral-900">No hours yet for {data.period.label}.</p>
                {earlier && <EmpButton variant="secondary" onClick={() => onSelectPeriod(earlier.key)}>See {earlier.label}</EmpButton>}
              </div>
            ) : <>
            <p className="emp-summary-total">
              <span className="font-display text-3xl font-extrabold tabular-nums">{data.totals.hours}</span>
              <span className="text-neutral-600"> hours · {durationLabel(data.totals.minutes)}</span>
            </p>
            <dl className="emp-summary-breakdown">
              {data.statuses.filter((status) => data.totals.byStatus[status.key].minutes !== 0).map((status) => (
                <div key={status.key}>
                  <dt>{statusLabel(status)}</dt>
                  <dd>{data.totals.byStatus[status.key].hours} h</dd>
                </div>
              ))}
              {sources.length > 1 && sources.map((source) => (
                <div key={source.key}>
                  <dt>{source.key === 'clock' ? 'Time clock shifts' : source.label}</dt>
                  <dd>{data.totals.bySource[source.key].hours} h</dd>
                </div>
              ))}
            </dl>
            <Downloads data={data} download={downloadPeriod} onSessionError={onSessionError} />
            </>}
          </Card>
          {data.totals.minutes !== 0 && <Card title="By client, category and task">
            <Breakdown data={data} />
          </Card>}
          <Card title="What's included">
            <ul className="emp-summary-notes">
              {data.notes.map((note) => <li key={note}>{note}</li>)}
            </ul>
          </Card>
        </>
      )}
    </>
  );
}

/** An unknown period in the address falls back to the current one rather than failing. */
function withPeriodFallback(load: (period: string | null) => Promise<WorkSummaryState>, period: string | null): Promise<WorkSummaryState> {
  return load(period).catch((error: unknown) => {
    if (period && error instanceof EmployeeApiError && error.kind === 'invalid') return load(null);
    throw error;
  });
}

/** Employee app: the linked worker's own summary, opened from Time clock. */
export function WorkSummaryScreen(): ReactElement {
  const { api, state: session, reportError } = useReadySession();
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock);
  // The period lives in the address, so back and reload return to it (UX-05).
  const [params, setParams] = useSearchParams();
  const period = params.get('period');
  const { state, reload } = useEmployeeData<WorkSummaryState>(
    enabled ? `work-summary:${period ?? 'current'}` : null,
    (client, id, signal) => withPeriodFallback((key) => client.workSummary(id, key, signal), period),
    { refreshOnEntry: true },
  );
  const download = useCallback((key: string, format: WorkSummaryFormat) => api.workSummaryFile(linkId, key, format), [api, linkId]);

  // A period the API didn't list falls back to the current one; drop it from the address too.
  const shownPeriod = state.status === 'ready' ? state.data.period.key : null;
  const staleAddress = period !== null && shownPeriod !== null && shownPeriod !== period;
  useEffect(() => {
    if (staleAddress) setParams({}, { replace: true });
  }, [staleAddress, setParams]);

  const back = (
    <Link to="/clock" className="emp-back" onClick={focusHeadingOnNextScreen}>
      <ArrowLeft aria-hidden="true" className="size-5" />
      Back to Time clock
    </Link>
  );

  if (!enabled) {
    return (
      <Page title="My hours" before={back}>
        <Card><Placeholder icon={ChartColumn} title="Your hours aren't shown here"><p>Time clock is not turned on for this employer.</p></Placeholder></Card>
      </Page>
    );
  }

  return (
    <Page title="My hours" before={back}>
      <WorkSummaryView
        state={state}
        period={period}
        onSelectPeriod={(key) => setParams({ period: key }, { replace: true })}
        onRetry={reload}
        download={download}
        onSessionError={reportError}
      />
    </Page>
  );
}

function loadErrorKind(error: unknown): LoadErrorKind {
  const kind = error instanceof EmployeeApiError ? error.kind : null;
  return kind === 'offline' || kind === 'network' || kind === 'rate_limited' || kind === 'employee_app_unavailable' ? kind : 'server';
}

/**
 * Time entry: a time-only contributor's own entries on this grant. A refusal
 * stays in this card, so time entry above it keeps working; submitting
 * rechecks the grant itself.
 */
export function TimeOnlySummary({ api, grantId, refreshKey }: { api: EmployeeApi; grantId: string; refreshKey: number }): ReactElement {
  const [period, setPeriod] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [state, setState] = useState<DataState<WorkSummaryState> | { status: 'unavailable' }>({ status: 'loading' });
  const loadedPeriod = useRef(period);

  useEffect(() => {
    const controller = new AbortController();
    // A saved entry refreshes the numbers in place; only a new period or a retry shows the loading state.
    const refreshing = loadedPeriod.current === period;
    loadedPeriod.current = period;
    setState((current) => (refreshing && current.status === 'ready' ? current : { status: 'loading' }));
    withPeriodFallback((key) => api.timeOnlySummary(grantId, key, controller.signal), period).then((data) => {
      if (!controller.signal.aborted) setState({ status: 'ready', data });
    }, (error: unknown) => {
      if (controller.signal.aborted) return;
      setState(isSessionError(error) ? { status: 'unavailable' } : { status: 'error', kind: loadErrorKind(error) });
    });
    return () => controller.abort();
  }, [api, grantId, period, attempt, refreshKey]);

  const download = useCallback((key: string, format: WorkSummaryFormat) => api.timeOnlySummaryFile(grantId, key, format), [api, grantId]);

  return (
    <WorkSummaryView
      state={state}
      period={period}
      onSelectPeriod={setPeriod}
      onRetry={() => setAttempt((count) => count + 1)}
      download={download}
    />
  );
}
