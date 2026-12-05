import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { ArrowLeft, Briefcase, CalendarClock, CheckCircle2, History, MapPin, RefreshCw } from 'lucide-react';
import { Link } from 'react-router';
import { EmployeeApiError } from './api';
import type { WorkerScheduleState } from './schedule-contracts';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { shortDate } from './format';
import { Card, Chip, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData } from './useEmployeeData';

const WEEKDAY_NAMES = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'] as const;

function formatMinutes(minutes: number): string {
  const hours24 = Math.floor(minutes / 60) % 24;
  const mins = minutes % 60;
  const period = hours24 >= 12 ? 'PM' : 'AM';
  const hours12 = hours24 % 12 === 0 ? 12 : hours24 % 12;
  return `${hours12}:${String(mins).padStart(2, '0')} ${period}`;
}

function formatWorkdays(days: number[]): string {
  if (days.length === 0) return 'No scheduled days';
  return days.map((d) => WEEKDAY_NAMES[d] ?? String(d)).join(', ');
}

function formatTimestamp(iso: string, timezone = 'Pacific/Guam'): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  try {
    return new Intl.DateTimeFormat('en-US', {
      timeZone: timezone,
      month: 'short',
      day: 'numeric',
      hour: 'numeric',
      minute: '2-digit',
    }).format(date);
  } catch {
    return iso;
  }
}

function selectionErrorMessage(error: unknown): string {
  if (error instanceof EmployeeApiError) {
    switch (error.kind) {
      case 'assignment_changed':
        return 'Your assigned schedule or work choices changed. We refreshed your current choices.';
      case 'site_not_assigned':
        return 'That site is no longer assigned to you for new work.';
      case 'site_archived':
        return 'That site has been archived and cannot be selected for new work.';
      case 'work_category_not_assigned':
        return 'That work category is no longer assigned to you for new work.';
      case 'work_category_archived':
        return 'That work category has been archived and cannot be selected for new work.';
      case 'no_active_assignment':
        return 'You do not have an active schedule or work choice assignment yet.';
      case 'offline':
        return 'You are offline. Reconnect to save your work choice.';
      case 'network':
        return 'Could not reach the server. Please try again.';
      case 'not_found':
        return 'Schedule and work choices are not available for this account.';
      default:
        return 'Could not save your work choice right now. Please try again.';
    }
  }
  return 'Could not save your work choice right now. Please try again.';
}

export function ScheduleHomeCard(): ReactElement {
  return (
    <Card title="Schedule & work choices" className="emp-home-schedule">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-start gap-3">
          <CalendarClock aria-hidden="true" className="mt-0.5 size-6 shrink-0 text-[var(--action)]" />
          <div className="min-w-0">
            <p className="font-semibold">View your schedule, sites, and work categories</p>
            <p className="emp-muted text-sm">Check your assigned shift window and choose allowed work details.</p>
          </div>
        </div>
        <Link to="/schedule" className="emp-btn emp-btn-primary" onClick={focusHeadingOnNextScreen}>
          Open schedule
        </Link>
      </div>
    </Card>
  );
}

export function ScheduleScreen(): ReactElement {
  const { api, state: session, reportError } = useReadySession();
  const enabled = session.info.features.phoneClock === true;
  const load = useCallback(
    (client: typeof api, linkId: string, signal: AbortSignal) => client.schedule(linkId, signal),
    [],
  );
  const { state: dataState, reload: retry, update } = useEmployeeData<WorkerScheduleState>(
    enabled ? 'schedule' : null,
    load,
    { refreshOnEntry: true },
  );
  const current = dataState.status === 'ready' ? dataState.data : null;
  const [siteId, setSiteId] = useState('');
  const [workCategoryId, setWorkCategoryId] = useState('');
  const [note, setNote] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);

  useEffect(() => {
    if (!current) return;
    if (!current.allowedSites.some((s) => s.id === siteId)) {
      const primary = current.allowedSites.find((s) => s.isPrimary) ?? current.allowedSites[0];
      setSiteId(primary?.id ?? '');
    }
    if (!current.allowedWorkCategories.some((c) => c.id === workCategoryId)) {
      setWorkCategoryId(current.allowedWorkCategories[0]?.id ?? '');
    }
  }, [current, siteId, workCategoryId]);

  if (!enabled) {
    return (
      <Page title="Schedule & work choices">
        <Placeholder icon={CalendarClock} title="Schedule not enabled">
          <p>Schedules and work choices are not turned on for this employer.</p>
          <p className="mt-3">
            <Link to="/" className="emp-link" onClick={focusHeadingOnNextScreen}>Back to Home</Link>
          </p>
        </Placeholder>
      </Page>
    );
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (!current || !siteId || !workCategoryId || submitting) return;
    setSubmitting(true);
    setNotice(null);
    setActionError(null);
    try {
      const result = await api.recordWorkChoice(session.link.id, {
        siteId,
        workCategoryId,
        expectedAssignmentVersion: current.assignmentVersion,
        note: note.trim() || undefined,
      });
      update(result.scheduleState);
      setNote('');
      setNotice(`Saved ${result.selection.siteName} · ${result.selection.workCategoryName}.`);
    } catch (err) {
      if (isSessionError(err)) {
        reportError(err);
        return;
      }
      setActionError(selectionErrorMessage(err));
      if (
        err instanceof EmployeeApiError
        && (err.kind === 'assignment_changed' || err.kind === 'site_not_assigned' || err.kind === 'site_archived' || err.kind === 'work_category_not_assigned' || err.kind === 'work_category_archived')
      ) {
        retry();
      }
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <Page title="Schedule & work choices">
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <Link to="/" className="emp-btn emp-btn-quiet" onClick={focusHeadingOnNextScreen}>
          <ArrowLeft aria-hidden="true" className="size-4" />
          <span>Home</span>
        </Link>
        <EmpButton variant="quiet" onClick={retry}>
          <RefreshCw aria-hidden="true" className="size-4" />
          <span>Refresh</span>
        </EmpButton>
      </div>

      {dataState.status === 'error' ? (
        <LoadProblem kind={dataState.kind} onRetry={retry} />
      ) : !current ? (
        <Card title="Loading schedule"><SkeletonRows rows={4} /></Card>
      ) : (
        <div className="space-y-4">
          <Card title="Assigned schedule">
            {current.schedule ? (
              <div className="space-y-2">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className="text-base font-semibold">{current.schedule.name}</p>
                  <Chip tone="brand">{current.schedule.timezone}</Chip>
                </div>
                <p className="text-sm">{formatWorkdays(current.schedule.workdays)}</p>
                <p className="text-sm">
                  {formatMinutes(current.schedule.startTimeMinutes)} – {formatMinutes(current.schedule.endTimeMinutes)}
                  {current.schedule.crossesMidnight ? ' (overnight)' : ''}
                </p>
                <p className="emp-muted text-xs">
                  Early clock-in buffer: {current.schedule.earlyClockInMinutes} min
                  {current.reviewGroup ? ` · Review group: ${current.reviewGroup.name}` : ''}
                </p>
              </div>
            ) : (
              <p className="emp-muted text-sm">
                No active schedule is assigned yet.
                {current.reviewGroup ? ` Review group: ${current.reviewGroup.name}.` : ''}
              </p>
            )}
          </Card>

          <Card title="Allowed sites & work categories">
            <div className="grid gap-4 sm:grid-cols-2">
              <div>
                <p className="emp-label-quiet mb-1 flex items-center gap-1.5">
                  <MapPin aria-hidden="true" className="size-4" />
                  <span>Assigned sites</span>
                </p>
                {current.allowedSites.length > 0 ? (
                  <ul className="space-y-1 text-sm">
                    {current.allowedSites.map((site) => (
                      <li key={site.id} className="flex items-center gap-2">
                        <span>{site.name}</span>
                        {site.isPrimary && <Chip tone="brand">Primary</Chip>}
                      </li>
                    ))}
                  </ul>
                ) : (
                  <p className="emp-muted text-sm">No active sites assigned.</p>
                )}
              </div>

              <div>
                <p className="emp-label-quiet mb-1 flex items-center gap-1.5">
                  <Briefcase aria-hidden="true" className="size-4" />
                  <span>Assigned work categories</span>
                </p>
                {current.allowedWorkCategories.length > 0 ? (
                  <ul className="space-y-1 text-sm">
                    {current.allowedWorkCategories.map((category) => (
                      <li key={category.id}>{category.name}</li>
                    ))}
                  </ul>
                ) : (
                  <p className="emp-muted text-sm">No active work categories assigned.</p>
                )}
              </div>
            </div>
          </Card>

          {current.canSelectWork && (
            <Card title="Select work choices for new work">
              <form className="space-y-3" onSubmit={(event) => { void handleSubmit(event); }}>
                {notice && (
                  <FormMessage tone="success">
                    <span className="inline-flex items-center gap-1.5">
                      <CheckCircle2 aria-hidden="true" className="size-4" />
                      {notice}
                    </span>
                  </FormMessage>
                )}
                {actionError && <FormMessage tone="error">{actionError}</FormMessage>}

                <label className="block text-sm">
                  <span className="emp-label-quiet mb-1 block">Site</span>
                  <select
                    className="emp-input w-full"
                    value={siteId}
                    onChange={(event) => setSiteId(event.target.value)}
                    required
                  >
                    {current.allowedSites.map((site) => (
                      <option key={site.id} value={site.id}>
                        {site.name}{site.isPrimary ? ' (Primary)' : ''}
                      </option>
                    ))}
                  </select>
                </label>

                <label className="block text-sm">
                  <span className="emp-label-quiet mb-1 block">Work category</span>
                  <select
                    className="emp-input w-full"
                    value={workCategoryId}
                    onChange={(event) => setWorkCategoryId(event.target.value)}
                    required
                  >
                    {current.allowedWorkCategories.map((category) => (
                      <option key={category.id} value={category.id}>
                        {category.name}
                      </option>
                    ))}
                  </select>
                </label>

                <label className="block text-sm">
                  <span className="emp-label-quiet mb-1 block">Note (optional)</span>
                  <input
                    type="text"
                    className="emp-input w-full"
                    maxLength={240}
                    value={note}
                    onChange={(event) => setNote(event.target.value)}
                    placeholder="Optional work note"
                  />
                </label>

                <EmpButton type="submit" variant="primary" disabled={submitting || !siteId || !workCategoryId}>
                  {submitting ? 'Saving...' : 'Save work choice'}
                </EmpButton>
              </form>
            </Card>
          )}

          <Card title="Recorded work choices">
            {current.recordedChoices.length > 0 ? (
              <ul className="divide-y divide-[var(--border)]">
                {current.recordedChoices.map((item) => (
                  <li key={item.id} className="py-2.5 text-sm">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <span className="font-semibold">
                        {item.siteName} · {item.workCategoryName}
                      </span>
                      <span className="emp-muted text-xs">
                        {shortDate(item.workDate)} · {formatTimestamp(item.recordedAt, item.timezone)}
                      </span>
                    </div>
                    <div className="mt-1 flex flex-wrap gap-1.5 text-xs">
                      {item.siteStatus === 'archived' && <Chip tone="muted">Site archived</Chip>}
                      {item.workCategoryStatus === 'archived' && <Chip tone="muted">Category archived</Chip>}
                      {item.scheduleName && <span className="emp-muted">Schedule: {item.scheduleName}</span>}
                      {item.reviewGroupName && <span className="emp-muted">Review group: {item.reviewGroupName}</span>}
                    </div>
                    {item.note && <p className="emp-muted mt-1 text-xs">{item.note}</p>}
                  </li>
                ))}
              </ul>
            ) : (
              <Placeholder icon={History} title="No recorded choices yet">
                <p>Choices you save for new work will stay readable here even if an option is later archived.</p>
              </Placeholder>
            )}
          </Card>
        </div>
      )}
    </Page>
  );
}
