import { useCallback, useState, type ReactElement } from 'react';
import { ArrowLeft, Briefcase, CalendarClock, CalendarOff, Clock, History, MapPin, RefreshCw } from 'lucide-react';
import { Link } from 'react-router';
import type { EmployeeApi } from './api';
import type { WorkerScheduleState } from './schedule-contracts';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { shortDate } from './format';
import { MyScheduleCard, UpcomingShiftsCard } from './schedule-shifts';
import { hasScheduledShifts } from './contractor-wording';
import { Card, Chip, EmpButton, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { useEmployeeData } from './useEmployeeData';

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

export function ScheduleHomeCard(): ReactElement | null {
  const { state: session } = useReadySession();
  const contractor = session.info.workerType === '1099';
  const leaveOpen = session.info.features.leaveRequests === true;
  // A contractor logs hours without a schedule: the card shows only when they have scheduled shifts.
  // Same key as the schedule screen's first page. Refreshed on every Home entry so shifts staff
  // add or remove show up, while the last copy stays on screen during the refresh.
  const load = useCallback(
    (client: EmployeeApi, linkId: string, signal: AbortSignal) => client.schedule(linkId, { page: 1, weekStart: undefined }, signal),
    [],
  );
  const { state: scheduleState, reload } = useEmployeeData<WorkerScheduleState>(
    contractor ? 'schedule:1:current' : null,
    load,
    { refreshOnEntry: true, keepCachedWhileRefreshing: true },
  );
  if (contractor && scheduleState.status === 'error') {
    // Don't hide the schedule silently when it fails to load: say so, with Try again.
    return (
      <Card title="Schedule & work choices" className="emp-home-schedule">
        <LoadProblem kind={scheduleState.kind} onRetry={reload} what="your schedule" />
        <p className="mt-3">
          <Link to="/schedule" className="emp-link" onClick={focusHeadingOnNextScreen}>Open schedule</Link>
        </p>
      </Card>
    );
  }
  if (contractor && !(scheduleState.status === 'ready' && hasScheduledShifts(scheduleState.data))) return null;
  return (
    <Card title="Schedule & work choices" className="emp-home-schedule">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-start gap-3">
          <CalendarClock aria-hidden="true" className="mt-0.5 size-6 shrink-0 text-[var(--action)]" />
          <div className="min-w-0">
            <p className="font-semibold">View your schedule, sites, and work categories</p>
            <p className="emp-muted text-sm">
              {leaveOpen ? 'Check your shifts, ask for time off, and review recorded work choices.' : 'Check your shifts and review recorded work choices.'}
            </p>
          </div>
        </div>
        <div className="flex flex-wrap gap-2">
          <Link to="/schedule" className="emp-btn emp-btn-primary" onClick={focusHeadingOnNextScreen}>
            Open schedule
          </Link>
          {leaveOpen && (
            <Link to="/leave" className="emp-btn emp-btn-secondary" onClick={focusHeadingOnNextScreen}>
              Time off
            </Link>
          )}
        </div>
      </div>
    </Card>
  );
}

export function ScheduleScreen(): ReactElement {
  const { state: session } = useReadySession();
  const enabled = session.info.features.phoneClock === true;
  const leaveOpen = session.info.features.leaveRequests === true;
  const [page, setPage] = useState(1);
  const [weekStart, setWeekStart] = useState<string | undefined>(undefined);

  const load = useCallback(
    (client: EmployeeApi, linkId: string, signal: AbortSignal) => client.schedule(linkId, { page, weekStart }, signal),
    [page, weekStart],
  );
  const { state: dataState, reload: retry } = useEmployeeData<WorkerScheduleState>(
    enabled ? `schedule:${page}:${weekStart ?? 'current'}` : null,
    load,
    { refreshOnEntry: true },
  );
  // Keep the last loaded week on screen while another week loads or fails,
  // scoped to the current employer link so switching links never flashes a prior employer.
  const [shown, setShown] = useState<{ linkId: string; data: WorkerScheduleState } | null>(null);
  if (dataState.status === 'ready' && (shown?.linkId !== session.link.id || shown.data !== dataState.data)) {
    setShown({ linkId: session.link.id, data: dataState.data });
  }
  const current = dataState.status === 'ready' ? dataState.data : (shown?.linkId === session.link.id ? shown.data : null);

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

  const pagination = current?.recordedChoicesPagination;

  return (
    <Page title="Schedule & work choices">
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <Link to="/" className="emp-btn emp-btn-quiet" onClick={focusHeadingOnNextScreen}>
          <ArrowLeft aria-hidden="true" className="size-4" />
          <span>Home</span>
        </Link>
        <div className="flex items-center gap-2">
          <Link to="/clock" className="emp-btn emp-btn-primary" onClick={focusHeadingOnNextScreen}>
            <Clock aria-hidden="true" className="size-4" />
            <span>Time clock</span>
          </Link>
          {leaveOpen && (
            <Link to="/leave" className="emp-btn emp-btn-secondary" onClick={focusHeadingOnNextScreen}>
              <CalendarOff aria-hidden="true" className="size-4" />
              <span>Time off</span>
            </Link>
          )}
          <EmpButton variant="quiet" onClick={retry}>
            <RefreshCw aria-hidden="true" className="size-4" />
            <span>Refresh</span>
          </EmpButton>
        </div>
      </div>

      {dataState.status === 'error' && !current ? (
        <div className="space-y-2">
          <LoadProblem kind={dataState.kind} onRetry={retry} what="your schedule" />
          {weekStart && <EmpButton variant="quiet" onClick={() => setWeekStart(undefined)}>Back to this week</EmpButton>}
        </div>
      ) : !current ? (
        <Card title="Loading schedule"><SkeletonRows rows={4} label="Loading your schedule" /></Card>
      ) : (
        <div className="space-y-4">
          <UpcomingShiftsCard shifts={current.upcomingShifts} />

          {current.mySchedule && (
            <MyScheduleCard
              week={current.mySchedule}
              onWeekChange={setWeekStart}
              loading={dataState.status === 'loading'}
              loadFailed={dataState.status === 'error'}
              onRetry={retry}
            />
          )}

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
            {current.canSelectWork && (
              <p className="emp-muted mt-3 text-xs">
                Select your site and work category when you clock in on the Time clock screen.
              </p>
            )}
          </Card>

          <Card title="Recorded work choices">
            {current.recordedChoices.length > 0 ? (
              <div className="space-y-3">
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
                        {item.siteStatus === 'archived' && <Chip tone="neutral">Site archived</Chip>}
                        {item.workCategoryStatus === 'archived' && <Chip tone="neutral">Category archived</Chip>}
                        {item.scheduleName && <span className="emp-muted">Schedule: {item.scheduleName}</span>}
                        {item.reviewGroupName && <span className="emp-muted">Review group: {item.reviewGroupName}</span>}
                      </div>
                      {item.note && <p className="emp-muted mt-1 text-xs">{item.note}</p>}
                    </li>
                  ))}
                </ul>

                {pagination && (pagination.totalPages > 1 || pagination.page > 1) && (
                  <div className="flex flex-wrap items-center justify-between gap-2 border-t border-[var(--border)] pt-3 text-xs">
                    <span className="emp-muted">
                      Page {pagination.page} of {pagination.totalPages} ({pagination.totalCount} total)
                    </span>
                    <div className="flex items-center gap-2">
                      <EmpButton
                        variant="quiet"
                        disabled={!pagination.prevPage}
                        onClick={() => {
                          if (pagination.prevPage) setPage(pagination.prevPage);
                        }}
                      >
                        Previous
                      </EmpButton>
                      <EmpButton
                        variant="quiet"
                        disabled={!pagination.nextPage}
                        onClick={() => {
                          if (pagination.nextPage) setPage(pagination.nextPage);
                        }}
                      >
                        Next
                      </EmpButton>
                    </div>
                  </div>
                )}
              </div>
            ) : (
              <Placeholder icon={History} title="No recorded choices yet">
                <p>Choices recorded when you clock in will stay readable here even if an option is later archived.</p>
              </Placeholder>
            )}
          </Card>
        </div>
      )}
    </Page>
  );
}
