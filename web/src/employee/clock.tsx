import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { ArrowLeft, CheckCircle2, Clock, History, LogIn, LogOut, RefreshCw } from 'lucide-react';
import { Link } from 'react-router';
import { EmployeeApiError } from './api';
import type { ClockPunch, ClockPunchType, ClockShift, PhoneClockActionResult, PhoneClockState } from './contracts';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { shortDate } from './format';
import { Card, Chip, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData } from './useEmployeeData';

interface PendingClockAttempt {
  action: ClockPunchType;
  actionKey: string;
  shiftId?: string | null;
  siteId?: string | null;
  workCategoryId?: string | null;
  assignmentVersion?: number | null;
}

function pendingStorageKey(linkId: string): string {
  return `emp-clock-pending:${linkId}`;
}

function readPendingAttempt(linkId: string): PendingClockAttempt | null {
  try {
    const raw = sessionStorage.getItem(pendingStorageKey(linkId));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<PendingClockAttempt>;
    if ((parsed.action === 'clock_in' || parsed.action === 'clock_out') && typeof parsed.actionKey === 'string' && parsed.actionKey.trim() !== '') {
      return {
        action: parsed.action,
        actionKey: parsed.actionKey,
        shiftId: parsed.shiftId ?? null,
        siteId: typeof parsed.siteId === 'string' && parsed.siteId.trim() !== '' ? parsed.siteId : null,
        workCategoryId: typeof parsed.workCategoryId === 'string' && parsed.workCategoryId.trim() !== '' ? parsed.workCategoryId : null,
        assignmentVersion: typeof parsed.assignmentVersion === 'number' && Number.isInteger(parsed.assignmentVersion) ? parsed.assignmentVersion : null,
      };
    }
    return null;
  } catch {
    return null;
  }
}

function writePendingAttempt(linkId: string, attempt: PendingClockAttempt | null): void {
  try {
    if (attempt) sessionStorage.setItem(pendingStorageKey(linkId), JSON.stringify(attempt));
    else sessionStorage.removeItem(pendingStorageKey(linkId));
  } catch {
    // Ignore storage quota or privacy-mode errors; in-memory state still tracks the retry key.
  }
}

function createActionKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `ck_${crypto.randomUUID()}`;
  }
  return `ck_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

function timezoneLabel(timezone: string): string {
  return timezone === 'Pacific/Guam' ? 'ChST' : timezone;
}

function formatClockTime(iso: string, timezone = 'Pacific/Guam'): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  try {
    const time = new Intl.DateTimeFormat('en-US', {
      timeZone: timezone,
      hour: 'numeric',
      minute: '2-digit',
    }).format(date);
    return `${time} ${timezoneLabel(timezone)}`;
  } catch {
    return iso;
  }
}

function formatClockDateTime(iso: string, timezone = 'Pacific/Guam'): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  try {
    const formatted = new Intl.DateTimeFormat('en-US', {
      timeZone: timezone,
      month: 'short',
      day: 'numeric',
      year: 'numeric',
      hour: 'numeric',
      minute: '2-digit',
    }).format(date);
    return `${formatted} ${timezoneLabel(timezone)}`;
  } catch {
    return iso;
  }
}

function formatDuration(seconds: number | null): string | null {
  if (seconds === null || seconds < 0) return null;
  if (seconds < 60) return '< 1m';
  const totalMinutes = Math.floor(seconds / 60);
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (hours === 0) return `${minutes}m`;
  if (minutes === 0) return `${hours}h`;
  return `${hours}h ${minutes}m`;
}

function shiftDateLabel(shift: ClockShift): string {
  if (shift.crossesMidnight && shift.clockOutWorkDate) {
    return `${shortDate(shift.clockInWorkDate)} – ${shortDate(shift.clockOutWorkDate)}`;
  }
  return shortDate(shift.clockInWorkDate);
}

function statusChip(status: PhoneClockState['status']): { label: string; tone: 'good' | 'warn' | 'neutral' } {
  switch (status) {
    case 'working': return { label: 'Clocked in', tone: 'good' };
    case 'on_break': return { label: 'On break', tone: 'warn' };
    default: return { label: 'Clocked out', tone: 'neutral' };
  }
}

function isRetryableClockError(error: unknown): boolean {
  if (!(error instanceof EmployeeApiError)) return true;
  return error.kind === 'offline' || error.kind === 'network' || error.kind === 'server' || error.kind === 'rate_limited';
}

function conflictMessage(error: EmployeeApiError): string {
  switch (error.kind) {
    case 'already_clocked_in':
      return 'You are already clocked in. Your active shift is shown below.';
    case 'not_clocked_in':
      return 'You are not currently clocked in.';
    case 'shift_on_break':
      return 'Your shift is currently on break. End your break before clocking out.';
    case 'shift_mismatch':
      return 'Your active shift changed. We refreshed your current status below.';
    case 'overlapping_shift':
      return 'This punch overlaps a shift that is already recorded.';
    case 'clock_action_key_reused':
      return 'That punch request was already used for another action. Please try again.';
    case 'assignment_changed':
      return 'Your assigned schedule or work choices changed. We refreshed your current choices below.';
    case 'site_not_assigned':
      return 'That site is no longer assigned to you for new work. Select from your refreshed choices.';
    case 'site_archived':
      return 'That site has been archived and cannot be selected for new work.';
    case 'work_category_not_assigned':
      return 'That work category is no longer assigned to you for new work. Select from your refreshed choices.';
    case 'work_category_archived':
      return 'That work category has been archived and cannot be selected for new work.';
    case 'no_active_assignment':
      return 'You do not have an active work choice assignment. You can still clock in without selecting a site or category.';
    case 'incomplete_work_choice':
      return 'Select both a site and a work category, or leave both blank to clock in.';
    case 'resource_not_found':
      return 'Time clock is not turned on for this employer.';
    default:
      return 'We could not save that punch. Refresh your clock status and try again.';
  }
}

function applyActionResult(previous: PhoneClockState, result: PhoneClockActionResult): PhoneClockState {
  const withoutCurrent = previous.recentShifts.filter((item) => item.id !== result.shift.id);
  const nextShifts = [result.shift, ...withoutCurrent].slice(0, 20);
  const nextStatus: PhoneClockState['status'] = result.shift.status === 'completed'
    ? 'clocked_out'
    : result.shift.status;
  return {
    ...previous,
    status: nextStatus,
    serverNow: result.punch.occurredAt,
    localDate: result.punch.workDate,
    activeShift: result.shift.status === 'completed' ? null : result.shift,
    recentShifts: nextShifts,
  };
}

function confirmationText(result: PhoneClockActionResult): string {
  const when = formatClockDateTime(result.punch.occurredAt, result.timezone);
  const duration = result.action === 'clock_out' ? formatDuration(result.shift.workedSeconds) : null;
  if (result.action === 'clock_in') {
    return result.replayed
      ? `Clock-in already saved at ${when}. No duplicate punch was created.`
      : `Clocked in — saved at ${when}.`;
  }
  const overnight = result.shift.crossesMidnight ? ' (overnight shift)' : '';
  const durPart = duration ? ` · ${duration}` : '';
  return result.replayed
    ? `Clock-out already saved at ${when}${durPart}${overnight}. No duplicate punch was created.`
    : `Clocked out — saved at ${when}${durPart}${overnight}.`;
}

function pendingRecoveryMessage(attempt: PendingClockAttempt): string {
  const label = attempt.action === 'clock_in' ? 'clock-in' : 'clock-out';
  return `Your previous ${label} wasn't confirmed before this page reloaded. Tap Retry to safely confirm without creating a duplicate punch.`;
}

function usePhoneClock(refreshOnEntry = false) {
  const { api, state: session, reportError, isViewOnly } = useReadySession();
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock);

  const { state, reload, update } = useEmployeeData<PhoneClockState>(
    enabled ? 'phone-clock' : null,
    (client, id, signal) => client.clockStatus(id, signal),
    { refreshOnEntry },
  );

  const [pending, setPending] = useState<PendingClockAttempt | null>(() => (enabled ? readPendingAttempt(linkId) : null));
  const [submitting, setSubmitting] = useState(false);
  const [savedNotice, setSavedNotice] = useState<string | null>(null);
  const [errorNotice, setErrorNotice] = useState<string | null>(null);
  const activeLinkRef = useRef(linkId);
  const submissionRef = useRef<{ actionKey: string } | null>(null);
  activeLinkRef.current = linkId;

  useEffect(() => {
    setPending(enabled ? readPendingAttempt(linkId) : null);
    setSubmitting(false);
    setSavedNotice(null);
    setErrorNotice(null);
    return () => { submissionRef.current = null; };
  }, [linkId, enabled]);

  const submitAttempt = useCallback(async (attempt: PendingClockAttempt) => {
    const submission = { actionKey: attempt.actionKey };
    submissionRef.current = submission;
    const isCurrent = () => activeLinkRef.current === linkId && submissionRef.current === submission;
    const completionIsCurrent = () => {
      const stored = readPendingAttempt(linkId);
      return isCurrent() && (!stored || stored.actionKey === submission.actionKey);
    };
    const clearPending = () => {
      if (readPendingAttempt(linkId)?.actionKey === submission.actionKey) writePendingAttempt(linkId, null);
      setPending((current) => current?.actionKey === submission.actionKey ? null : current);
    };

    setSubmitting(true);
    setErrorNotice(null);
    setSavedNotice(null);
    setPending(attempt);
    writePendingAttempt(linkId, attempt);

    try {
      const result = attempt.action === 'clock_in'
        ? await api.clockIn(
          linkId,
          attempt.actionKey,
          attempt.siteId || attempt.workCategoryId || attempt.assignmentVersion !== null && attempt.assignmentVersion !== undefined
            ? {
              siteId: attempt.siteId ?? null,
              workCategoryId: attempt.workCategoryId ?? null,
              assignmentVersion: attempt.assignmentVersion ?? null,
            }
            : undefined,
        )
        : await api.clockOut(linkId, attempt.actionKey, attempt.shiftId);

      if (!completionIsCurrent()) return;
      clearPending();
      setSavedNotice(confirmationText(result));
      if (result.replayed) {
        // A replayed outcome preserves the original saved response, which may
        // predate a later clock-out or newer shift; reconcile from fresh status.
        try {
          const fresh = await api.clockStatus(linkId);
          if (completionIsCurrent()) update(fresh);
        } catch (refreshError: unknown) {
          if (!completionIsCurrent()) return;
          if (isSessionError(refreshError)) {
            reportError(refreshError);
            return;
          }
          reload();
        }
      } else if (state.status === 'ready') {
        update(applyActionResult(state.data, result));
      } else {
        reload();
      }
    } catch (error: unknown) {
      if (!completionIsCurrent()) return;
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      if (isRetryableClockError(error)) {
        setErrorNotice(
          error instanceof EmployeeApiError && error.kind === 'offline'
            ? "You're offline. We couldn't confirm whether your punch saved. Tap Retry once connected to confirm without creating a duplicate punch."
            : "We couldn't confirm whether your punch saved. Tap Retry to safely confirm without creating a duplicate punch.",
        );
        return;
      }
      clearPending();
      setErrorNotice(error instanceof EmployeeApiError ? conflictMessage(error) : 'We could not save that punch. Try again.');
      reload();
    } finally {
      if (isCurrent()) setSubmitting(false);
    }
  }, [api, linkId, reload, reportError, state, update]);

  const clockIn = useCallback((choice?: { siteId: string; workCategoryId: string; assignmentVersion: number | null }) => {
    const nextSiteId = choice?.siteId ?? null;
    const nextCategoryId = choice?.workCategoryId ?? null;
    const nextVersion = choice ? (choice.assignmentVersion ?? null) : null;
    const matchesPending = pending?.action === 'clock_in'
      && (pending.siteId ?? null) === nextSiteId
      && (pending.workCategoryId ?? null) === nextCategoryId
      && (pending.assignmentVersion ?? null) === nextVersion;
    const attempt: PendingClockAttempt = matchesPending
      ? pending
      : {
        action: 'clock_in',
        actionKey: createActionKey(),
        siteId: nextSiteId,
        workCategoryId: nextCategoryId,
        assignmentVersion: nextVersion,
      };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const clockOut = useCallback((shiftId?: string | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'clock_out' && (pending.shiftId ?? null) === (shiftId ?? null)
      ? pending
      : { action: 'clock_out', actionKey: createActionKey(), shiftId: shiftId ?? null };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const retryPending = useCallback(() => {
    if (!pending) return;
    void submitAttempt(pending);
  }, [pending, submitAttempt]);

  return {
    enabled,
    isViewOnly,
    state,
    reload,
    pending,
    submitting,
    savedNotice,
    errorNotice,
    clockIn,
    clockOut,
    retryPending,
  };
}

function ClockActionControls({
  clock,
  showHistoryLink,
}: {
  clock: ReturnType<typeof usePhoneClock>;
  showHistoryLink: boolean;
}): ReactElement {
  const { state, reload, isViewOnly, pending, submitting, savedNotice, errorNotice, clockIn, clockOut, retryPending } = clock;
  const [selectedSiteId, setSelectedSiteId] = useState('');
  const [selectedWorkCategoryId, setSelectedWorkCategoryId] = useState('');

  const readyWorkChoices = state.status === 'ready' ? state.data.workChoices : undefined;
  const hasChoices = Boolean(readyWorkChoices?.allowedSites.length && readyWorkChoices.allowedWorkCategories.length);
  useEffect(() => {
    if (state.status !== 'ready') return;
    if (!hasChoices || !readyWorkChoices) {
      setSelectedSiteId('');
      setSelectedWorkCategoryId('');
      return;
    }
    if (selectedSiteId && !readyWorkChoices.allowedSites.some((site) => site.id === selectedSiteId)) {
      setSelectedSiteId('');
    }
    if (selectedWorkCategoryId && !readyWorkChoices.allowedWorkCategories.some((cat) => cat.id === selectedWorkCategoryId)) {
      setSelectedWorkCategoryId('');
    }
  }, [state.status, hasChoices, readyWorkChoices, selectedSiteId, selectedWorkCategoryId]);

  if (state.status === 'loading') return <SkeletonRows rows={2} label="Loading your time clock" />;
  if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="your time clock" />;

  const data = state.data;
  const chip = statusChip(data.status);
  const active = data.activeShift;
  const canSubmit = data.canClock && !isViewOnly;
  const allowedSites = data.workChoices?.allowedSites ?? [];
  const allowedCategories = data.workChoices?.allowedWorkCategories ?? [];
  const partialChoice = hasChoices && ((selectedSiteId !== '') !== (selectedWorkCategoryId !== ''));

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Chip tone={chip.tone} data-testid="clock-status-chip">{chip.label}</Chip>
        <span className="emp-hint">{timezoneLabel(data.timezone)}</span>
      </div>

      {active ? (
        <div className="space-y-1">
          <p className="font-semibold text-neutral-900">
            Started {formatClockDateTime(active.clockedInAt, active.timezone)}
          </p>
          <p className="emp-hint">
            Shift date: {shortDate(active.clockInWorkDate)}
            {data.localDate > active.clockInWorkDate ? ' · Continues past midnight' : ''}
          </p>
          {active.workChoice && (
            <p className="text-sm text-neutral-700">
              {active.workChoice.siteName} · {active.workChoice.workCategoryName}
            </p>
          )}
        </div>
      ) : (
        <p className="text-neutral-700">
          {canSubmit ? 'Ready to start your shift.' : 'No active shift right now.'}
        </p>
      )}

      {savedNotice && (
        <FormMessage tone="good">
          <span className="inline-flex items-start gap-2">
            <CheckCircle2 aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
            <span>{savedNotice}</span>
          </span>
        </FormMessage>
      )}

      {submitting && !savedNotice && <FormMessage tone="info">Saving your punch…</FormMessage>}

      {!submitting && (errorNotice || (pending && canSubmit)) && (
        <FormMessage tone={errorNotice ? 'bad' : 'info'}>
          <div className="space-y-2">
            <p>{errorNotice ?? pendingRecoveryMessage(pending!)}</p>
            {pending && canSubmit && (
              <EmpButton
                variant="secondary"
                className="emp-btn-small"
                onClick={retryPending}
              >
                <RefreshCw aria-hidden="true" className="size-4" />
                {`Retry ${pending.action === 'clock_in' ? 'clock in' : 'clock out'}`}
              </EmpButton>
            )}
          </div>
        </FormMessage>
      )}

      {canSubmit && data.status === 'clocked_out' && hasChoices && (
        <div className="space-y-2">
          <label className="block text-sm">
            <span className="emp-label-quiet mb-1 block">Site (optional)</span>
            <select
              aria-label="Site"
              className="emp-input w-full"
              disabled={submitting}
              value={selectedSiteId}
              onChange={(event) => setSelectedSiteId(event.target.value)}
            >
              <option value="">No site selected</option>
              {allowedSites.map((site) => (
                <option key={site.id} value={site.id}>
                  {site.name}{site.isPrimary ? ' (Primary)' : ''}
                </option>
              ))}
            </select>
          </label>
          <label className="block text-sm">
            <span className="emp-label-quiet mb-1 block">Work category (optional)</span>
            <select
              aria-label="Work category"
              className="emp-input w-full"
              disabled={submitting}
              value={selectedWorkCategoryId}
              onChange={(event) => setSelectedWorkCategoryId(event.target.value)}
            >
              <option value="">No work category selected</option>
              {allowedCategories.map((category) => (
                <option key={category.id} value={category.id}>
                  {category.name}
                </option>
              ))}
            </select>
          </label>
          {partialChoice && (
            <p className="emp-hint">Choose both a site and a work category, or leave both blank.</p>
          )}
        </div>
      )}

      {canSubmit && (
        <div className="flex flex-wrap gap-2">
          {data.status === 'clocked_out' && (
            <EmpButton
              block
              disabled={submitting || partialChoice}
              onClick={() => {
                if (hasChoices && selectedSiteId && selectedWorkCategoryId) {
                  clockIn({
                    siteId: selectedSiteId,
                    workCategoryId: selectedWorkCategoryId,
                    assignmentVersion: data.workChoices?.assignmentVersion ?? null,
                  });
                } else {
                  clockIn();
                }
              }}
            >
              <LogIn aria-hidden="true" className="size-5" />
              Clock in
            </EmpButton>
          )}
          {data.status === 'working' && active && (
            <EmpButton variant="secondary" block disabled={submitting} onClick={() => clockOut(active.id)}>
              <LogOut aria-hidden="true" className="size-5" />
              Clock out
            </EmpButton>
          )}
        </div>
      )}

      {showHistoryLink && (
        <Link to="/clock" className="emp-link" onClick={focusHeadingOnNextScreen}>
          View time history
        </Link>
      )}
    </div>
  );
}

/** Compact clock card shown on the Home screen only when timekeeping.phone_clock is on. */
export function ClockHomeCard(): ReactElement | null {
  const clock = usePhoneClock();
  if (!clock.enabled) return null;

  return (
    <Card title="Time clock">
      <ClockActionControls clock={clock} showHistoryLink />
    </Card>
  );
}

function PunchEvidenceList({ punches }: { punches: ClockPunch[] }): ReactElement | null {
  if (punches.length === 0) return null;
  return (
    <ul className="mt-2 space-y-1 text-sm text-neutral-600" aria-label="Saved punches">
      {punches.map((punch) => (
        <li key={punch.id} className="flex flex-wrap items-center justify-between gap-2">
          <span>{punch.punchType === 'clock_in' ? 'Clock in' : 'Clock out'}</span>
          <span>{formatClockDateTime(punch.occurredAt, punch.timezone)}</span>
        </li>
      ))}
    </ul>
  );
}

function ShiftHistoryRow({ shift }: { shift: ClockShift }): ReactElement {
  const duration = formatDuration(shift.workedSeconds);
  return (
    <li className="rounded-xl border border-neutral-200 bg-white p-3.5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="font-semibold text-neutral-900">{shiftDateLabel(shift)}</span>
        <div className="flex flex-wrap items-center gap-1.5">
          {shift.crossesMidnight && <Chip tone="brand">Overnight</Chip>}
          {shift.status === 'completed'
            ? <Chip tone="good">Saved</Chip>
            : shift.status === 'on_break'
              ? <Chip tone="warn">On break</Chip>
              : <Chip tone="good">Active</Chip>}
        </div>
      </div>
      <p className="mt-1 text-sm text-neutral-700">
        {formatClockTime(shift.clockedInAt, shift.timezone)}
        {' – '}
        {shift.clockedOutAt ? formatClockTime(shift.clockedOutAt, shift.timezone) : 'In progress'}
        {duration ? ` · ${duration}` : ''}
      </p>
      {shift.workChoice && (
        <p className="mt-1 text-xs text-neutral-600">
          {shift.workChoice.siteName} · {shift.workChoice.workCategoryName}
        </p>
      )}
      <PunchEvidenceList punches={shift.punches} />
    </li>
  );
}

/** Dedicated /clock screen with current shift status, clock actions, and saved shift/punch history. */
export function ClockScreen(): ReactElement {
  const clock = usePhoneClock(true);

  const back = (
    <Link to="/" className="emp-back" onClick={focusHeadingOnNextScreen}>
      <ArrowLeft aria-hidden="true" className="size-5" />
      Back to Home
    </Link>
  );

  if (!clock.enabled) {
    return (
      <Page title="Time clock" before={back}>
        <Card>
          <Placeholder icon={Clock} title="Time clock is not available">
            <p>Time clock is not turned on for this employer.</p>
          </Placeholder>
        </Card>
      </Page>
    );
  }

  return (
    <Page title="Time clock" before={back}>
      <Card title="Current status">
        <ClockActionControls clock={clock} showHistoryLink={false} />
      </Card>

      <Card title="Recent shifts">
        {clock.state.status === 'loading' ? (
          <SkeletonRows rows={3} label="Loading your recent shifts" />
        ) : clock.state.status === 'error' ? (
          <LoadProblem kind={clock.state.kind} onRetry={clock.reload} what="your recent shifts" />
        ) : clock.state.data.recentShifts.length === 0 ? (
          <Placeholder icon={History} title="No shifts recorded yet">
            <p>Your saved clock-ins and clock-outs will show here.</p>
          </Placeholder>
        ) : (
          <ul className="space-y-3" aria-label="Recent shifts">
            {clock.state.data.recentShifts.map((shift) => (
              <ShiftHistoryRow key={shift.id} shift={shift} />
            ))}
          </ul>
        )}
      </Card>
    </Page>
  );
}
