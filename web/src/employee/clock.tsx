import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import {
  ArrowLeft,
  CheckCircle2,
  Clock,
  Coffee,
  FileCheck2,
  History,
  LogIn,
  LogOut,
  Plus,
  RefreshCw,
  ShieldAlert,
  Trash2,
  Utensils,
  Wrench,
} from 'lucide-react';
import { Link } from 'react-router';
import { EmployeeApiError } from './api';
import type {
  ClockBreak,
  ClockBreakType,
  ClockExceptionType,
  ClockPunch,
  ClockRecoveryEvent,
  ClockRecoveryKind,
  ClockRecoverySource,
  ClockShift,
  ClockShiftException,
  PhoneClockActionResult,
  PhoneClockState,
} from './contracts';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { shortDate } from './format';
import { Card, Chip, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData } from './useEmployeeData';

interface PendingClockAttempt {
  action: 'clock_in' | 'clock_out' | 'break_start' | 'break_end';
  actionKey: string;
  shiftId?: string | null;
  breakId?: string | null;
  breakType?: ClockBreakType;
  fullyRelieved?: boolean | null;
}

function pendingStorageKey(linkId: string): string {
  return `emp-clock-pending:${linkId}`;
}

function readPendingAttempt(linkId: string): PendingClockAttempt | null {
  try {
    const raw = sessionStorage.getItem(pendingStorageKey(linkId));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<PendingClockAttempt>;
    const validAction = parsed.action === 'clock_in'
      || parsed.action === 'clock_out'
      || parsed.action === 'break_start'
      || parsed.action === 'break_end';
    if (validAction && typeof parsed.actionKey === 'string' && parsed.actionKey.trim() !== '') {
      return {
        action: parsed.action!,
        actionKey: parsed.actionKey,
        shiftId: parsed.shiftId ?? null,
        breakId: parsed.breakId ?? null,
        breakType: parsed.breakType,
        ...(typeof parsed.fullyRelieved === 'boolean' ? { fullyRelieved: parsed.fullyRelieved } : {}),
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

function breakTypeLabel(breakType: ClockBreakType): string {
  switch (breakType) {
    case 'paid_rest': return 'Paid rest';
    case 'unpaid_meal': return 'Unpaid meal';
    case 'on_duty_meal': return 'On-duty meal';
  }
}

function recoverySourceLabel(source: ClockRecoverySource): string {
  switch (source) {
    case 'outage': return 'System outage';
    case 'missed_punch': return 'Missed punch';
    case 'device_offline': return 'Device offline';
  }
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
    case 'already_on_break':
      return 'You are already on a break. End your current break first.';
    case 'not_on_break':
      return 'You are not currently on a break.';
    case 'break_mismatch':
      return 'Your active break changed. We refreshed your current status below.';
    case 'overlapping_break':
      return 'That break overlaps another break on this shift.';
    case 'active_break_end_required':
      return 'Enter the actual time your active break ended before recovering clock-out.';
    case 'no_active_break':
      return 'No active break is open on this shift. Remove the break end time and try again.';
    case 'inconsistent_active_break':
      return 'Your active break state needs a refresh before recovering clock-out.';
    case 'invalid_break_time':
      return 'Check the break start and end times (breaks must fall within the shift and cannot end before they start).';
    case 'invalid_break_relief':
      return 'Check the meal relief selection (an on-duty or interrupted meal stays paid).';
    case 'invalid_recovery_parameters':
      return 'Check the recovery fields and try again.';
    case 'shift_mismatch':
      return 'Your active shift changed. We refreshed your current status below.';
    case 'shift_already_completed':
      return 'That shift is already clocked out.';
    case 'shift_not_found':
      return 'That shift could not be found.';
    case 'overlapping_shift':
      return 'This time entry overlaps a shift that is already recorded.';
    case 'exception_already_recorded':
      return 'That exception is already recorded for this shift.';
    case 'meal_waiver_ineligible_duration':
      return 'A mutual meal waiver is only eligible for a workday of 6 hours or less.';
    case 'split_shift_required':
      return 'A split-shift emergency exception requires another shift within the same 24-hour span.';
    case 'mutual_consent_required':
      return 'A meal waiver requires explicit mutual consent from both the worker and the employer.';
    case 'extraordinary_emergency_required':
      return 'A 14-hour split-shift exception requires a documented extraordinary emergency.';
    case 'future_recovery_time':
      return 'Recovered clock-out time cannot be in the future.';
    case 'invalid_recovery_interval':
      return 'Check the recovered start and end times (clock-out must be on or after clock-in and within 24 hours).';
    case 'clock_action_key_reused':
      return 'That request key was already used for another clock action. Please try again.';
    case 'resource_not_found':
      return 'Time clock is not turned on for this employer.';
    default:
      return 'We could not save that clock action. Refresh your clock status and try again.';
  }
}

function isLiveClockAction(action: PhoneClockActionResult['action']): boolean {
  return action === 'clock_in'
    || action === 'clock_out'
    || action === 'break_start'
    || action === 'break_end';
}

function applyActionResult(previous: PhoneClockState, result: PhoneClockActionResult): PhoneClockState {
  const withoutCurrent = previous.recentShifts.filter((item) => item.id !== result.shift.id);
  const nextShifts = [result.shift, ...withoutCurrent]
    .sort((a, b) => Date.parse(b.clockedInAt) - Date.parse(a.clockedInAt))
    .slice(0, 20);

  let nextActive: ClockShift | null;
  if (isLiveClockAction(result.action)) {
    const activeFromList = nextShifts.find((item) => item.status === 'working' || item.status === 'on_break') ?? null;
    nextActive = result.shift.status === 'completed'
      ? (previous.activeShift?.id === result.shift.id ? null : (previous.activeShift ?? activeFromList))
      : result.shift;
  } else if (result.action === 'manual_recovery') {
    // Closing the active shift via missed_clock_out clears activeShift;
    // an outage_shift recovery for a historical period must never replace a live active shift.
    nextActive = result.shift.status === 'completed' && previous.activeShift?.id === result.shift.id
      ? null
      : previous.activeShift;
  } else {
    // record_exception: only update activeShift in place when targeting the same active shift
    // without downgrading a newer live status (e.g. on_break vs working).
    if (previous.activeShift?.id === result.shift.id && previous.activeShift.status === result.shift.status) {
      nextActive = result.shift;
    } else {
      nextActive = previous.activeShift;
    }
  }

  const nextStatus: PhoneClockState['status'] = nextActive && nextActive.status !== 'completed'
    ? nextActive.status
    : 'clocked_out';

  // Only advance serverNow / localDate from live server-time actions, never regressing
  // to historical shift, exception, or manual-recovery work dates.
  let nextServerNow = previous.serverNow;
  let nextLocalDate = previous.localDate;
  if (isLiveClockAction(result.action)) {
    const candidateTimestamp = result.punch?.occurredAt
      ?? result.breakEntry?.endedAt
      ?? result.breakEntry?.startedAt
      ?? null;
    const candidateDate = result.punch?.workDate
      ?? result.breakEntry?.endWorkDate
      ?? result.breakEntry?.startWorkDate
      ?? null;
    const prevMs = Date.parse(previous.serverNow);
    const candMs = candidateTimestamp ? Date.parse(candidateTimestamp) : Number.NaN;
    if (candidateTimestamp && !Number.isNaN(candMs) && (Number.isNaN(prevMs) || candMs >= prevMs)) {
      nextServerNow = candidateTimestamp;
    }
    if (candidateDate && candidateDate >= previous.localDate) {
      nextLocalDate = candidateDate;
    }
  }

  return {
    ...previous,
    status: nextStatus,
    serverNow: nextServerNow,
    localDate: nextLocalDate,
    activeShift: nextActive,
    recentShifts: nextShifts,
  };
}

function confirmationText(result: PhoneClockActionResult): string {
  if (result.action === 'clock_in' && result.punch) {
    const when = formatClockDateTime(result.punch.occurredAt, result.timezone);
    return result.replayed
      ? `Clock-in already saved at ${when}. No duplicate punch was created.`
      : `Clocked in — saved at ${when}.`;
  }
  if (result.action === 'clock_out' && result.punch) {
    const when = formatClockDateTime(result.punch.occurredAt, result.timezone);
    const duration = formatDuration(result.shift.workedSeconds);
    const overnight = result.shift.crossesMidnight ? ' (overnight shift)' : '';
    const durPart = duration ? ` · ${duration}` : '';
    return result.replayed
      ? `Clock-out already saved at ${when}${durPart}${overnight}. No duplicate punch was created.`
      : `Clocked out — saved at ${when}${durPart}${overnight}.`;
  }
  if (result.action === 'break_start' && result.breakEntry) {
    const label = breakTypeLabel(result.breakEntry.breakType);
    const when = formatClockDateTime(result.breakEntry.startedAt, result.timezone);
    return result.replayed
      ? `${label} start already saved at ${when}. No duplicate break was created.`
      : `${label} started at ${when}.`;
  }
  if (result.action === 'break_end' && result.breakEntry) {
    const label = breakTypeLabel(result.breakEntry.breakType);
    const dur = formatDuration(result.breakEntry.durationSeconds);
    const durPart = dur ? ` (${dur})` : '';
    const paidNote = result.breakEntry.paid ? ' · counted as paid work time' : ' · qualifying unpaid meal deducted';
    return result.replayed
      ? `${label} end already saved${durPart}. No duplicate break was created.`
      : `${label} ended${durPart}${paidNote}.`;
  }
  if (result.action === 'record_exception' && result.exception) {
    const label = result.exception.exceptionType === 'meal_waiver'
      ? 'Mutual meal waiver'
      : 'Extraordinary-emergency split-shift exception';
    return result.replayed
      ? `${label} already recorded.`
      : `${label} recorded with evidence.`;
  }
  if (result.action === 'manual_recovery' && result.recovery) {
    return result.replayed
      ? 'Manual recovery already saved. No duplicate shift was created.'
      : `Manual recovery saved (${recoverySourceLabel(result.recovery.recoverySource)}).`;
  }
  return 'Clock action saved.';
}

function pendingActionLabel(attempt: PendingClockAttempt): string {
  switch (attempt.action) {
    case 'clock_in': return 'clock in';
    case 'clock_out': return 'clock out';
    case 'break_start': return attempt.breakType ? breakTypeLabel(attempt.breakType).toLowerCase() : 'break start';
    case 'break_end': return 'break end';
  }
}

function pendingRecoveryMessage(attempt: PendingClockAttempt): string {
  const label = attempt.action === 'clock_in'
    ? 'clock-in'
    : attempt.action === 'clock_out'
      ? 'clock-out'
      : pendingActionLabel(attempt);
  return `Your previous ${label} wasn't confirmed before this page reloaded. Tap Retry to safely confirm without creating a duplicate punch.`;
}

/** Convert a local Guam date (YYYY-MM-DD) and time (HH:MM) to a Pacific/Guam ISO-8601 instant (+10:00). */
function guamLocalToIso(dateStr: string, timeStr: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(dateStr) || !/^\d{2}:\d{2}$/.test(timeStr)) return null;
  return `${dateStr}T${timeStr}:00+10:00`;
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
  const latestStateRef = useRef<PhoneClockState | null>(null);
  const liveMutationSeqRef = useRef(0);
  activeLinkRef.current = linkId;
  latestStateRef.current = state.status === 'ready' ? state.data : null;

  useEffect(() => {
    setPending(enabled ? readPendingAttempt(linkId) : null);
    setSubmitting(false);
    setSavedNotice(null);
    setErrorNotice(null);
    liveMutationSeqRef.current += 1;
    return () => { submissionRef.current = null; };
  }, [linkId, enabled]);

  const applyOrRefresh = useCallback(async (
    result: PhoneClockActionResult,
    isStillCurrent: () => boolean,
    forceRefresh = false,
  ) => {
    setSavedNotice(confirmationText(result));
    const currentSnapshot = latestStateRef.current;
    if (result.replayed || forceRefresh || !currentSnapshot) {
      const refreshSeq = liveMutationSeqRef.current;
      try {
        const fresh = await api.clockStatus(linkId);
        if (isStillCurrent() && liveMutationSeqRef.current === refreshSeq) update(fresh);
      } catch (refreshError: unknown) {
        if (!isStillCurrent()) return;
        if (isSessionError(refreshError)) {
          reportError(refreshError);
          return;
        }
        reload();
      }
    } else {
      update(applyActionResult(currentSnapshot, result));
    }
  }, [api, linkId, reload, reportError, update]);

  const submitAttempt = useCallback(async (attempt: PendingClockAttempt) => {
    const submission = { actionKey: attempt.actionKey };
    submissionRef.current = submission;
    liveMutationSeqRef.current += 1;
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
      let result: PhoneClockActionResult;
      if (attempt.action === 'clock_in') {
        result = await api.clockIn(linkId, attempt.actionKey);
      } else if (attempt.action === 'clock_out') {
        result = await api.clockOut(linkId, attempt.actionKey, attempt.shiftId);
      } else if (attempt.action === 'break_start') {
        result = await api.startBreak(linkId, attempt.actionKey, {
          breakType: attempt.breakType ?? 'paid_rest',
          shiftId: attempt.shiftId,
        });
      } else {
        result = await api.endBreak(linkId, attempt.actionKey, {
          shiftId: attempt.shiftId,
          breakId: attempt.breakId,
          ...(typeof attempt.fullyRelieved === 'boolean' ? { fullyRelieved: attempt.fullyRelieved } : {}),
        });
      }

      if (!completionIsCurrent()) return;
      clearPending();
      liveMutationSeqRef.current += 1;
      await applyOrRefresh(result, completionIsCurrent);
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
  }, [api, applyOrRefresh, linkId, reload, reportError]);

  const clockIn = useCallback(() => {
    const attempt: PendingClockAttempt = pending?.action === 'clock_in'
      ? pending
      : { action: 'clock_in', actionKey: createActionKey() };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const clockOut = useCallback((shiftId?: string | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'clock_out' && (pending.shiftId ?? null) === (shiftId ?? null)
      ? pending
      : { action: 'clock_out', actionKey: createActionKey(), shiftId: shiftId ?? null };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const startBreak = useCallback((breakType: ClockBreakType, shiftId?: string | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'break_start'
      && pending.breakType === breakType
      && (pending.shiftId ?? null) === (shiftId ?? null)
      ? pending
      : { action: 'break_start', actionKey: createActionKey(), breakType, shiftId: shiftId ?? null };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const endBreak = useCallback((shiftId?: string | null, breakId?: string | null, fullyRelieved?: boolean | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'break_end'
      && (pending.shiftId ?? null) === (shiftId ?? null)
      && (pending.breakId ?? null) === (breakId ?? null)
      && (pending.fullyRelieved ?? null) === (fullyRelieved ?? null)
      ? pending
      : {
        action: 'break_end',
        actionKey: createActionKey(),
        shiftId: shiftId ?? null,
        breakId: breakId ?? null,
        ...(typeof fullyRelieved === 'boolean' ? { fullyRelieved } : {}),
      };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const retryPending = useCallback(() => {
    if (!pending) return;
    void submitAttempt(pending);
  }, [pending, submitAttempt]);

  const recordException = useCallback(async (payload: {
    actionKey: string;
    shiftId: string;
    exceptionType: ClockExceptionType;
    reason: string;
    evidenceSummary: string;
    workerConsented?: boolean;
    employerConsented?: boolean;
    extraordinaryEmergency?: boolean;
  }): Promise<{ ok: boolean; error?: string; retryable?: boolean }> => {
    const startLiveSeq = liveMutationSeqRef.current;
    try {
      const result = await api.recordClockException(linkId, payload.actionKey, payload);
      const staleAgainstLive = liveMutationSeqRef.current !== startLiveSeq;
      await applyOrRefresh(result, () => activeLinkRef.current === linkId, staleAgainstLive);
      return { ok: true };
    } catch (error: unknown) {
      if (isSessionError(error)) {
        reportError(error);
        return { ok: false, error: 'Your session expired. Sign in again.' };
      }
      if (isRetryableClockError(error)) {
        return {
          ok: false,
          retryable: true,
          error: "We couldn't confirm whether that exception saved. Submit again to safely retry without duplicating it.",
        };
      }
      return {
        ok: false,
        error: error instanceof EmployeeApiError ? conflictMessage(error) : 'We could not record that exception.',
      };
    }
  }, [api, applyOrRefresh, linkId, reportError]);

  const recoverTime = useCallback(async (payload: {
    actionKey: string;
    recoveryKind: ClockRecoveryKind;
    recoverySource: ClockRecoverySource;
    reason: string;
    shiftId?: string | null;
    clockedInAt?: string | null;
    clockedOutAt: string;
    activeBreakEndedAt?: string | null;
    activeBreakFullyRelieved?: boolean | null;
    breaks?: Array<{
      breakType: ClockBreakType;
      startedAt: string;
      endedAt: string;
      fullyRelieved?: boolean | null;
      notes?: string | null;
    }>;
  }): Promise<{ ok: boolean; error?: string; retryable?: boolean }> => {
    const startLiveSeq = liveMutationSeqRef.current;
    try {
      const result = await api.recoverClockTime(linkId, payload.actionKey, payload);
      const staleAgainstLive = liveMutationSeqRef.current !== startLiveSeq;
      await applyOrRefresh(result, () => activeLinkRef.current === linkId, staleAgainstLive);
      return { ok: true };
    } catch (error: unknown) {
      if (isSessionError(error)) {
        reportError(error);
        return { ok: false, error: 'Your session expired. Sign in again.' };
      }
      if (isRetryableClockError(error)) {
        return {
          ok: false,
          retryable: true,
          error: "We couldn't confirm whether that manual recovery saved. Submit again to safely retry without duplicating it.",
        };
      }
      return {
        ok: false,
        error: error instanceof EmployeeApiError ? conflictMessage(error) : 'We could not save that manual recovery.',
      };
    }
  }, [api, applyOrRefresh, linkId, reportError]);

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
    startBreak,
    endBreak,
    retryPending,
    recordException,
    recoverTime,
  };
}

function BreakTotalsLine({ shift }: { shift: ClockShift }): ReactElement | null {
  const breakParts: string[] = [];
  const paidRest = formatDuration(shift.breakTotals.paidRestSeconds);
  if (shift.breakTotals.paidRestSeconds > 0 && paidRest) breakParts.push(`Paid rest ${paidRest}`);
  const onDuty = formatDuration(shift.breakTotals.onDutyMealSeconds);
  if (shift.breakTotals.onDutyMealSeconds > 0 && onDuty) breakParts.push(`On-duty meal ${onDuty} (paid)`);
  const unpaidMeal = formatDuration(shift.breakTotals.unpaidBreakSeconds);
  if (shift.breakTotals.unpaidBreakSeconds > 0 && unpaidMeal) breakParts.push(`Unpaid meal ${unpaidMeal}`);
  if (breakParts.length === 0) return null;
  return <p className="mt-1 text-sm font-medium text-neutral-800">{breakParts.join(' · ')}</p>;
}

function ClockActionControls({
  clock,
  showHistoryLink,
}: {
  clock: ReturnType<typeof usePhoneClock>;
  showHistoryLink: boolean;
}): ReactElement {
  const {
    state, reload, isViewOnly, pending, submitting, savedNotice, errorNotice,
    clockIn, clockOut, startBreak, endBreak, retryPending,
  } = clock;
  const [mealFullyRelieved, setMealFullyRelieved] = useState(false);

  const activeBreakId = state.status === 'ready' ? (state.data.activeShift?.activeBreak?.id ?? null) : null;
  useEffect(() => {
    setMealFullyRelieved(false);
  }, [activeBreakId]);

  if (state.status === 'loading') return <SkeletonRows rows={2} label="Loading your time clock" />;
  if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="your time clock" />;

  const data = state.data;
  const chip = statusChip(data.status);
  const active = data.activeShift;
  const activeBreak = active?.activeBreak ?? null;
  const canSubmit = data.canClock && !isViewOnly;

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
          {activeBreak && (
            <p className="text-sm font-medium text-amber-800">
              {breakTypeLabel(activeBreak.breakType)} started at {formatClockTime(activeBreak.startedAt, activeBreak.timezone)}
              {activeBreak.breakType === 'unpaid_meal' ? ' (30m+ qualifies as unpaid meal)' : ' (paid)'}
            </p>
          )}
          <BreakTotalsLine shift={active} />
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
                {`Retry ${pendingActionLabel(pending)}`}
              </EmpButton>
            )}
          </div>
        </FormMessage>
      )}

      {canSubmit && (
        <div className="space-y-2">
          {data.status === 'clocked_out' && (
            <EmpButton block disabled={submitting} onClick={clockIn}>
              <LogIn aria-hidden="true" className="size-5" />
              Clock in
            </EmpButton>
          )}
          {data.status === 'working' && active && (
            <>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
                <EmpButton
                  variant="secondary"
                  disabled={submitting}
                  onClick={() => startBreak('paid_rest', active.id)}
                >
                  <Coffee aria-hidden="true" className="size-4" />
                  Paid rest
                </EmpButton>
                <EmpButton
                  variant="secondary"
                  disabled={submitting}
                  onClick={() => startBreak('unpaid_meal', active.id)}
                >
                  <Utensils aria-hidden="true" className="size-4" />
                  Unpaid meal
                </EmpButton>
                <EmpButton
                  variant="secondary"
                  disabled={submitting}
                  onClick={() => startBreak('on_duty_meal', active.id)}
                >
                  <Utensils aria-hidden="true" className="size-4" />
                  On-duty meal
                </EmpButton>
              </div>
              <EmpButton variant="secondary" block disabled={submitting} onClick={() => clockOut(active.id)}>
                <LogOut aria-hidden="true" className="size-5" />
                Clock out
              </EmpButton>
            </>
          )}
          {data.status === 'on_break' && active && (
            <div className="space-y-2">
              {activeBreak?.breakType === 'unpaid_meal' && (
                <label className="flex items-start gap-2 rounded-lg border border-neutral-200 bg-neutral-50 p-2.5 text-sm text-neutral-800">
                  <input
                    type="checkbox"
                    className="mt-0.5"
                    checked={mealFullyRelieved}
                    onChange={(e) => setMealFullyRelieved(e.target.checked)}
                  />
                  <span>I was fully relieved of all duty for the entire meal period (uninterrupted)</span>
                </label>
              )}
              <EmpButton
                block
                disabled={submitting}
                onClick={() => endBreak(
                  active.id,
                  activeBreak?.id,
                  activeBreak?.breakType === 'unpaid_meal' ? mealFullyRelieved : undefined,
                )}
              >
                <CheckCircle2 aria-hidden="true" className="size-5" />
                End break
              </EmpButton>
            </div>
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
          <span>
            {punch.punchType === 'clock_in' ? 'Clock in' : 'Clock out'}
            {punch.captureChannel === 'manual_recovery' ? ' (recovered)' : ''}
          </span>
          <span>{formatClockDateTime(punch.occurredAt, punch.timezone)}</span>
        </li>
      ))}
    </ul>
  );
}

function BreakEvidenceList({ breaks }: { breaks: ClockBreak[] }): ReactElement | null {
  if (breaks.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Breaks</p>
      <ul className="mt-1 space-y-1 text-sm text-neutral-700" aria-label="Recorded breaks">
        {breaks.map((brk) => {
          const dur = formatDuration(brk.durationSeconds);
          const tag = brk.status === 'active'
            ? 'In progress'
            : brk.qualifyingUnpaidMeal
              ? 'Unpaid · qualifying 30m+'
              : brk.breakType === 'unpaid_meal'
                ? (brk.fullyRelieved === false ? 'Paid · interrupted' : brk.fullyRelieved === null ? 'Paid · relief unconfirmed' : 'Paid · under 30m')
                : 'Paid';
          return (
            <li key={brk.id} className="flex flex-wrap items-center justify-between gap-2">
              <span>
                {breakTypeLabel(brk.breakType)}
                {dur ? ` · ${dur}` : ''}
                {` (${tag})`}
              </span>
              <span className="text-xs text-neutral-500">
                {formatClockTime(brk.startedAt, brk.timezone)}
                {brk.endedAt ? ` – ${formatClockTime(brk.endedAt, brk.timezone)}` : ''}
              </span>
            </li>
          );
        })}
      </ul>
    </div>
  );
}

function exceptionStatusChip(exc: ClockShiftException): { label: string; tone: 'good' | 'warn' | 'neutral' } {
  switch (exc.authorizationStatus) {
    case 'effective':
      return { label: 'Effective (attested)', tone: 'good' };
    case 'pending_employer_attestation':
      return { label: 'Pending employer attestation', tone: 'warn' };
    case 'pending_employer_approval':
      return { label: 'Pending employer approval', tone: 'warn' };
    case 'ineligible':
      return { label: 'Ineligible (>6h)', tone: 'warn' };
    case 'not_applicable':
      return { label: 'Not applicable', tone: 'neutral' };
  }
}

function ExceptionEvidenceList({ exceptions }: { exceptions: ClockShiftException[] }): ReactElement | null {
  if (exceptions.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Documented exceptions</p>
      <ul className="mt-1 space-y-1.5 text-sm text-neutral-700" aria-label="Recorded exceptions">
        {exceptions.map((exc) => {
          const status = exceptionStatusChip(exc);
          return (
            <li key={exc.id} className="rounded-lg bg-neutral-50 p-2">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="font-medium text-neutral-900">
                  {exc.exceptionType === 'meal_waiver'
                    ? 'Mutual meal waiver'
                    : 'Extraordinary-emergency split-shift exception'}
                </span>
                <Chip tone={status.tone}>{status.label}</Chip>
              </div>
              <p className="mt-0.5 text-xs text-neutral-600">
                Reason: {exc.reason} · Evidence: {exc.evidenceSummary}
              </p>
              <p className="text-xs text-neutral-500">
                {exc.authorityKind === 'employer_attestation' ? 'Attested' : 'Reported'} by {exc.actorName} at {formatClockDateTime(exc.recordedAt, exc.timezone)}
              </p>
            </li>
          );
        })}
      </ul>
    </div>
  );
}

function RecoveryEvidenceList({ recoveries }: { recoveries: ClockRecoveryEvent[] }): ReactElement | null {
  if (recoveries.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Manual recovery audit</p>
      <ul className="mt-1 space-y-1.5 text-sm text-neutral-700" aria-label="Recovery history">
        {recoveries.map((rec) => (
          <li key={rec.id} className="rounded-lg bg-amber-50/70 p-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="font-medium text-neutral-900">
                {recoverySourceLabel(rec.recoverySource)}
              </span>
              <span className="text-xs text-neutral-500">
                By {rec.actorName} · {formatClockDateTime(rec.occurredAt, rec.timezone)}
              </span>
            </div>
            <p className="mt-0.5 text-xs text-neutral-700">Reason: {rec.reason}</p>
            {rec.changesSummary.summary && (
              <p className="text-xs text-neutral-600">Changed: {rec.changesSummary.summary}</p>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}

function ShiftExceptionForm({
  shift,
  onSubmit,
  onCancel,
}: {
  shift: ClockShift;
  onSubmit: ReturnType<typeof usePhoneClock>['recordException'];
  onCancel: () => void;
}): ReactElement {
  const [exceptionType, setExceptionType] = useState<ClockExceptionType>('meal_waiver');
  const [workerConsented, setWorkerConsented] = useState(false);
  const [extraordinaryEmergency, setExtraordinaryEmergency] = useState(false);
  const [reason, setReason] = useState('');
  const [evidenceSummary, setEvidenceSummary] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [actionKey, setActionKey] = useState(() => createActionKey());

  const handleSubmit = async (event: FormEvent) => {
    event.preventDefault();
    setSubmitting(true);
    setError(null);
    const result = await onSubmit({
      actionKey,
      shiftId: shift.id,
      exceptionType,
      reason,
      evidenceSummary,
      workerConsented: exceptionType === 'meal_waiver' ? workerConsented : false,
      employerConsented: false,
      extraordinaryEmergency: exceptionType === 'split_shift_emergency' ? extraordinaryEmergency : false,
    });
    setSubmitting(false);
    if (result.ok) {
      onCancel();
    } else {
      setError(result.error ?? 'Could not save exception.');
      if (!result.retryable) setActionKey(createActionKey());
    }
  };

  return (
    <form onSubmit={handleSubmit} className="mt-3 space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
      <div className="flex items-center justify-between gap-2">
        <span className="text-sm font-semibold text-neutral-900">Document shift exception</span>
        <button type="button" className="text-xs font-medium text-neutral-600 underline" onClick={onCancel}>
          Cancel
        </button>
      </div>

      <label className="block text-xs font-medium text-neutral-700">
        Exception type
        <select
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          value={exceptionType}
          onChange={(e) => {
            setExceptionType(e.target.value as ClockExceptionType);
            setActionKey(createActionKey());
          }}
        >
          <option value="meal_waiver">Mutual meal waiver (workday up to 6 hours)</option>
          <option value="split_shift_emergency">14-hour split-shift extraordinary emergency</option>
        </select>
      </label>

      {exceptionType === 'meal_waiver' ? (
        <div className="space-y-1.5 text-sm text-neutral-800">
          <label className="flex items-center gap-2">
            <input type="checkbox" checked={workerConsented} onChange={(e) => setWorkerConsented(e.target.checked)} />
            <span>Worker explicitly agrees to waive the 30-minute meal period</span>
          </label>
          <p className="text-xs text-neutral-600">
            Employer attestation is recorded separately by an authorized reviewer before this waiver takes effect.
          </p>
        </div>
      ) : (
        <div className="space-y-1.5 text-sm text-neutral-800">
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={extraordinaryEmergency}
              onChange={(e) => setExtraordinaryEmergency(e.target.checked)}
            />
            <span>Report extraordinary emergency requiring a split shift over 14 hours</span>
          </label>
          <p className="text-xs text-neutral-600">
            Your report is saved as evidence; employer approval is recorded separately.
          </p>
        </div>
      )}

      <label className="block text-xs font-medium text-neutral-700">
        Reason
        <input
          type="text"
          required
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          placeholder={exceptionType === 'meal_waiver' ? 'Short 5.5h shift, both parties agreed' : 'Emergency power/facility response'}
          value={reason}
          onChange={(e) => setReason(e.target.value)}
        />
      </label>

      <label className="block text-xs font-medium text-neutral-700">
        Supporting documentation
        <input
          type="text"
          required
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          placeholder="Signed waiver note or incident reference"
          value={evidenceSummary}
          onChange={(e) => setEvidenceSummary(e.target.value)}
        />
      </label>

      {error && <FormMessage tone="bad">{error}</FormMessage>}

      <EmpButton type="submit" className="emp-btn-small" disabled={submitting}>
        <FileCheck2 aria-hidden="true" className="size-4" />
        {submitting ? 'Saving…' : 'Save exception'}
      </EmpButton>
    </form>
  );
}

function ShiftHistoryRow({
  shift,
  canEdit,
  onRecordException,
}: {
  shift: ClockShift;
  canEdit: boolean;
  onRecordException: ReturnType<typeof usePhoneClock>['recordException'];
}): ReactElement {
  const [showExceptionForm, setShowExceptionForm] = useState(false);
  const duration = formatDuration(shift.workedSeconds);
  const policy = shift.policySummary;

  return (
    <li className="rounded-xl border border-neutral-200 bg-white p-3.5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="font-semibold text-neutral-900">{shiftDateLabel(shift)}</span>
        <div className="flex flex-wrap items-center gap-1.5">
          {shift.entrySource === 'manual_recovery' && <Chip tone="warn">Manual recovery</Chip>}
          {shift.crossesMidnight && <Chip tone="brand">Overnight</Chip>}
          {policy?.splitShiftExceeds14Hours && (
            <Chip tone={policy.splitShiftEmergencyRecorded ? 'good' : 'warn'}>
              {policy.overnightSplitShift ? 'Overnight split >14h' : 'Split >14h'}
            </Chip>
          )}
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

      <BreakTotalsLine shift={shift} />
      <PunchEvidenceList punches={shift.punches} />
      <BreakEvidenceList breaks={shift.breaks} />
      <ExceptionEvidenceList exceptions={shift.exceptions} />
      <RecoveryEvidenceList recoveries={shift.recoveries} />

      {canEdit && !showExceptionForm && (
        <div className="mt-2.5">
          <button
            type="button"
            className="inline-flex items-center gap-1.5 text-xs font-medium text-neutral-700 underline hover:text-neutral-950"
            onClick={() => setShowExceptionForm(true)}
          >
            <ShieldAlert aria-hidden="true" className="size-3.5" />
            Document waiver or split-shift exception
          </button>
        </div>
      )}

      {canEdit && showExceptionForm && (
        <ShiftExceptionForm
          shift={shift}
          onSubmit={onRecordException}
          onCancel={() => setShowExceptionForm(false)}
        />
      )}
    </li>
  );
}

interface RecoveryBreakDraft {
  id: string;
  breakType: ClockBreakType;
  startDate: string;
  startTime: string;
  endDate: string;
  endTime: string;
  fullyRelieved: boolean;
}

function ManualRecoveryCard({
  clock,
}: {
  clock: ReturnType<typeof usePhoneClock>;
}): ReactElement | null {
  const { state, isViewOnly, recoverTime } = clock;
  const [open, setOpen] = useState(false);
  const [recoveryKind, setRecoveryKind] = useState<ClockRecoveryKind>('outage_shift');
  const [recoverySource, setRecoverySource] = useState<ClockRecoverySource>('outage');
  const [startDate, setStartDate] = useState('');
  const [startTime, setStartTime] = useState('08:00');
  const [endDate, setEndDate] = useState('');
  const [endTime, setEndTime] = useState('17:00');
  const [activeBreakEndDate, setActiveBreakEndDate] = useState('');
  const [activeBreakEndTime, setActiveBreakEndTime] = useState('');
  const [activeBreakFullyRelieved, setActiveBreakFullyRelieved] = useState(false);
  const [reason, setReason] = useState('');
  const [breaks, setBreaks] = useState<RecoveryBreakDraft[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [actionKey, setActionKey] = useState(() => createActionKey());

  if (state.status !== 'ready') return null;
  const data = state.data;
  if (!data.canClock || isViewOnly) return null;

  const activeShift = data.activeShift;
  const activeBreak = activeShift?.activeBreak ?? null;
  const defaultDate = data.localDate;

  const openForm = () => {
    setStartDate((prev) => prev || defaultDate);
    setEndDate((prev) => prev || defaultDate);
    setActiveBreakEndDate((prev) => prev || activeBreak?.startWorkDate || defaultDate);
    setOpen(true);
    setError(null);
  };

  const addBreakDraft = () => {
    const baseDate = startDate || defaultDate;
    setBreaks((current) => [
      ...current,
      {
        id: createActionKey(),
        breakType: 'unpaid_meal',
        startDate: baseDate,
        startTime: '12:00',
        endDate: baseDate,
        endTime: '12:30',
        fullyRelieved: false,
      },
    ]);
  };

  const handleSubmit = async (event: FormEvent) => {
    event.preventDefault();
    setError(null);

    const outIso = guamLocalToIso(endDate || defaultDate, endTime);
    if (!outIso) {
      setError('Enter a valid Guam clock-out date and time.');
      return;
    }

    let inIso: string | null = null;
    let activeBreakEndIso: string | null = null;
    if (recoveryKind === 'outage_shift') {
      inIso = guamLocalToIso(startDate || defaultDate, startTime);
      if (!inIso) {
        setError('Enter a valid Guam clock-in date and time.');
        return;
      }
    } else if (!activeShift) {
      setError('There is no active shift to close with a missed clock-out.');
      return;
    } else if (activeBreak) {
      activeBreakEndIso = guamLocalToIso(activeBreakEndDate || activeBreak.startWorkDate || defaultDate, activeBreakEndTime);
      if (!activeBreakEndIso) {
        setError('Enter the actual Guam date and time your active break ended.');
        return;
      }
    }

    const formattedBreaks: Array<{
      breakType: ClockBreakType;
      startedAt: string;
      endedAt: string;
      fullyRelieved?: boolean;
    }> = [];
    if (recoveryKind === 'outage_shift') {
      for (const item of breaks) {
        const bStart = guamLocalToIso(item.startDate, item.startTime);
        const bEnd = guamLocalToIso(item.endDate, item.endTime);
        if (!bStart || !bEnd) {
          setError('Enter valid start and end times for each break.');
          return;
        }
        formattedBreaks.push({
          breakType: item.breakType,
          startedAt: bStart,
          endedAt: bEnd,
          ...(item.breakType === 'unpaid_meal' ? { fullyRelieved: item.fullyRelieved } : {}),
        });
      }
    }

    setSubmitting(true);
    const result = await recoverTime({
      actionKey,
      recoveryKind,
      recoverySource,
      reason,
      shiftId: recoveryKind === 'missed_clock_out' ? activeShift?.id : null,
      clockedInAt: inIso,
      clockedOutAt: outIso,
      activeBreakEndedAt: activeBreakEndIso,
      activeBreakFullyRelieved: activeBreak?.breakType === 'unpaid_meal' ? activeBreakFullyRelieved : null,
      breaks: formattedBreaks,
    });
    setSubmitting(false);

    if (result.ok) {
      setOpen(false);
      setReason('');
      setBreaks([]);
      setActiveBreakEndTime('');
      setActiveBreakFullyRelieved(false);
      setActionKey(createActionKey());
    } else {
      setError(result.error ?? 'Could not save manual recovery.');
      if (!result.retryable) setActionKey(createActionKey());
    }
  };

  return (
    <Card title="Manual time recovery">
      {!open ? (
        <div className="space-y-2.5">
          <p className="text-sm text-neutral-700">
            Missed a punch or had an outage? Record recovered worked time in Pacific/Guam (ChST) with a source and reason.
          </p>
          <EmpButton variant="secondary" className="emp-btn-small" onClick={openForm}>
            <Wrench aria-hidden="true" className="size-4" />
            Recover missed punch or outage
          </EmpButton>
        </div>
      ) : (
        <form onSubmit={handleSubmit} className="space-y-3">
          <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2">
            <label className="block text-xs font-medium text-neutral-700">
              Recovery type
              <select
                className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                value={recoveryKind}
                onChange={(e) => {
                  setRecoveryKind(e.target.value as ClockRecoveryKind);
                  setActionKey(createActionKey());
                }}
              >
                <option value="outage_shift">Outage / missed shift</option>
                {activeShift && <option value="missed_clock_out">Missed clock-out on active shift</option>}
              </select>
            </label>

            <label className="block text-xs font-medium text-neutral-700">
              Source
              <select
                className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                value={recoverySource}
                onChange={(e) => {
                  setRecoverySource(e.target.value as ClockRecoverySource);
                  setActionKey(createActionKey());
                }}
              >
                <option value="outage">System outage</option>
                <option value="missed_punch">Missed punch</option>
                <option value="device_offline">Device offline</option>
              </select>
            </label>
          </div>

          {recoveryKind === 'missed_clock_out' && activeBreak && (
            <div className="space-y-2 rounded-lg border border-amber-200 bg-amber-50/60 p-2.5">
              <p className="text-xs font-medium text-amber-900">
                Active {breakTypeLabel(activeBreak.breakType).toLowerCase()} started at {formatClockTime(activeBreak.startedAt, activeBreak.timezone)}. Enter when it actually ended:
              </p>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end date (ChST)
                  <input
                    type="date"
                    required
                    className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                    value={activeBreakEndDate}
                    onChange={(e) => setActiveBreakEndDate(e.target.value)}
                  />
                </label>
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end time (ChST)
                  <input
                    type="time"
                    required
                    className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                    value={activeBreakEndTime}
                    onChange={(e) => setActiveBreakEndTime(e.target.value)}
                  />
                </label>
              </div>
              {activeBreak.breakType === 'unpaid_meal' && (
                <label className="flex items-center gap-2 text-xs text-neutral-800">
                  <input
                    type="checkbox"
                    checked={activeBreakFullyRelieved}
                    onChange={(e) => setActiveBreakFullyRelieved(e.target.checked)}
                  />
                  <span>Fully relieved of all duty for the entire meal period (uninterrupted)</span>
                </label>
              )}
            </div>
          )}

          {recoveryKind === 'outage_shift' && (
            <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2">
              <label className="block text-xs font-medium text-neutral-700">
                Clock-in date (ChST)
                <input
                  type="date"
                  required
                  className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  value={startDate}
                  onChange={(e) => setStartDate(e.target.value)}
                />
              </label>
              <label className="block text-xs font-medium text-neutral-700">
                Clock-in time (ChST)
                <input
                  type="time"
                  required
                  className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                  value={startTime}
                  onChange={(e) => setStartTime(e.target.value)}
                />
              </label>
            </div>
          )}

          <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2">
            <label className="block text-xs font-medium text-neutral-700">
              Clock-out date (ChST)
              <input
                type="date"
                required
                className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                value={endDate}
                onChange={(e) => setEndDate(e.target.value)}
              />
            </label>
            <label className="block text-xs font-medium text-neutral-700">
              Clock-out time (ChST)
              <input
                type="time"
                required
                className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                value={endTime}
                onChange={(e) => setEndTime(e.target.value)}
              />
            </label>
          </div>

          {recoveryKind === 'missed_clock_out' && activeBreak && (
            <div className="space-y-2 rounded-lg border border-amber-200 bg-amber-50/60 p-2.5">
              <p className="text-xs font-medium text-amber-900">
                Active {breakTypeLabel(activeBreak.breakType).toLowerCase()} started at {formatClockTime(activeBreak.startedAt, activeBreak.timezone)}. Enter when it actually ended:
              </p>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end date (ChST)
                  <input
                    type="date"
                    required
                    className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                    value={activeBreakEndDate}
                    onChange={(e) => setActiveBreakEndDate(e.target.value)}
                  />
                </label>
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end time (ChST)
                  <input
                    type="time"
                    required
                    className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                    value={activeBreakEndTime}
                    onChange={(e) => setActiveBreakEndTime(e.target.value)}
                  />
                </label>
              </div>
              {activeBreak.breakType === 'unpaid_meal' && (
                <label className="flex items-center gap-2 text-xs text-neutral-800">
                  <input
                    type="checkbox"
                    checked={activeBreakFullyRelieved}
                    onChange={(e) => setActiveBreakFullyRelieved(e.target.checked)}
                  />
                  <span>Fully relieved of all duty for the entire meal period (uninterrupted)</span>
                </label>
              )}
            </div>
          )}

          {recoveryKind === 'outage_shift' && (
            <div className="space-y-2">
              <div className="flex items-center justify-between">
                <span className="text-xs font-medium text-neutral-700">Breaks during recovered shift (optional)</span>
                <button
                  type="button"
                  className="inline-flex items-center gap-1 text-xs font-medium text-neutral-700 underline"
                  onClick={addBreakDraft}
                >
                  <Plus aria-hidden="true" className="size-3.5" />
                  Add break
                </button>
              </div>
              {breaks.map((item, idx) => (
                <div key={item.id} className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-2.5">
                  <div className="flex items-center justify-between gap-2">
                    <select
                      aria-label={`Break ${idx + 1} type`}
                      className="rounded-lg border border-neutral-300 bg-white px-2 py-1 text-xs"
                      value={item.breakType}
                      onChange={(e) => {
                        const next = e.target.value as ClockBreakType;
                        setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, breakType: next } : row));
                      }}
                    >
                      <option value="paid_rest">Paid rest</option>
                      <option value="unpaid_meal">Unpaid meal</option>
                      <option value="on_duty_meal">On-duty meal</option>
                    </select>
                    <button
                      type="button"
                      className="text-xs text-red-700"
                      aria-label={`Remove break ${idx + 1}`}
                      onClick={() => setBreaks((curr) => curr.filter((row) => row.id !== item.id))}
                    >
                      <Trash2 aria-hidden="true" className="size-3.5" />
                    </button>
                  </div>
                  <div className="grid grid-cols-2 gap-2">
                    <input
                      type="time"
                      aria-label={`Break ${idx + 1} start time`}
                      className="rounded-lg border border-neutral-300 bg-white px-2 py-1 text-xs"
                      value={item.startTime}
                      onChange={(e) => setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, startTime: e.target.value } : row))}
                    />
                    <input
                      type="time"
                      aria-label={`Break ${idx + 1} end time`}
                      className="rounded-lg border border-neutral-300 bg-white px-2 py-1 text-xs"
                      value={item.endTime}
                      onChange={(e) => setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, endTime: e.target.value } : row))}
                    />
                  </div>
                  {item.breakType === 'unpaid_meal' && (
                    <label className="flex items-center gap-2 text-xs text-neutral-700">
                      <input
                        type="checkbox"
                        checked={item.fullyRelieved}
                        onChange={(e) => setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, fullyRelieved: e.target.checked } : row))}
                      />
                      <span>Fully relieved of all duty (uninterrupted)</span>
                    </label>
                  )}
                </div>
              ))}
            </div>
          )}

          <label className="block text-xs font-medium text-neutral-700">
            Reason for recovery
            <textarea
              required
              rows={2}
              className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
              placeholder="Describe the outage or missed punch"
              value={reason}
              onChange={(e) => setReason(e.target.value)}
            />
          </label>

          {error && <FormMessage tone="bad">{error}</FormMessage>}

          <div className="flex flex-wrap gap-2">
            <EmpButton type="submit" className="emp-btn-small" disabled={submitting}>
              <Wrench aria-hidden="true" className="size-4" />
              {submitting ? 'Saving recovery…' : 'Save recovered time'}
            </EmpButton>
            <EmpButton variant="secondary" type="button" className="emp-btn-small" disabled={submitting} onClick={() => setOpen(false)}>
              Cancel
            </EmpButton>
          </div>
        </form>
      )}
    </Card>
  );
}

/** Dedicated /clock screen with current shift status, break controls, manual recovery, and saved shift/punch history. */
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

  const canEdit = clock.state.status === 'ready' && clock.state.data.canClock && !clock.isViewOnly;

  return (
    <Page title="Time clock" before={back}>
      <Card title="Current status">
        <ClockActionControls clock={clock} showHistoryLink={false} />
      </Card>

      <ManualRecoveryCard clock={clock} />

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
              <ShiftHistoryRow
                key={shift.id}
                shift={shift}
                canEdit={canEdit}
                onRecordException={clock.recordException}
              />
            ))}
          </ul>
        )}
      </Card>
    </Page>
  );
}
