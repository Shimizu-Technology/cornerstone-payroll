import { Fragment, useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type FormEvent, type ReactElement, type RefObject } from 'react';
import {
  ArrowLeft,
  ChartColumn,
  CheckCircle2,
  ClipboardList,
  Clock,
  Coffee,
  FileCheck2,
  History,
  LogIn,
  LogOut,
  MapPin,
  Plus,
  RefreshCw,
  Repeat,
  ShieldAlert,
  Trash2,
  Undo2,
  Utensils,
  Wrench,
} from 'lucide-react';
import { Link, useLocation, useSearchParams } from 'react-router';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, WORKED_LUNCH_CODES, type EmployeeApi } from './api';
import { notifyTimekeepingLiveChange } from '../lib/timekeeping-live-refresh';
import type {
  ClockBreak,
  ClockBreakOption,
  ClockBreakType,
  ClockReportableLunch,
  ClockExceptionType,
  ClockPracticeChoice,
  ClockLocationCheck,
  ClockLocationReading,
  ClockLocationRules,
  ClockPunch,
  ClockRecoveryEvent,
  ClockRecoveryKind,
  ClockRecoverySource,
  ClockShift,
  ClockShiftException,
  PhoneClockActionResult,
  PhoneClockState,
} from './contracts';
import { builtInBreakOptions, isClockReviewException, monotonicNowMs, serverNowMs } from './contracts';
import { useReadySession } from './contexts';
import { PhoneCutoffNoticeBlock } from './cutoffNotice';
import { focusHeadingOnNextScreen } from './focus';
import { shortDate } from './format';
import { ScheduleWindowNote } from './schedule-shifts';
import { contractorWording } from './contractor-wording';
import { hoursLabel, type ClockHoursAlerts, type ClockWorkCategory, type HoursAlertThreshold } from './clock-rules-contracts';
import { Card, Chip, EmpButton, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { WORK_LINES_PATH } from './work-lines';
import { ShiftEntryChangeControls, WithdrawnEntriesList } from './entry-changes';
import { useEntryChanges } from './entry-changes-hooks';
import { changeRequestChip, type ShiftEntryChanges } from './entry-changes-contracts';
import { WORK_SUMMARY_PATH } from './work-summary';
import { isSessionError, useEmployeeData, type DataState } from './useEmployeeData';
import { useLiveSeconds } from '@/lib/live-elapsed';
import { resolveWorkChoicesAt, singleChoiceDefaults } from '@/lib/timekeeping-work-choices';
import { workDurationParts } from '@/lib/work-duration';

interface PendingClockAttempt {
  action: 'clock_in' | 'clock_out' | 'break_start' | 'break_end';
  actionKey: string;
  shiftId?: string | null;
  breakId?: string | null;
  breakType?: ClockBreakType;
  /** A company-defined break (W-B1); absent for a built-in, which is started by kind. */
  companyBreakTypeId?: string | null;
  fullyRelieved?: boolean | null;
  /**
   * Sent by Undo: its own result never offers another Undo. A break end sent by Undo is saved
   * with a pending retry, so after a reload Retry still asks the server to void the break.
   */
  fromUndo?: boolean;
  /** A clock-out that also ends the open break ("End break & clock out"). */
  endActiveBreak?: boolean;
  siteId?: string | null;
  workCategoryId?: string | null;
  assignmentVersion?: number | null;
  practiceClientId?: string | null;
  practiceCategoryId?: string | null;
  practiceTaskId?: string | null;
  /**
   * The one reading taken for this clock-in, kept in memory only so Retry
   * within this tab can resend while fresh. Never written to sessionStorage.
   */
  location?: ClockLocationReading | null;
  /** When that reading was taken (epoch ms). A stale one is re-read on Retry. */
  locationCapturedAt?: number | null;
}

const LOCATION_TIMEOUT_MS = 15_000;
/**
 * A reading older than this is not resent on Retry: an offline tap on site
 * must not be replayable from home hours later.
 */
const LOCATION_MAX_AGE_MS = 2 * 60_000;

function locationIsFresh(attempt: PendingClockAttempt, now: number): boolean {
  const capturedAt = attempt.locationCapturedAt;
  return Boolean(attempt.location) && typeof capturedAt === 'number' && Number.isFinite(capturedAt)
    && now - capturedAt >= 0 && now - capturedAt <= LOCATION_MAX_AGE_MS;
}

/**
 * Reads the phone's location once, for this clock-in only. Never rejects:
 * a refusal or failure is itself the answer the employer's policy handles.
 */
function requestPunchLocation(): Promise<ClockLocationReading> {
  return new Promise((resolve) => {
    if (typeof navigator === 'undefined' || !navigator.geolocation) {
      resolve({ status: 'unavailable', reason: 'unsupported' });
      return;
    }
    navigator.geolocation.getCurrentPosition(
      (position) => {
        const { latitude, longitude, accuracy } = position.coords;
        // A reading with a missing number can't place anyone; say so instead of sending nulls.
        if (!Number.isFinite(latitude) || !Number.isFinite(longitude) || !Number.isFinite(accuracy)) {
          resolve({ status: 'unavailable', reason: 'position_unavailable' });
          return;
        }
        resolve({ status: 'captured', latitude, longitude, accuracyMeters: Math.max(0, Math.round(accuracy)) });
      },
      (error) => {
        if (error.code === error.PERMISSION_DENIED) resolve({ status: 'refused' });
        else resolve({ status: 'unavailable', reason: error.code === error.TIMEOUT ? 'timeout' : 'position_unavailable' });
      },
      { enableHighAccuracy: true, timeout: LOCATION_TIMEOUT_MS, maximumAge: 0 },
    );
  });
}

/** A location is read only when a site this clock-in could match has a pin. */
function needsLocation(rules: ClockLocationRules | null, siteId: string | null): boolean {
  if (!rules || rules.pinnedSiteIds.length === 0) return false;
  return siteId === null || rules.pinnedSiteIds.includes(siteId);
}

type LocationBlockKind = 'location_outside_site' | 'location_refused' | 'location_unavailable';

function locationBlockKind(error: unknown): LocationBlockKind | null {
  if (!(error instanceof EmployeeApiError)) return null;
  return error.kind === 'location_outside_site' || error.kind === 'location_refused' || error.kind === 'location_unavailable'
    ? error.kind
    : null;
}

function locationCheckLabel(check: ClockLocationCheck): { label: string; tone: 'good' | 'warn' | 'neutral' } | null {
  switch (check.result) {
    case 'inside': return { label: check.siteName ? `At ${check.siteName}` : 'On site', tone: 'good' };
    case 'outside': return { label: check.distanceMeters !== null ? `About ${check.distanceMeters} m from site` : 'Outside the site', tone: 'warn' };
    case 'refused': return { label: 'Location not shared', tone: 'warn' };
    case 'unavailable': return { label: 'Location unavailable', tone: 'warn' };
    default: return null;
  }
}

function pendingStorageKey(linkId: string): string {
  return `emp-clock-pending:${linkId}`;
}

function readPendingAttempt(linkId: string): PendingClockAttempt | null {
  try {
    const raw = sessionStorage.getItem(pendingStorageKey(linkId));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<PendingClockAttempt>;
    const { action } = parsed;
    if ((action === 'clock_in' || action === 'clock_out' || action === 'break_start' || action === 'break_end') && typeof parsed.actionKey === 'string' && parsed.actionKey.trim() !== '') {
      const attempt: PendingClockAttempt = {
        action,
        actionKey: parsed.actionKey,
        shiftId: parsed.shiftId ?? null,
        breakId: parsed.breakId ?? null,
        breakType: parsed.breakType,
        ...(typeof parsed.companyBreakTypeId === 'string' && parsed.companyBreakTypeId !== '' ? { companyBreakTypeId: parsed.companyBreakTypeId } : {}),
        ...(typeof parsed.fullyRelieved === 'boolean' ? { fullyRelieved: parsed.fullyRelieved } : {}),
        ...(action === 'clock_out' && parsed.endActiveBreak === true ? { endActiveBreak: true } : {}),
        // An Undo's retry must send undo again: the same key without it is a different request.
        ...(action === 'break_end' && parsed.fromUndo === true ? { fromUndo: true } : {}),
        siteId: typeof parsed.siteId === 'string' && parsed.siteId.trim() !== '' ? parsed.siteId : null,
        workCategoryId: typeof parsed.workCategoryId === 'string' && parsed.workCategoryId.trim() !== '' ? parsed.workCategoryId : null,
        assignmentVersion: typeof parsed.assignmentVersion === 'number' && Number.isInteger(parsed.assignmentVersion) ? parsed.assignmentVersion : null,
        practiceClientId: typeof parsed.practiceClientId === 'string' && parsed.practiceClientId.trim() !== '' ? parsed.practiceClientId : null,
        practiceCategoryId: typeof parsed.practiceCategoryId === 'string' && parsed.practiceCategoryId.trim() !== '' ? parsed.practiceCategoryId : null,
        practiceTaskId: typeof parsed.practiceTaskId === 'string' && parsed.practiceTaskId.trim() !== '' ? parsed.practiceTaskId : null,
        // Never restore coordinates from browser storage; Retry reacquires location after a reload.
        location: null,
        locationCapturedAt: null,
      };
      if ('location' in parsed || 'locationCapturedAt' in parsed) {
        writePendingAttempt(linkId, attempt);
      }
      return attempt;
    }
    return null;
  } catch {
    return null;
  }
}

function writePendingAttempt(linkId: string, attempt: PendingClockAttempt | null): void {
  try {
    if (attempt) {
      // Strip precise coordinates before writing to sessionStorage so only the
      // duplicate-safe retry key and punch choices survive a reload.
      const storable: Omit<PendingClockAttempt, 'location' | 'locationCapturedAt'> = {
        action: attempt.action,
        actionKey: attempt.actionKey,
        shiftId: attempt.shiftId,
        breakId: attempt.breakId,
        breakType: attempt.breakType,
        ...(attempt.companyBreakTypeId ? { companyBreakTypeId: attempt.companyBreakTypeId } : {}),
        ...(typeof attempt.fullyRelieved === 'boolean' ? { fullyRelieved: attempt.fullyRelieved } : {}),
        ...(attempt.endActiveBreak ? { endActiveBreak: true } : {}),
        ...(attempt.action === 'break_end' && attempt.fromUndo ? { fromUndo: true } : {}),
        siteId: attempt.siteId,
        workCategoryId: attempt.workCategoryId,
        assignmentVersion: attempt.assignmentVersion,
        practiceClientId: attempt.practiceClientId,
        practiceCategoryId: attempt.practiceCategoryId,
        practiceTaskId: attempt.practiceTaskId,
      };
      sessionStorage.setItem(pendingStorageKey(linkId), JSON.stringify(storable));
    } else {
      sessionStorage.removeItem(pendingStorageKey(linkId));
    }
  } catch {
    // Ignore storage quota or privacy-mode errors; in-memory state still tracks the retry key.
  }
}

type RecoveryInput = Parameters<EmployeeApi['recoverClockTime']>[2];
type ExceptionInput = Parameters<EmployeeApi['recordClockException']>[2];
type PendingRecordAttempt =
  | { action: 'recovery'; actionKey: string; payload: RecoveryInput }
  | { action: 'exception'; actionKey: string; payload: ExceptionInput };

function pendingRecordKey(linkId: string): string {
  return `emp-clock-record-pending:${linkId}`;
}

function readPendingRecord(linkId: string): PendingRecordAttempt | null {
  try {
    const attempt = JSON.parse(sessionStorage.getItem(pendingRecordKey(linkId)) ?? 'null') as PendingRecordAttempt | null;
    if (!attempt || typeof attempt.actionKey !== 'string' || !attempt.actionKey ||
      typeof attempt.payload?.reason !== 'string') return null;
    if (attempt.action === 'recovery' && typeof attempt.payload.clockedOutAt === 'string') return attempt;
    if (attempt.action === 'exception' && typeof attempt.payload.shiftId === 'string' &&
      typeof attempt.payload.evidenceSummary === 'string') return attempt;
  } catch {
    // A corrupt or unavailable draft does not prevent normal use of the clock.
  }
  return null;
}

function writePendingRecord(linkId: string, attempt: PendingRecordAttempt | null): void {
  try {
    if (attempt) sessionStorage.setItem(pendingRecordKey(linkId), JSON.stringify(attempt));
    else sessionStorage.removeItem(pendingRecordKey(linkId));
  } catch {
    // In-memory retry is still available when session storage is disabled.
  }
}

function createActionKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `ck_${crypto.randomUUID()}`;
  }
  return `ck_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

function timezoneLabel(timezone: string): string {
  return timezone === 'Pacific/Guam' ? 'Guam time' : timezone;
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

/** Live wall-clock time in the company's timezone, offset-corrected to the server's `serverNow`. */
function LiveClockTime({ timezone, serverNow, observedAtMs }: { timezone: string; serverNow: string; observedAtMs: number }): ReactElement {
  const offsetMs = useMemo(() => {
    const server = Date.parse(serverNow);
    return Number.isNaN(server) ? 0 : server - observedAtMs;
  }, [serverNow, observedAtMs]);
  const [now, setNow] = useState(() => Date.now() + offsetMs);
  useEffect(() => {
    setNow(Date.now() + offsetMs);
    const id = window.setInterval(() => setNow(Date.now() + offsetMs), 5000);
    return () => window.clearInterval(id);
  }, [offsetMs]);
  let label: string;
  try {
    label = new Intl.DateTimeFormat('en-US', {
      timeZone: timezone,
      weekday: 'short',
      month: 'short',
      day: 'numeric',
      hour: 'numeric',
      minute: '2-digit',
    }).format(new Date(now));
  } catch {
    label = '';
  }
  return (
    <span className="emp-hint tabular-nums" data-testid="clock-live-time">
      {'Now '}
      {label ? `${label} ${timezoneLabel(timezone)}` : timezoneLabel(timezone)}
    </span>
  );
}

function formatDuration(seconds: number | null, roundDown = false): string | null {
  if (seconds === null || seconds < 0) return null;
  const { hours, minutes } = workDurationParts(seconds, roundDown);
  if (hours === 0 && minutes === 0) return '< 1m';
  if (hours === 0) return `${minutes}m`;
  if (minutes === 0) return `${hours}h`;
  return `${hours}h ${minutes}m`;
}

type ServerClock = Pick<PhoneClockState, 'serverNow' | 'observedAtMs' | 'observedAtMonotonicMs'>;

/** Server time (see serverNowMs), ticking every `intervalMs`. */
function useServerNowMs(clock: ServerClock, intervalMs = 15_000): number {
  const { serverNow, observedAtMs, observedAtMonotonicMs } = clock;
  const read = useCallback(
    () => serverNowMs({ serverNow, observedAtMs, observedAtMonotonicMs }),
    [serverNow, observedAtMs, observedAtMonotonicMs],
  );
  const [now, setNow] = useState(read);
  useEffect(() => {
    setNow(read());
    const id = window.setInterval(() => setNow(read()), intervalMs);
    return () => window.clearInterval(id);
  }, [read, intervalMs]);
  return now;
}

/** "2h 14m", "14m" or "0m": a calm minute-level timer label. */
function formatTimer(seconds: number): string {
  const { hours, minutes } = workDurationParts(Math.max(0, seconds), true);
  return hours === 0 ? `${minutes}m` : `${hours}h ${minutes}m`;
}

const SHORT_SHIFT_SECONDS = 3600;
const LONG_SHIFT_SECONDS = 12 * 3600;

/**
 * The open shift's running totals at `nowMs`. Worked time is the elapsed shift
 * less its completed unpaid breaks, carried across category switches. An open
 * unpaid lunch holds it at the lunch's start; a paid break (a short break or an
 * on-duty meal) is worked time, so it keeps counting. Any open break has its own timer.
 */
function shiftTimesAt(shift: ClockShift, nowMs: number): { workedSeconds: number; elapsedSeconds: number; breakSeconds: number | null; workedPaused: boolean } {
  const inMs = Date.parse(shift.clockedInAt);
  if (Number.isNaN(inMs)) return { workedSeconds: 0, elapsedSeconds: 0, breakSeconds: null, workedPaused: false };
  const breakStartMs = shift.activeBreak ? Date.parse(shift.activeBreak.startedAt) : Number.NaN;
  const workedPaused = !Number.isNaN(breakStartMs) && shift.activeBreak?.breakType === 'unpaid_meal';
  const workedUntil = workedPaused ? Math.min(breakStartMs, nowMs) : nowMs;
  return {
    workedSeconds: Math.max(0, (workedUntil - inMs) / 1000 - (shift.unpaidBreakSeconds ?? 0)),
    elapsedSeconds: Math.max(0, (nowMs - inMs) / 1000),
    breakSeconds: Number.isNaN(breakStartMs) ? null : Math.max(0, (nowMs - breakStartMs) / 1000),
    workedPaused,
  };
}

/** The prominent running total on the active clock card. */
function WorkedTimer({ shift, clock }: { shift: ClockShift; clock: ServerClock }): ReactElement {
  const { serverNow, observedAtMs, observedAtMonotonicMs } = clock;
  const nowMs = () => serverNowMs({ serverNow, observedAtMs, observedAtMonotonicMs });
  const times = shiftTimesAt(shift, nowMs());
  const onBreak = times.breakSeconds !== null;
  // Re-render right as each running number reaches its next minute: the break's, and the worked
  // time's unless an unpaid lunch holds it. During a paid break both run, and the earlier turnover wins.
  useLiveSeconds(() => shiftTimesAt(shift, nowMs()).breakSeconds, 'minute');
  useLiveSeconds(() => shiftTimesAt(shift, nowMs()).workedSeconds, 'minute', !times.workedPaused);
  const breakWord = shift.activeBreak?.breakType === 'unpaid_meal' ? 'lunch' : 'break';
  let hint = 'This shift so far, less any unpaid lunch';
  if (onBreak) {
    hint = times.workedPaused
      ? `${formatTimer(times.workedSeconds)} worked before this ${breakWord}`
      : `${formatTimer(times.workedSeconds)} worked so far, this paid ${breakWord} included`;
  }
  return (
    <div
      className={`rounded-lg border px-3 py-2.5 ${onBreak ? 'border-amber-200 bg-amber-50/70' : 'border-emerald-200 bg-emerald-50/70'}`}
      data-testid="clock-worked-timer"
    >
      <p className="text-2xl font-semibold tabular-nums text-neutral-900">
        {onBreak ? `${formatTimer(times.breakSeconds ?? 0)} on ${breakWord}` : `${formatTimer(times.workedSeconds)} worked`}
      </p>
      <p className="emp-hint">{hint}</p>
    </div>
  );
}

function breakTypeLabel(breakType: ClockBreakType): string {
  switch (breakType) {
    case 'paid_rest': return 'Short break';
    case 'unpaid_meal': return 'Lunch';
    case 'on_duty_meal': return 'On-duty meal';
  }
}

/** A saved break's name: the company's label when the server sent one (W-B1). */
function breakName(brk: Pick<ClockBreak, 'breakType' | 'breakTypeLabel'>): string {
  return brk.breakTypeLabel?.trim() || breakTypeLabel(brk.breakType);
}

function recoverySourceLabel(source: ClockRecoverySource): string {
  switch (source) {
    case 'outage': return 'Time clock was down';
    case 'missed_punch': return 'Missed punch';
    case 'device_offline': return 'Device offline';
    case 'location_blocked': return 'Location blocked clock-in';
  }
}

function shiftDateLabel(shift: ClockShift): string {
  // A reviewer's correction can move the shift's dates; the label follows it.
  const { correction } = shift;
  if (correction) {
    return correction.clockOutWorkDate !== correction.clockInWorkDate
      ? `${shortDate(correction.clockInWorkDate)} – ${shortDate(correction.clockOutWorkDate)}`
      : shortDate(correction.clockInWorkDate);
  }
  if (shift.crossesMidnight && shift.clockOutWorkDate) {
    return `${shortDate(shift.clockInWorkDate)} – ${shortDate(shift.clockOutWorkDate)}`;
  }
  return shortDate(shift.clockInWorkDate);
}

/** Just the time, "8:05 AM", for places that already say whose time it is. */
function clockTimeOnly(iso: string, timezone: string): string {
  return formatClockTime(iso, timezone).replace(` ${timezoneLabel(timezone)}`, '');
}

function statusChip(status: PhoneClockState['status'], active: ClockShift | null): { label: string; tone: 'good' | 'warn' | 'neutral' } {
  switch (status) {
    // The punch time sits in the badge, so the live time beside it can't be read as it.
    case 'working': return { label: active ? `Clocked in at ${clockTimeOnly(active.clockedInAt, active.timezone)}` : 'Clocked in', tone: 'good' };
    case 'on_break': return { label: active?.activeBreak?.breakType === 'unpaid_meal' ? 'On lunch' : 'On break', tone: 'warn' };
    default: return { label: 'Clocked out', tone: 'neutral' };
  }
}

function isRetryableClockError(error: unknown): boolean {
  if (!(error instanceof EmployeeApiError)) return true;
  return error.kind === 'offline'
    || error.kind === 'network'
    || error.kind === 'server'
    || error.kind === 'rate_limited'
    || error.kind === 'employee_app_unavailable';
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
      return 'That break is no longer active. Review the current shift before saving.';
    case 'inconsistent_active_break':
      return 'Your active break state needs a refresh before recovering clock-out.';
    case 'invalid_break_time':
      return 'Check the break start and end times (breaks must fall within the shift and cannot end before they start).';
    case 'invalid_breaks':
      return 'Check the break entries (up to 10 breaks per shift) and try again.';
    case 'invalid_break_type':
      return 'Choose a valid break type offered by your employer.';
    case 'invalid_break_relief':
      return 'Check the lunch answer (a lunch you worked through or that was interrupted stays paid).';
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
    case 'clock_in_too_early':
      return 'It is too early to clock in for your shift. Check when you can clock in under your next shift.';
    case 'scheduled_shift_ended':
      return 'Your shift has already ended, so the clock cannot start a new one. Ask your manager to record any time you worked after it.';
    case 'schedule_required':
      return 'You have no shift scheduled today, and this company needs one to clock in. Ask your manager to clock you in if you need to work.';
    case 'period_locked':
      return 'That pay period is locked, so the change could not be saved. Ask your manager for help.';
    case 'on_break':
      return 'End your break before switching jobs.';
    case 'segment_too_short':
      return 'That was less than a minute after your last change, so nothing was switched. Wait a minute, then switch.';
    case 'same_work_category':
      return "You're already working on that job.";
    case 'too_many_switches':
      return 'This shift has reached the most job switches allowed. Ask your manager for help.';
    case 'exception_already_recorded':
      return 'You already saved that note for this shift.';
    case 'meal_waiver_ineligible_duration':
      return 'You can only note a skipped lunch on a workday of 6 hours or less.';
    case 'work_date_required':
      return 'Choose which workday (Guam time) this skipped lunch is for.';
    case 'work_date_not_covered_by_shift':
      return 'That workday (Guam time) has no worked time on this shift.';
    case 'invalid_work_date':
      return 'Choose a valid workday (Guam time).';
    case 'split_shift_required':
      return 'A long-day note needs another shift within 24 hours.';
    case 'split_shift_not_completed':
      return 'Finish both shifts before saving a long-day note.';
    case 'ambiguous_split_shift_pair':
      return 'More than one shift fits this 24-hour span. Pick which shift it goes with.';
    case 'mutual_consent_required':
      return 'Check the box to confirm you agreed to skip your lunch.';
    case 'extraordinary_emergency_required':
      return 'Check the box to confirm an emergency required working past 14 hours.';
    case 'future_recovery_time':
      return "The time you left can't be later than now.";
    case 'invalid_recovery_interval':
      return 'Check the start and end times. Clock-out must be after clock-in, and within 24 hours.';
    case 'clock_action_key_reused':
      return 'That request key was already used for another clock action. Please try again.';
    case 'assignment_changed':
      return 'Your assigned schedule or work choices changed. We refreshed your current choices below.';
    case 'site_not_assigned':
      return 'That site is no longer assigned to you. Pick from the updated list.';
    case 'site_archived':
      return "That site isn't used anymore. Pick another one.";
    case 'work_category_not_assigned':
      return 'That job is no longer assigned to you. Pick from the updated list.';
    case 'work_category_archived':
      return "That job isn't used anymore. Pick another one.";
    case 'no_active_assignment':
      return 'No site or job is assigned to you right now. You can still clock in without one.';
    case 'no_assignment_at_time':
      return 'You had no site or job assigned when that shift started. Leave both blank, or ask your manager for help.';
    case 'incomplete_work_choice':
      return 'Choose both a site and a job, or leave both blank.';
    case 'invalid_site':
      return 'Choose a site from your list.';
    case 'invalid_work_category':
      return 'Choose a job from your list.';
    case 'invalid_assignment_version':
      return 'Your assigned schedule or work choices changed. We refreshed your current choices below.';
    case 'work_choice_retired':
      return 'That client, category or task is no longer available. Your time was not started. Choose from the updated list below.';
    case 'work_choice_merged':
      return error.replacementName
        ? `That client was merged into ${error.replacementName}. Your time was not started. Choose ${error.replacementName} instead.`
        : 'That client was merged into another client. Your time was not started. Choose the current client from the updated list below.';
    case 'work_choices_unavailable':
      return 'Client choices are not available yet. You can clock in without one, or ask an administrator to refresh them.';
    case 'client_required':
      return 'Choose a client for this work, or leave the client blank to clock in without one.';
    case 'invalid_work_choice':
      return "One of those choices isn't on the list any more. Reload the list and choose again.";
    case 'category_required_for_task':
      return 'Choose a category before choosing a task.';
    case 'category_not_for_client':
      return "That category doesn't go with the client you chose. Internal work takes internal categories, and client work takes client categories.";
    case 'location_outside_site':
      return "You're not at your work site, so this clock-in wasn't saved. Clock in when you're on site, or record the time you worked for review.";
    case 'location_refused':
      return "Your employer needs your location to clock in. Allow location for this site in your browser settings and try again, or record the time you worked for review.";
    case 'location_unavailable':
      return "We couldn't get your location, so this clock-in wasn't saved. Step outside or turn on location services and try again, or record the time you worked for review.";
    case 'invalid_location':
      return 'Your location reading could not be used. Try clocking in again.';
    case 'location_rules_off':
      return 'Site location rules are off now. Choose another recovery source.';
    case 'resource_not_found':
      return 'Time clock is not turned on for this employer.';
    case 'employee_app_unavailable':
      return EMPLOYEE_APP_UNAVAILABLE_MESSAGE;
    default:
      return 'We could not save that clock action. Refresh your clock status and try again.';
  }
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
    const breakPart = result.breakEntry ? `${breakName(result.breakEntry)} ended and clocked out` : 'Clocked out';
    return result.replayed
      ? `Clock-out already saved at ${when}${durPart}${overnight}. No duplicate punch was created.`
      : `${breakPart} — saved at ${when}${durPart}${overnight}.`;
  }
  if (result.action === 'break_start' && result.breakEntry) {
    const label = breakName(result.breakEntry);
    const when = formatClockDateTime(result.breakEntry.startedAt, result.timezone);
    return result.replayed
      ? `${label} start already saved at ${when}. No duplicate break was created.`
      : `${label} started at ${when}.`;
  }
  if (result.action === 'break_end' && result.undone) {
    return result.replayed
      ? 'That break was already taken back.'
      : "Break taken back. You're on the clock, and it won't show as a break.";
  }
  if (result.action === 'break_end' && result.breakEntry) {
    const label = breakName(result.breakEntry);
    const dur = formatDuration(result.breakEntry.durationSeconds, true);
    const durPart = dur ? ` (${dur})` : '';
    const sentToManager = result.reviewExceptions.some((ref) => ref.exceptionType === 'long_break_review');
    const paidNote = sentToManager
      ? ' · paid for now. Your manager will check it'
      : result.breakEntry.paid ? ' · counted as paid work time' : ' · unpaid, so it is not counted as work time';
    return result.replayed
      ? `${label} end already saved${durPart}. No duplicate break was created.`
      : `${label} ended${durPart}${paidNote}.`;
  }
  if (result.action === 'record_exception' && result.exception) {
    const label = result.exception.exceptionType === 'meal_waiver'
      ? 'Skipped-lunch note'
      : 'Emergency long-day note';
    return result.replayed
      ? `${label} already saved.`
      : `${label} saved. Your manager will review it.`;
  }
  if (result.action === 'manual_recovery' && result.recovery?.entryKind === 'completed_work') {
    const duration = formatDuration(result.shift.workedSeconds);
    return result.replayed
      ? 'This work is already saved. No duplicate shift was created.'
      : `Completed work saved${duration ? ` (${duration})` : ''} and sent to your manager for approval.`;
  }
  if (result.action === 'manual_recovery' && result.recovery) {
    return result.replayed
      ? 'This time is already saved. No duplicate shift was created.'
      : `Missed time saved (${recoverySourceLabel(result.recovery.recoverySource)}) and sent to your manager for approval.`;
  }
  return 'Clock action saved.';
}

function pendingActionLabel(attempt: PendingClockAttempt): string {
  switch (attempt.action) {
    case 'clock_in': return 'clock in';
    case 'clock_out': return attempt.endActiveBreak ? 'end break & clock out' : 'clock out';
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
  return `We don't know if your previous ${label} saved before this page reloaded. Tap Retry to check safely without creating a duplicate punch.`;
}

/** Convert a local Guam date (YYYY-MM-DD) and time (HH:MM) to a Pacific/Guam ISO-8601 instant (+10:00). */
function guamLocalToIso(dateStr: string, timeStr: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(dateStr) || !/^\d{2}:\d{2}$/.test(timeStr)) return null;
  return `${dateStr}T${timeStr}:00+10:00`;
}

/** A lunch ended this soon after it started was most likely a mis-tap (W-B v3 mistake check). */
const SHORT_LUNCH_SECONDS = 120;
/** How long Undo stays on screen after the tap. */
const UNDO_OFFER_MS = 60_000;
/**
 * Undo after a break start takes the break back (the server voids it within 25 s of its start),
 * so that offer is shorter. Later, ending the break is the worker's own choice.
 */
const BREAK_START_UNDO_OFFER_MS = 20_000;

type UndoOffer =
  | { kind: 'end_break'; shiftId: string; breakId: string; label: string; expiresAt: number }
  | { kind: 'restart_lunch'; shiftId: string; choice: ClockBreakType | ClockBreakOption; label: string; durationSeconds: number; expiresAt: number };

/**
 * What Undo would take back after this saved punch, if anything. `requestStartedAt` is when the
 * request left: the server started the break after that, so a break-start offer counted from it
 * always closes before the server's own cutoff, however slow the answer was.
 */
function undoOfferFor(result: PhoneClockActionResult, requestStartedAt: number = Date.now()): UndoOffer | null {
  const brk = result.breakEntry;
  if (!brk) return null;
  const expiresAt = Date.now() + UNDO_OFFER_MS;
  if (result.action === 'break_start' && brk.status === 'active') {
    const breakUndoEndsAt = requestStartedAt + BREAK_START_UNDO_OFFER_MS;
    if (breakUndoEndsAt <= Date.now()) return null;
    return { kind: 'end_break', shiftId: result.shift.id, breakId: brk.id, label: breakName(brk), expiresAt: breakUndoEndsAt };
  }
  if (result.action === 'break_end' && brk.breakType === 'unpaid_meal' && brk.durationSeconds !== null && brk.durationSeconds <= SHORT_LUNCH_SECONDS) {
    const choice: ClockBreakType | ClockBreakOption = brk.companyBreakTypeId
      ? {
        id: brk.companyBreakTypeId, companyBreakTypeId: brk.companyBreakTypeId, builtInKey: null, name: breakName(brk),
        kind: brk.breakType, paid: false, expectedMinutes: null,
      }
      : brk.breakType;
    return { kind: 'restart_lunch', shiftId: result.shift.id, choice, label: breakName(brk), durationSeconds: brk.durationSeconds, expiresAt };
  }
  return null;
}

/** Counts a read or save the worker asked for while it runs, so a background read never lands over it. */
async function tracked<R>(counter: { current: number }, work: () => Promise<R>): Promise<R> {
  counter.current += 1;
  try {
    return await work();
  } finally {
    counter.current -= 1;
  }
}

/**
 * Parts of a clock read that the server works out from "now", so they move on every read. `segments`
 * appears only on `workCategory` (each segment's worked_seconds, the open one counting up); a real
 * category switch also adds to `workCategory.switches`, which still counts.
 */
const PER_READ_CLOCK_KEYS = new Set(['serverNow', 'observedAtMs', 'observedAtMonotonicMs', 'hoursAlerts', 'policySummary', 'segments']);

/**
 * What the clock says, without the parts that change on every read: the server time, the running
 * hours, each shift's policy summary (elapsed and workday worked seconds, meal-waiver worked
 * seconds, split-shift span), which the server fills from "now" on the open shift and every recent
 * one, and the work category's per-segment worked time. What's left changes only when a shift, break, correction, review, exception or recovery
 * does, so the cutoff notice recounts only then.
 */
function clockRevision(data: PhoneClockState): string {
  return JSON.stringify(data, (key, value: unknown) => (PER_READ_CLOCK_KEYS.has(key) ? undefined : value));
}

function useClockRevision(state: DataState<PhoneClockState>): string | undefined {
  const data = state.status === 'ready' ? state.data : null;
  return useMemo(() => (data ? clockRevision(data) : undefined), [data]);
}

/** How often an open clock reads its state again in the background, while visible. */
export const CLOCK_BACKGROUND_REFRESH_MS = 60_000;
/** Coming back to the app reads again only if the last read is at least this old. */
const CLOCK_REFOCUS_MIN_GAP_MS = 5_000;

function monotonicMs(): number {
  return monotonicNowMs() ?? Date.now();
}

/** A form field has focus: a background answer could reset what the worker is typing or picking. */
function fieldHasFocus(): boolean {
  const active = document.activeElement;
  return active instanceof HTMLElement && (active.matches('input, textarea, select') || active.isContentEditable);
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
  const [choicesNotice, setChoicesNotice] = useState<string | null>(null);
  const [reloadingChoices, setReloadingChoices] = useState(false);
  const [pendingRecord, setPendingRecord] = useState(() => enabled ? readPendingRecord(linkId) : null);
  const [recordSubmitting, setRecordSubmitting] = useState(false);
  const [recordRetryError, setRecordRetryError] = useState<string | null>(null);
  const [savedRecordKey, setSavedRecordKey] = useState<string | null>(null);
  /** What the last saved record was, so its form can confirm it in place. */
  const [savedRecordKind, setSavedRecordKind] = useState<'completed_work' | 'recovery' | 'exception' | null>(null);
  /** Opening a record's form again retires its last in-place confirmation. */
  const clearSavedRecordKind = useCallback(() => setSavedRecordKind(null), []);
  const [locating, setLocating] = useState(false);
  const [locationBlock, setLocationBlock] = useState<LocationBlockKind | null>(null);
  /** The mistake check (W-B v3): Undo right after a break start, or a lunch ended within two minutes. */
  const [undoOffer, setUndoOffer] = useState<UndoOffer | null>(null);
  /** Lunches reported as worked in this visit, so the row confirms in place until the next read. */
  const [lunchReports, setLunchReports] = useState<Record<string, 'sent'>>({});
  const lunchReportKeysRef = useRef<Record<string, string>>({});
  const activeLinkRef = useRef<string | null>(linkId);
  const recordSubmissionRef = useRef<PendingRecordAttempt | null>(null);
  const submissionRef = useRef<{ actionKey: string } | null>(null);
  const refreshSeqRef = useRef(0);
  /** Reads and saves the worker started that are still on their way (see `tracked`). */
  const userOpsRef = useRef(0);
  const locatingRef = useRef(false);
  activeLinkRef.current = enabled ? linkId : null;

  useEffect(() => {
    setPending(enabled ? readPendingAttempt(linkId) : null);
    setSubmitting(false);
    setSavedNotice(null);
    setErrorNotice(null);
    setChoicesNotice(null);
    setReloadingChoices(false);
    setPendingRecord(enabled ? readPendingRecord(linkId) : null);
    setRecordSubmitting(false);
    setRecordRetryError(null);
    setSavedRecordKey(null);
    setSavedRecordKind(null);
    setLocating(false);
    locatingRef.current = false;
    setLocationBlock(null);
    setUndoOffer(null);
    setLunchReports({});
    lunchReportKeysRef.current = {};
    activeLinkRef.current = enabled ? linkId : null;
    return () => {
      refreshSeqRef.current += 1;
      activeLinkRef.current = null;
      submissionRef.current = null;
      recordSubmissionRef.current = null;
    };
  }, [linkId, enabled]);

  // Undo is offered right after the tap, then steps aside (never a required step).
  useEffect(() => {
    if (!undoOffer) return undefined;
    const timer = window.setTimeout(() => setUndoOffer(null), Math.max(0, undoOffer.expiresAt - Date.now()));
    return () => window.clearTimeout(timer);
  }, [undoOffer]);

  // Only a newer status read supersedes reconciliation. A POST that fails
  // without writing must not discard the read for an earlier saved action.
  const refreshClock = useCallback(async (isStillCurrent: () => boolean) => tracked(userOpsRef, async () => {
    const refreshSeq = ++refreshSeqRef.current;
    try {
      const fresh = await api.clockStatus(linkId);
      if (isStillCurrent() && refreshSeqRef.current === refreshSeq) update(fresh);
    } catch (refreshError: unknown) {
      if (!isStillCurrent() || refreshSeqRef.current !== refreshSeq) return;
      if (isSessionError(refreshError)) {
        reportError(refreshError);
        return;
      }
      reload();
    }
  }), [api, linkId, reload, reportError, update]);

  // Reads the clock again in place; only a failed read falls back to a full reload.
  const refresh = useCallback(() => refreshClock(() => activeLinkRef.current === linkId), [linkId, refreshClock]);

  // Reads the clock again in place, for the client and task list. Unlike reload()
  // it never blanks the screen: the clock, the worker's current picks and any
  // pending punch stay as they are, and a failure is a note beside the list.
  const reloadChoices = useCallback(async (): Promise<void> => tracked(userOpsRef, async () => {
    const reloadSeq = ++refreshSeqRef.current;
    setReloadingChoices(true);
    setChoicesNotice(null);
    try {
      const fresh = await api.clockStatus(linkId);
      if (activeLinkRef.current === linkId && refreshSeqRef.current === reloadSeq) update(fresh);
    } catch (reloadError: unknown) {
      if (activeLinkRef.current !== linkId || refreshSeqRef.current !== reloadSeq) return;
      if (isSessionError(reloadError)) {
        reportError(reloadError);
        return;
      }
      setChoicesNotice(
        reloadError instanceof EmployeeApiError && reloadError.kind === 'offline'
          ? "You're offline, so the list couldn't be reloaded. You can still clock in with what's shown."
          : "The list couldn't be reloaded just now. You can still clock in with what's shown, or try again.",
      );
    } finally {
      if (activeLinkRef.current === linkId) setReloadingChoices(false);
    }
  }), [api, linkId, reportError, update]);

  // A category switch (p3.02): the confirmed category shows at once, then the
  // clock is read again to reconcile the rest. Resolves false when that read
  // failed, so the switcher can say what's shown may be out of date.
  const reconcileSwitch = useCallback(async (workCategory: ClockWorkCategory | null): Promise<boolean> => tracked(userOpsRef, async () => {
    if (workCategory && state.status === 'ready') update({ ...state.data, workCategory });
    const refreshSeq = ++refreshSeqRef.current;
    try {
      const fresh = await api.clockStatus(linkId);
      if (activeLinkRef.current === linkId && refreshSeqRef.current === refreshSeq) update(fresh);
      return true;
    } catch (refreshError: unknown) {
      if (activeLinkRef.current !== linkId || refreshSeqRef.current !== refreshSeq) return true;
      if (isSessionError(refreshError)) {
        reportError(refreshError);
        return true;
      }
      return false;
    }
  }), [api, linkId, reportError, state, update]);

  const applyOrRefresh = useCallback(async (
    result: PhoneClockActionResult,
    isStillCurrent: () => boolean,
  ) => {
    if (!isStillCurrent()) return;
    setSavedNotice(confirmationText(result));
    await refreshClock(isStillCurrent);
  }, [refreshClock]);

  const submitAttempt = useCallback(async (attempt: PendingClockAttempt) => tracked(userOpsRef, async () => {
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
    setUndoOffer(null);
    // A punch's confirmation belongs to the clock, never to a record's form.
    setSavedRecordKind(null);
    setLocationBlock(null);
    setPending(attempt);
    writePendingAttempt(linkId, attempt);
    const requestStartedAt = Date.now();

    try {
      let result: PhoneClockActionResult;
      if (attempt.action === 'clock_in') {
        const { siteId, workCategoryId, assignmentVersion } = attempt;
        const workChoice = siteId || workCategoryId || assignmentVersion != null
          ? { siteId, workCategoryId, assignmentVersion }
          : undefined;
        const practiceChoice = attempt.practiceClientId
          ? { clientId: attempt.practiceClientId, categoryId: attempt.practiceCategoryId, taskId: attempt.practiceTaskId }
          : undefined;
        // Without site location rules or practice choices the request is unchanged.
        result = practiceChoice || attempt.location
          ? await api.clockIn(linkId, attempt.actionKey, workChoice, practiceChoice, attempt.location)
          : await api.clockIn(linkId, attempt.actionKey, workChoice);
      } else if (attempt.action === 'clock_out') {
        result = attempt.endActiveBreak
          ? await api.clockOut(linkId, attempt.actionKey, attempt.shiftId, {
            breakId: attempt.breakId,
            ...(typeof attempt.fullyRelieved === 'boolean' ? { fullyRelieved: attempt.fullyRelieved } : {}),
          })
          : await api.clockOut(linkId, attempt.actionKey, attempt.shiftId);
      } else if (attempt.action === 'break_start') {
        result = await api.startBreak(linkId, attempt.actionKey, {
          breakType: attempt.breakType ?? 'paid_rest',
          ...(attempt.companyBreakTypeId ? { companyBreakTypeId: attempt.companyBreakTypeId } : {}),
          shiftId: attempt.shiftId,
        });
      } else {
        result = await api.endBreak(linkId, attempt.actionKey, {
          shiftId: attempt.shiftId,
          breakId: attempt.breakId,
          ...(typeof attempt.fullyRelieved === 'boolean' ? { fullyRelieved: attempt.fullyRelieved } : {}),
          ...(attempt.fromUndo ? { undo: true } : {}),
        });
      }

      if (!completionIsCurrent()) return;
      clearPending();
      notifyTimekeepingLiveChange(attempt.action);
      setUndoOffer(attempt.fromUndo || result.replayed ? null : undoOfferFor(result, requestStartedAt));
      await applyOrRefresh(result, () => activeLinkRef.current === linkId);
    } catch (error: unknown) {
      if (!completionIsCurrent()) return;
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      if (error instanceof EmployeeApiError && error.kind === 'employee_app_unavailable') {
        // Refused before anything is written, so the punch definitely did not
        // save. Keep the pending attempt so Retry stays duplicate-safe.
        setErrorNotice(`Your punch was not saved. ${EMPLOYEE_APP_UNAVAILABLE_MESSAGE} Tap Retry when it's back.`);
        return;
      }
      if (isRetryableClockError(error)) {
        setErrorNotice(
          error instanceof EmployeeApiError && error.kind === 'offline'
            ? "You're offline. We don't know if your punch saved. Tap Retry once connected to check without creating a duplicate punch."
            : "We don't know if your punch saved. Tap Retry to check safely without creating a duplicate punch.",
        );
        return;
      }
      clearPending();
      setLocationBlock(locationBlockKind(error));
      setErrorNotice(error instanceof EmployeeApiError ? conflictMessage(error) : 'We could not save that punch. Try again.');
      await refreshClock(() => activeLinkRef.current === linkId);
    } finally {
      if (isCurrent()) setSubmitting(false);
    }
  }), [api, applyOrRefresh, linkId, refreshClock, reportError]);

  const locationRules = state.status === 'ready' ? (state.data.locationRules ?? null) : null;

  // The only times the clock reads a location: a new clock-in tap, or a Retry
  // of one whose reading is missing or too old, while the rules are on.
  // locatingRef rejects a second tap in the same tick, before the state shows it.
  const readLocation = useCallback(async (): Promise<ClockLocationReading | null> => {
    const startedFor = linkId;
    locatingRef.current = true;
    setLocating(true);
    setErrorNotice(null);
    setSavedNotice(null);
    setSavedRecordKind(null);
    setLocationBlock(null);
    try {
      const reading = await requestPunchLocation();
      return activeLinkRef.current === startedFor ? reading : null;
    } finally {
      if (activeLinkRef.current === startedFor) {
        locatingRef.current = false;
        setLocating(false);
      }
    }
  }, [linkId]);

  const resubmitClockIn = useCallback(async (attempt: PendingClockAttempt) => {
    if (attempt.action !== 'clock_in') {
      void submitAttempt(attempt);
      return;
    }
    if (!needsLocation(locationRules, attempt.siteId ?? null)) {
      const sanitized: PendingClockAttempt = attempt.location || attempt.locationCapturedAt != null
        ? { ...attempt, location: null, locationCapturedAt: null }
        : attempt;
      void submitAttempt(sanitized);
      return;
    }
    if (locationIsFresh(attempt, Date.now())) {
      void submitAttempt(attempt);
      return;
    }
    const location = await readLocation();
    if (!location) return;
    void submitAttempt({ ...attempt, location, locationCapturedAt: Date.now() });
  }, [locationRules, readLocation, submitAttempt]);

  const clockIn = useCallback(async (
    choice?: { siteId: string; workCategoryId: string; assignmentVersion: number | null },
    practice?: { clientId: string; categoryId: string | null; taskId: string | null },
  ) => {
    if (locatingRef.current) return;
    const nextSiteId = choice?.siteId ?? null;
    const nextCategoryId = choice?.workCategoryId ?? null;
    const nextVersion = choice ? (choice.assignmentVersion ?? null) : null;
    const nextClientId = practice?.clientId ?? null;
    const nextPracticeCategoryId = practice?.categoryId ?? null;
    const nextTaskId = practice?.taskId ?? null;
    const matchesPending = pending?.action === 'clock_in'
      && (pending.siteId ?? null) === nextSiteId
      && (pending.workCategoryId ?? null) === nextCategoryId
      && (pending.assignmentVersion ?? null) === nextVersion
      && (pending.practiceClientId ?? null) === nextClientId
      && (pending.practiceCategoryId ?? null) === nextPracticeCategoryId
      && (pending.practiceTaskId ?? null) === nextTaskId;
    if (matchesPending) {
      await resubmitClockIn(pending);
      return;
    }
    let location: ClockLocationReading | null = null;
    if (needsLocation(locationRules, nextSiteId)) {
      location = await readLocation();
      if (!location) return;
    }
    void submitAttempt({
      action: 'clock_in',
      actionKey: createActionKey(),
      siteId: nextSiteId,
      workCategoryId: nextCategoryId,
      assignmentVersion: nextVersion,
      practiceClientId: nextClientId,
      practiceCategoryId: nextPracticeCategoryId,
      practiceTaskId: nextTaskId,
      location,
      locationCapturedAt: location ? Date.now() : null,
    });
  }, [locationRules, pending, readLocation, resubmitClockIn, submitAttempt]);

  const clockOut = useCallback((shiftId?: string | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'clock_out' && !pending.endActiveBreak
      && (pending.shiftId ?? null) === (shiftId ?? null)
      ? pending
      : { action: 'clock_out', actionKey: createActionKey(), shiftId: shiftId ?? null };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  // "End break & clock out": one request ends the open break at the clock-out
  // time and ends the shift, like the kiosk's Go home.
  const endBreakAndClockOut = useCallback((shiftId?: string | null, breakId?: string | null, fullyRelieved?: boolean | null) => {
    const attempt: PendingClockAttempt = pending?.action === 'clock_out' && pending.endActiveBreak === true
      && (pending.shiftId ?? null) === (shiftId ?? null)
      && (pending.breakId ?? null) === (breakId ?? null)
      && (pending.fullyRelieved ?? null) === (fullyRelieved ?? null)
      ? pending
      : {
        action: 'clock_out',
        actionKey: createActionKey(),
        shiftId: shiftId ?? null,
        breakId: breakId ?? null,
        endActiveBreak: true,
        ...(typeof fullyRelieved === 'boolean' ? { fullyRelieved } : {}),
      };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  /** A built-in kind, or one of the company's break options (W-B1), which also sends its id. */
  const startBreak = useCallback((choice: ClockBreakType | ClockBreakOption, shiftId?: string | null, fromUndo = false) => {
    const breakType = typeof choice === 'string' ? choice : choice.kind;
    const companyBreakTypeId = typeof choice === 'string' ? null : choice.companyBreakTypeId;
    const attempt: PendingClockAttempt = pending?.action === 'break_start'
      && pending.breakType === breakType
      && (pending.companyBreakTypeId ?? null) === (companyBreakTypeId ?? null)
      && (pending.shiftId ?? null) === (shiftId ?? null)
      ? pending
      : {
        action: 'break_start',
        actionKey: createActionKey(),
        breakType,
        ...(companyBreakTypeId ? { companyBreakTypeId } : {}),
        shiftId: shiftId ?? null,
        ...(fromUndo ? { fromUndo: true } : {}),
      };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  const endBreak = useCallback((shiftId?: string | null, breakId?: string | null, fullyRelieved?: boolean | null, fromUndo = false) => {
    // An ordinary end never reuses a pending Undo's key, and an Undo never reuses an ordinary end's:
    // the key carries the undo flag. A fresh key is safe either way. If the earlier request did land,
    // the server answers "not on break" with the current shift, and nothing is voided or ended twice.
    const attempt: PendingClockAttempt = pending?.action === 'break_end'
      && (pending.shiftId ?? null) === (shiftId ?? null)
      && (pending.breakId ?? null) === (breakId ?? null)
      && (pending.fullyRelieved ?? null) === (fullyRelieved ?? null)
      && (pending.fromUndo === true) === fromUndo
      ? pending
      : {
        action: 'break_end',
        actionKey: createActionKey(),
        shiftId: shiftId ?? null,
        breakId: breakId ?? null,
        ...(typeof fullyRelieved === 'boolean' ? { fullyRelieved } : {}),
        ...(fromUndo ? { fromUndo: true } : {}),
      };
    void submitAttempt(attempt);
  }, [pending, submitAttempt]);

  /**
   * Undo (W-B v3 mistake check). A break started by mistake is taken back: the server voids it
   * (status undone, as on the kiosk) so it never shows or counts as a break. A lunch ended by
   * mistake starts again as the same break.
   */
  const undo = useCallback(() => {
    const offer = undoOffer;
    if (!offer || submitting) return;
    setUndoOffer(null);
    // A phone browser can throttle the expiry timer: an Undo tapped after its window does nothing.
    if (Date.now() > offer.expiresAt) return;
    if (offer.kind === 'end_break') endBreak(offer.shiftId, offer.breakId, undefined, true);
    else startBreak(offer.choice, offer.shiftId, true);
  }, [endBreak, startBreak, submitting, undoOffer]);

  /** "I worked during lunch" (W-B): one key per lunch, so a retry files nothing twice. */
  const reportWorkedLunch = useCallback(async (breakId: string): Promise<{ ok: boolean; error?: string }> => tracked(userOpsRef, async () => {
    const key = lunchReportKeysRef.current[breakId] ?? createActionKey();
    lunchReportKeysRef.current[breakId] = key;
    const isCurrent = () => activeLinkRef.current === linkId;
    try {
      await api.reportWorkedLunch(linkId, key, { breakId });
      if (!isCurrent()) return { ok: true };
      setLunchReports((current) => ({ ...current, [breakId]: 'sent' }));
      notifyTimekeepingLiveChange('break_end');
      await refreshClock(isCurrent);
      return { ok: true };
    } catch (error: unknown) {
      if (isSessionError(error)) {
        if (isCurrent()) reportError(error);
        return { ok: false, error: 'Your session expired. Sign in again.' };
      }
      if (error instanceof EmployeeApiError && WORKED_LUNCH_CODES.has(error.kind)) {
        const sentence = typeof error.details?.error === 'string' && error.details.error ? error.details.error : null;
        return { ok: false, error: sentence ?? 'Ask your manager to mark this lunch paid.' };
      }
      if (isRetryableClockError(error)) {
        return { ok: false, error: "We don't know if that was sent. Tap it again: it won't be sent twice." };
      }
      return { ok: false, error: 'That was not sent. Ask your manager to mark this lunch paid.' };
    }
  }), [api, linkId, refreshClock, reportError]);

  const retryPending = useCallback(() => {
    if (!pending || locatingRef.current) return;
    void resubmitClockIn(pending);
  }, [pending, resubmitClockIn]);

  const submitRecord = useCallback(async (attempt: PendingRecordAttempt): Promise<{ ok: boolean; error?: string }> => tracked(userOpsRef, async () => {
    if (recordSubmissionRef.current) return { ok: false, error: 'A time record is already saving.' };
    recordSubmissionRef.current = attempt;
    setRecordSubmitting(true);
    setPendingRecord(attempt);
    setRecordRetryError(null);
    setSavedNotice(null);
    setSavedRecordKind(null);
    writePendingRecord(linkId, attempt);

    const isCurrent = () => activeLinkRef.current === linkId && recordSubmissionRef.current === attempt;
    const clearAttempt = () => {
      if (readPendingRecord(linkId)?.actionKey === attempt.actionKey) writePendingRecord(linkId, null);
      if (isCurrent()) setPendingRecord(null);
    };

    try {
      const result = attempt.action === 'recovery'
        ? await api.recoverClockTime(linkId, attempt.actionKey, attempt.payload)
        : await api.recordClockException(linkId, attempt.actionKey, attempt.payload);
      clearAttempt();
      if (isCurrent()) {
        setSavedRecordKind(attempt.action === 'exception'
          ? 'exception'
          : attempt.payload.recoveryKind === 'completed_work' ? 'completed_work' : 'recovery');
        setSavedRecordKey(attempt.actionKey);
        await applyOrRefresh(result, isCurrent);
      }
      return { ok: true };
    } catch (error: unknown) {
      if (isSessionError(error)) {
        if (isCurrent()) reportError(error);
        return { ok: false, error: 'Your session expired. Sign in again.' };
      }
      if (error instanceof EmployeeApiError && error.kind === 'employee_app_unavailable') {
        return { ok: false, error: `This record was not saved. ${EMPLOYEE_APP_UNAVAILABLE_MESSAGE} Tap Retry when it's back.` };
      }
      if (isRetryableClockError(error)) {
        return { ok: false, error: "We don't know if this record saved. Tap Retry to send the same request safely." };
      }
      clearAttempt();
      if (attempt.action === 'recovery' && error instanceof EmployeeApiError &&
        (error.kind === 'break_mismatch' || error.kind === 'no_active_break' ||
          error.kind === 'active_break_end_required' || error.kind === 'shift_already_completed' ||
          error.kind === 'shift_mismatch' || error.kind === 'inconsistent_active_break' ||
          error.kind === 'assignment_changed' || error.kind === 'site_not_assigned' ||
          error.kind === 'site_archived' || error.kind === 'work_category_not_assigned' ||
          error.kind === 'work_category_archived' || error.kind === 'no_active_assignment' ||
          error.kind === 'no_assignment_at_time' || error.kind === 'invalid_assignment_version')) {
        await refreshClock(isCurrent);
      }
      return { ok: false, error: error instanceof EmployeeApiError ? conflictMessage(error) : 'Could not save this time record.' };
    } finally {
      if (isCurrent()) {
        recordSubmissionRef.current = null;
        setRecordSubmitting(false);
      }
    }
  }), [api, applyOrRefresh, linkId, refreshClock, reportError]);

  const recordException = (payload: ExceptionInput) =>
    submitRecord({ action: 'exception', actionKey: createActionKey(), payload });
  const recoverTime = (payload: RecoveryInput) =>
    submitRecord({ action: 'recovery', actionKey: createActionKey(), payload });
  const retryRecord = async (): Promise<void> => {
    if (!pendingRecord) return;
    const result = await submitRecord(pendingRecord);
    if (activeLinkRef.current === linkId && !result.ok) setRecordRetryError(result.error ?? null);
  };

  // A quiet read now and then, so a manager's fix or a kiosk punch shows without reopening.
  // It never competes with the worker: it waits while a punch, save or read they started is on its
  // way, while a field has focus, or while the screen is loading, and its answer is dropped if any
  // of that started meanwhile. It only ever replaces what's shown; a failure changes nothing.
  const idleRef = useRef(false);
  useEffect(() => {
    idleRef.current = !submitting && !recordSubmitting && !locating && pending === null && state.status === 'ready';
  });
  const stateData = state.status === 'ready' ? state.data : null;
  const lastReadAtRef = useRef(monotonicMs());
  // Every answer on screen, however it was read, counts as a read for the refocus throttle.
  useEffect(() => { if (stateData) lastReadAtRef.current = monotonicMs(); }, [stateData]);
  useEffect(() => {
    if (!enabled) return undefined;
    let timer: ReturnType<typeof setTimeout> | null = null;
    let inFlight: AbortController | null = null;
    const quiet = () => idleRef.current && userOpsRef.current === 0 && !locatingRef.current
      && !fieldHasFocus() && document.visibilityState === 'visible' && activeLinkRef.current === linkId;
    const schedule = () => {
      if (timer !== null) clearTimeout(timer);
      timer = null;
      if (document.visibilityState !== 'visible') return;
      timer = setTimeout(() => { void quietRead(); }, CLOCK_BACKGROUND_REFRESH_MS);
    };
    const quietRead = async () => {
      // One at a time: the next one is scheduled once this one settles.
      if (inFlight) return;
      if (!quiet()) {
        schedule();
        return;
      }
      const controller = new AbortController();
      inFlight = controller;
      lastReadAtRef.current = monotonicMs();
      const seqAtStart = refreshSeqRef.current;
      try {
        const fresh = await api.clockStatus(linkId, controller.signal);
        // Checked again now: anything the worker started meanwhile wins, and a field being filled in
        // is left alone (the next read brings the change).
        if (!controller.signal.aborted && refreshSeqRef.current === seqAtStart && quiet()) update(fresh);
      } catch (readError: unknown) {
        if (!controller.signal.aborted && activeLinkRef.current === linkId && isSessionError(readError)) reportError(readError);
      } finally {
        if (inFlight === controller) inFlight = null;
        if (!controller.signal.aborted) schedule();
      }
    };
    const onReturn = () => {
      if (document.visibilityState !== 'visible') {
        schedule();
        return;
      }
      if (monotonicMs() - lastReadAtRef.current >= CLOCK_REFOCUS_MIN_GAP_MS) void quietRead();
      else schedule();
    };
    schedule();
    document.addEventListener('visibilitychange', onReturn);
    window.addEventListener('focus', onReturn);
    return () => {
      if (timer !== null) clearTimeout(timer);
      inFlight?.abort();
      document.removeEventListener('visibilitychange', onReturn);
      window.removeEventListener('focus', onReturn);
    };
  }, [api, enabled, linkId, reportError, update]);

  const trackUserWork = useCallback(<R,>(work: () => Promise<R>): Promise<R> => tracked(userOpsRef, work), []);

  return {
    enabled,
    linkId,
    isViewOnly,
    trackUserWork,
    state,
    reload,
    refresh,
    reloadChoices,
    reconcileSwitch,
    choicesNotice,
    reloadingChoices,
    pending,
    submitting,
    locating,
    locationBlock,
    locationRules,
    savedNotice,
    errorNotice,
    clockIn,
    clockOut,
    endBreakAndClockOut,
    startBreak,
    endBreak,
    undoOffer,
    undo,
    lunchReports,
    reportWorkedLunch,
    retryPending,
    pendingRecord,
    recordSubmitting,
    recordRetryError,
    savedRecordKey,
    savedRecordKind,
    clearSavedRecordKind,
    retryRecord,
    recordException,
    recoverTime,
  };
}

/** What the shift was recorded under, with a note when Tax has since archived or merged it. The recorded names never change. */
function PracticeChoiceLine({ choice }: { choice: ClockPracticeChoice }): ReactElement {
  const parts = [
    { name: choice.clientName, status: choice.clientStatus },
    ...(choice.categoryName ? [{ name: choice.categoryName, status: choice.categoryStatus }] : []),
    ...(choice.taskName ? [{ name: choice.taskName, status: choice.taskStatus }] : []),
  ];
  const retired = parts.some((part) => part.status !== null && part.status !== 'active');
  return (
    <p className="text-sm text-neutral-700" data-testid="practice-choice-line">
      {parts.map((part) => part.name).join(' · ')}
      {retired && <span className="emp-hint"> · Since archived or merged. This shift keeps what you chose.</span>}
    </p>
  );
}

function BreakTotalsLine({ shift }: { shift: ClockShift }): ReactElement | null {
  const breakParts: string[] = [];
  const { correction, breakTotals } = shift;
  const { paidRestSeconds, onDutyMealSeconds } = breakTotals;
  // A total can cover several company breaks. Only name it when they agree.
  function summaryName(kind: ClockBreakType): string {
    const names = new Set(shift.breaks
      .filter((brk) => brk.status === 'completed' && brk.breakType === kind
        && (kind !== 'unpaid_meal' || brk.qualifyingUnpaidMeal))
      .map(breakName));
    if (names.size > 1) return 'Breaks';
    const [name] = names;
    return name ?? breakTypeLabel(kind);
  }

  // A changed paid total no longer has a reliable breakdown by kind.
  if (correction && correction.paidBreakSeconds !== paidRestSeconds + onDutyMealSeconds) {
    if (correction.paidBreakSeconds > 0) breakParts.push(`Paid breaks ${formatDuration(correction.paidBreakSeconds, true)}`);
  } else {
    if (paidRestSeconds > 0) breakParts.push(`${summaryName('paid_rest')} ${formatDuration(paidRestSeconds, true)} (paid)`);
    if (onDutyMealSeconds > 0) breakParts.push(`${summaryName('on_duty_meal')} ${formatDuration(onDutyMealSeconds, true)} (paid)`);
  }
  const unpaid = correction?.unpaidBreakSeconds ?? breakTotals.unpaidBreakSeconds;
  if (unpaid > 0) {
    const name = summaryName('unpaid_meal');
    const label = name === 'Lunch' ? 'Unpaid lunch' : `${name} (unpaid)`;
    breakParts.push(`${label} ${formatDuration(unpaid, true)}`);
  }
  if (breakParts.length === 0) return null;
  return <p className="mt-1 text-sm font-medium text-neutral-800" data-testid="shift-break-totals">{breakParts.join(' · ')}</p>;
}

/** The most recent shift's site and category, if that pair is still assigned. */
function lastUsedWorkChoice(
  recentShifts: ClockShift[] | undefined,
  choices: { allowedSites: Array<{ id: string; isPrimary?: boolean }>; allowedWorkCategories: Array<{ id: string }> } | undefined,
): { siteId: string; workCategoryId: string } | null {
  if (!recentShifts || !choices?.allowedSites.length || !choices.allowedWorkCategories.length) return null;
  const latest = [...recentShifts]
    .filter(hasJob)
    .sort((a, b) => Date.parse(b.clockedInAt) - Date.parse(a.clockedInAt))[0];
  if (!latest) return null;
  // A shift that switched work ended on its last switch, not on its clock-in job.
  const lastSwitch = latest.workCategorySwitches?.at(-1);
  const siteId = latest.workChoice?.siteId ?? startingSite(choices.allowedSites)?.id;
  const workCategoryId = lastSwitch ? lastSwitch.toWorkCategoryId : latest.workChoice?.workCategoryId;
  const site = choices.allowedSites.find((candidate) => candidate.id === siteId);
  const category = choices.allowedWorkCategories.find((candidate) => candidate.id === workCategoryId);
  return site && category ? { siteId: site.id, workCategoryId: category.id } : null;
}

function hasJob(shift: ClockShift): boolean {
  return Boolean(shift.workChoice) || (shift.workCategorySwitches?.length ?? 0) > 0;
}

/** The worker's only site, or else their primary one. */
function startingSite<T extends { isPrimary?: boolean }>(sites: T[]): T | undefined {
  return sites.length === 1 ? sites[0] : sites.find((candidate) => candidate.isPrimary);
}

/**
 * Where a worker with no usable last job starts: their only site, or else
 * their primary one, and their only work category when there is just one.
 * A worker whose latest shift was clocked in with no job chose that, so they
 * keep starting blank. Time added afterwards says nothing about how they clock
 * in, so it doesn't count as that choice.
 */
function defaultWorkStart(
  recentShifts: ClockShift[] | undefined,
  choices: { allowedSites: Array<{ id: string; isPrimary?: boolean }>; allowedWorkCategories: Array<{ id: string }> },
): { siteId: string | null; workCategoryId: string | null } {
  const latest = [...(recentShifts ?? [])]
    .filter((shift) => hasJob(shift) || shift.entrySource !== 'manual_recovery')
    .sort((a, b) => Date.parse(b.clockedInAt) - Date.parse(a.clockedInAt))[0];
  if (latest && !hasJob(latest)) return { siteId: null, workCategoryId: null };
  const site = startingSite(choices.allowedSites);
  const categories = choices.allowedWorkCategories;
  return {
    siteId: site?.id ?? null,
    workCategoryId: site && categories.length === 1 ? categories[0].id : null,
  };
}

function StopCheckPanel({
  check,
  headingRef,
  onConfirm,
  onCancel,
  onStoppedEarlier,
}: {
  check: StopCheck;
  headingRef: RefObject<HTMLParagraphElement | null>;
  onConfirm: () => void;
  onCancel: () => void;
  onStoppedEarlier?: () => void;
}): ReactElement {
  const long = check.elapsedSeconds > LONG_SHIFT_SECONDS;
  const short = !long && check.workedSeconds < SHORT_SHIFT_SECONDS;
  const headline = long
    ? `This shift has been open ${formatTimer(check.elapsedSeconds)}.`
    : short
      ? `You've worked ${formatTimer(check.workedSeconds)} on this shift.`
      : check.endBreak ? `End your ${check.lunch ? 'lunch' : 'break'} and clock out now?` : 'Clock out now?';
  const detail = long
    ? 'If you stopped earlier, record the time you actually stopped.'
    : short
      ? 'That is under an hour. Clock out now only if you meant to.'
      : `You've worked ${formatTimer(check.workedSeconds)} on this shift.`;
  // Only an unusual length is a warning; the everyday check stays calm.
  const tone = long || short ? 'border-amber-300 bg-amber-50' : 'border-neutral-200 bg-white';
  // Escape answers "Keep working", the way tapping outside does.
  useEffect(() => {
    const onKey = (event: KeyboardEvent): void => {
      if (event.key === 'Escape') onCancel();
    };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [onCancel]);
  // A sheet over the whole screen, above the phone's bottom menu, so all three
  // answers are on screen the moment Clock out is tapped (Dec 19 QA #2).
  return (
    <div
      className="emp-dialog-backdrop"
      data-testid="clock-stop-check-backdrop"
      onClick={(event) => { if (event.target === event.currentTarget) onCancel(); }}
    >
    <div
      role="alertdialog"
      aria-modal="true"
      aria-labelledby="clock-stop-check-heading"
      aria-describedby="clock-stop-check-detail"
      className={`emp-dialog emp-stop-check border ${tone}`}
      data-testid="clock-stop-check"
      data-check-kind={long ? 'long' : short ? 'short' : 'normal'}
    >
      <p id="clock-stop-check-heading" ref={headingRef} tabIndex={-1} className="font-semibold text-neutral-900 outline-none">
        {headline}
      </p>
      <p id="clock-stop-check-detail" className="text-sm text-neutral-800">{detail}</p>
      <EmpButton block onClick={onConfirm}>
        <LogOut aria-hidden="true" className="size-5" />
        {check.endBreak ? `End ${check.lunch ? 'lunch' : 'break'} & clock out now` : 'Clock out now'}
      </EmpButton>
      {onStoppedEarlier ? (
        <EmpButton variant="secondary" block onClick={onStoppedEarlier}>
          <History aria-hidden="true" className="size-5" />
          I stopped earlier
        </EmpButton>
      ) : (
        <Link to="/clock?recover=missed_clock_out" className="emp-btn emp-btn-secondary emp-btn-block" onClick={focusHeadingOnNextScreen}>
          <History aria-hidden="true" className="size-5" />
          I stopped earlier
        </Link>
      )}
      <EmpButton variant="secondary" block onClick={onCancel}>
        {check.endBreak ? `Stay on ${check.lunch ? 'lunch' : 'break'}` : 'Keep working'}
      </EmpButton>
    </div>
    </div>
  );
}

/** Up to this many assigned work categories show as quick-tap chips; more fall back to a list. */
const MAX_WORK_CHIPS = 6;

interface StopCheck {
  endBreak: boolean;
  /** The break the clock-out also ends is a lunch, so the check says Lunch. */
  lunch?: boolean;
  workedSeconds: number;
  elapsedSeconds: number;
}

/** "Lunch · unpaid", "Short break · paid", or a company break's own name with its pay (W-B v3). */
function breakButtonLabel(option: ClockBreakOption): string {
  const pay = option.kind === 'unpaid_meal' ? 'unpaid' : 'paid';
  return `${option.name} · ${pay}`;
}

/** The one hint line under the break buttons: lengths and what counts as paid. */
function breakOptionsHint(options: ClockBreakOption[], asksMealRelief: boolean): string {
  return options.map((option) => {
    if (option.kind === 'unpaid_meal') {
      return asksMealRelief ? `${option.name}: unpaid if you're off duty the whole time.` : `${option.name}: unpaid.`;
    }
    if (option.kind === 'on_duty_meal') return `${option.name}: paid, you stay on duty.`;
    return option.expectedMinutes ? `${option.name}: ${option.expectedMinutes} min.` : `${option.name}: paid.`;
  }).join(' ');
}

/** "45 seconds" or "2 min", for the short-lunch Undo line. */
function formatShortSeconds(seconds: number): string {
  if (seconds < 60) return `${Math.max(1, Math.round(seconds))} seconds`;
  return `${Math.round(seconds / 60)} min`;
}

function ClockActionControls({
  clock,
  showHistoryLink,
  onRecoverLocation,
  onStoppedEarlier,
}: {
  clock: ReturnType<typeof usePhoneClock>;
  showHistoryLink: boolean;
  /** On the clock screen, opens recovery in place; elsewhere a link goes there. */
  onRecoverLocation?: () => void;
  /** On the clock screen, opens the missed clock-out form in place; elsewhere a link goes there. */
  onStoppedEarlier?: () => void;
}): ReactElement {
  const {
    state, reload, reloadChoices, choicesNotice, reloadingChoices, isViewOnly, pending, submitting: saving, locating, locationBlock, locationRules, savedNotice, errorNotice,
    clockIn, clockOut, endBreakAndClockOut, startBreak, endBreak, retryPending, undoOffer, undo,
  } = clock;
  const contractor = useContractor();
  const words = useWorkerWords();
  const submitting = saving || locating;
  const [mealFullyRelieved, setMealFullyRelieved] = useState(false);
  const [stopCheck, setStopCheck] = useState<StopCheck | null>(null);
  const stopCheckHeadingRef = useRef<HTMLParagraphElement | null>(null);

  const activeBreakId = state.status === 'ready' ? (state.data.activeShift?.activeBreak?.id ?? null) : null;
  const activeShiftKey = state.status === 'ready' ? `${state.data.status}:${state.data.activeShift?.id ?? ''}` : '';
  useEffect(() => {
    setMealFullyRelieved(false);
  }, [activeBreakId]);
  // A check asked about one shift state never confirms a different one.
  useEffect(() => {
    setStopCheck(null);
  }, [activeShiftKey, activeBreakId]);
  // Keep working (or Escape) hands focus back to the button that asked.
  const clockOutButtonRef = useRef<HTMLButtonElement | null>(null);
  const returnFocusToClockOut = useRef(false);
  const cancelStopCheck = useCallback(() => {
    returnFocusToClockOut.current = true;
    setStopCheck(null);
  }, []);
  useEffect(() => {
    if (stopCheck) {
      stopCheckHeadingRef.current?.focus();
    } else if (returnFocusToClockOut.current) {
      returnFocusToClockOut.current = false;
      clockOutButtonRef.current?.focus();
    }
  }, [stopCheck]);
  // On a phone the message lands under the tabs, so a refused punch looked like
  // a button that did nothing (retest, M3). Bring it into view.
  const errorRef = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    const message = errorRef.current;
    if (!errorNotice || submitting || !message) return;
    // On a slow connection they may already be typing in another form on the page: leave them there.
    const focused = document.activeElement;
    if (focused?.matches('input, select, textarea') && !message.parentElement?.contains(focused)) return;
    message.scrollIntoView?.({ block: 'nearest' });
  }, [errorNotice, submitting]);

  const [selectedSiteId, setSelectedSiteId] = useState('');
  const [selectedWorkCategoryId, setSelectedWorkCategoryId] = useState('');
  const [selectedClientId, setSelectedClientId] = useState('');
  const [selectedPracticeCategoryId, setSelectedPracticeCategoryId] = useState('');
  const [selectedTaskId, setSelectedTaskId] = useState('');

  const practice = state.status === 'ready' ? state.data.practiceChoices ?? null : null;
  const selectedClient = practice?.clients.find((client) => client.id === selectedClientId) ?? null;
  const practiceCategories = useMemo(
    () => (practice && selectedClient ? practice.categories.filter((category) => category.internal === selectedClient.internal) : []),
    [practice, selectedClient],
  );
  const practiceTasks = useMemo(
    () => (practice ? practice.tasks.filter((task) => task.categoryId === selectedPracticeCategoryId) : []),
    [practice, selectedPracticeCategoryId],
  );
  // A refreshed list can drop what was chosen (Tax archived or merged it): clear it rather than send a stale pick.
  useEffect(() => {
    if (!practice) {
      setSelectedClientId('');
      return;
    }
    if (selectedClientId && !practice.clients.some((client) => client.id === selectedClientId)) setSelectedClientId('');
  }, [practice, selectedClientId]);
  useEffect(() => {
    if (selectedPracticeCategoryId && !practiceCategories.some((category) => category.id === selectedPracticeCategoryId)) setSelectedPracticeCategoryId('');
  }, [practiceCategories, selectedPracticeCategoryId]);
  useEffect(() => {
    if (selectedTaskId && !practiceTasks.some((task) => task.id === selectedTaskId)) setSelectedTaskId('');
  }, [practiceTasks, selectedTaskId]);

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

  // The last job the worker clocked in under, only while it is still one of
  // their assigned site and category pairs.
  const recentShifts = state.status === 'ready' ? state.data.recentShifts : undefined;
  const lastUsedJob = useMemo(() => lastUsedWorkChoice(recentShifts, readyWorkChoices), [recentShifts, readyWorkChoices]);
  const clockStatus = state.status === 'ready' ? state.data.status : null;
  const seededJobRef = useRef(false);
  const [seededJob, setSeededJob] = useState(false);
  // Opened with a site and a job already picked: Clock in comes first and the pickers sit under it,
  // so the button shows without scrolling on a phone. Decided once, so changing a pick never moves it (UI-07).
  const [openedWithJob, setOpenedWithJob] = useState(false);
  // Before the page paints, so the pickers and the button start where they stay.
  useLayoutEffect(() => {
    if (clockStatus !== 'clocked_out') {
      seededJobRef.current = false;
      setSeededJob(false);
      setOpenedWithJob(false);
      return;
    }
    if (seededJobRef.current || !hasChoices || !readyWorkChoices) return;
    seededJobRef.current = true;
    if (lastUsedJob) {
      setSelectedSiteId(lastUsedJob.siteId);
      setSelectedWorkCategoryId(lastUsedJob.workCategoryId);
      setSeededJob(true);
      setOpenedWithJob(true);
      return;
    }
    const start = defaultWorkStart(recentShifts, readyWorkChoices);
    if (start.siteId) setSelectedSiteId(start.siteId);
    if (start.workCategoryId) setSelectedWorkCategoryId(start.workCategoryId);
    setOpenedWithJob(Boolean(start.siteId && start.workCategoryId));
  }, [clockStatus, hasChoices, lastUsedJob, recentShifts, readyWorkChoices]);

  if (state.status === 'loading') return <SkeletonRows rows={2} label="Loading your time clock" />;
  if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="your time clock" />;

  const data = state.data;
  const active = data.activeShift;
  const chip = statusChip(data.status, active);
  const activeBreak = active?.activeBreak ?? null;
  // W-B1: the company's breaks (lunch only by default) and whether the after-lunch question is asked.
  const breakOptions = data.breakOptions ?? builtInBreakOptions(data.breakTypes ?? ['unpaid_meal'], data);
  const asksMealRelief = data.mealReliefQuestion === true;
  const canSubmit = data.canClock && !isViewOnly;
  const allowedSites = data.workChoices?.allowedSites ?? [];
  const allowedCategories = data.workChoices?.allowedWorkCategories ?? [];
  const partialChoice = hasChoices && ((selectedSiteId !== '') !== (selectedWorkCategoryId !== ''));
  const showCategoryChips = allowedCategories.length > 0 && allowedCategories.length <= MAX_WORK_CHIPS;
  const showingLastUsed = seededJob && lastUsedJob !== null
    && selectedSiteId === lastUsedJob.siteId && selectedWorkCategoryId === lastUsedJob.workCategoryId;

  // A category chip pairs itself with a site when there is an obvious one, so
  // the usual clock-in is the chip and then Clock in.
  const pickCategoryChip = (categoryId: string): void => {
    if (selectedWorkCategoryId === categoryId) {
      setSelectedWorkCategoryId('');
      return;
    }
    setSelectedWorkCategoryId(categoryId);
    if (selectedSiteId === '') {
      const obvious = allowedSites.length === 1
        ? allowedSites[0]
        : allowedSites.find((site) => site.id === lastUsedJob?.siteId) ?? allowedSites.find((site) => site.isPrimary);
      if (obvious) setSelectedSiteId(obvious.id);
    }
  };

  // Every clock-out asks once (the phone has no Undo), so a stray tap never
  // ends a shift. Very short or very long shifts word it as a warning (AIRE's
  // accidental-stop check); each offers a way to record an earlier real stop.
  const requestClockOut = (endBreakToo: boolean): void => {
    if (!active) return;
    const times = shiftTimesAt(active, serverNowMs(data));
    setStopCheck({
      endBreak: endBreakToo, lunch: endBreakToo && activeBreak?.breakType === 'unpaid_meal',
      workedSeconds: times.workedSeconds, elapsedSeconds: times.elapsedSeconds,
    });
  };
  // The meal relief answer is read when the clock-out is sent, never from
  // when the check opened: the checkbox stays editable above the check.
  const submitClockOut = (check: { endBreak: boolean }): void => {
    if (!active) return;
    setStopCheck(null);
    if (check.endBreak) {
      // With the question off no answer is sent, so the company's lunch policy applies (W-B1).
      const fullyRelieved = activeBreak?.breakType === 'unpaid_meal' && asksMealRelief ? mealFullyRelieved : undefined;
      endBreakAndClockOut(active.id, activeBreak?.id, fullyRelieved);
    } else {
      clockOut(active.id);
    }
  };
  // "I stopped earlier" closes the check before opening the missed clock-out.
  const stoppedEarlier = onStoppedEarlier
    ? (): void => {
      setStopCheck(null);
      onStoppedEarlier();
    }
    : undefined;

  const pickedSite = allowedSites.find((site) => site.id === selectedSiteId);
  const pickedJob = allowedCategories.find((category) => category.id === selectedWorkCategoryId);
  const workPickers = canSubmit && data.status === 'clocked_out' && hasChoices ? (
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
      {showCategoryChips ? (
        <div className="text-sm">
          <span className="emp-label-quiet mb-1 block" id="clock-work-chips-label">Job (optional)</span>
          <div className="emp-work-chips" role="group" aria-labelledby="clock-work-chips-label" data-testid="clock-work-chips">
            {allowedCategories.map((category) => (
              <button
                key={category.id}
                type="button"
                className="emp-work-chip"
                aria-pressed={selectedWorkCategoryId === category.id}
                disabled={submitting}
                onClick={() => pickCategoryChip(category.id)}
              >
                {category.name}
              </button>
            ))}
          </div>
        </div>
      ) : (
        <label className="block text-sm">
          <span className="emp-label-quiet mb-1 block">Job (optional)</span>
          <select
            aria-label="Job"
            className="emp-input w-full"
            disabled={submitting}
            value={selectedWorkCategoryId}
            onChange={(event) => setSelectedWorkCategoryId(event.target.value)}
          >
            <option value="">No job selected</option>
            {allowedCategories.map((category) => (
              <option key={category.id} value={category.id}>
                {category.name}
              </option>
            ))}
          </select>
        </label>
      )}
      {showingLastUsed && (
        <p className="emp-hint" data-testid="clock-last-used-job">Your last job is picked. Tap another to change it.</p>
      )}
      {partialChoice && (
        <p className="emp-hint" data-testid="clock-partial-choice">
          {selectedSiteId ? 'Pick a job too, or set Site to No site selected to clock in without one.' : 'Choose both a site and a job, or leave both blank.'}
        </p>
      )}
    </div>
  ) : null;

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Chip tone={chip.tone} data-testid="clock-status-chip">{chip.label}</Chip>
        <LiveClockTime timezone={data.timezone} serverNow={data.serverNow} observedAtMs={data.observedAtMs} />
      </div>

      {active ? (
        <div className="space-y-1">
          <WorkedTimer shift={active} clock={data} />
          <p className="font-semibold text-neutral-900">
            Started {formatClockDateTime(active.clockedInAt, active.timezone)}
          </p>
          <p className="emp-hint">
            Shift date: {shortDate(active.clockInWorkDate)}
            {data.localDate > active.clockInWorkDate ? ' · Continues past midnight' : ''}
          </p>
          {active.workChoice && (
            <p className="text-sm text-neutral-700">
              {active.workChoice.siteName} · {data.workCategory?.current?.name ?? active.workChoice.workCategoryName}
            </p>
          )}
          {!active.workChoice && data.workCategory?.current && (
            <p className="text-sm text-neutral-700">{data.workCategory.current.name}</p>
          )}
          {active.practiceChoice && <PracticeChoiceLine choice={active.practiceChoice} />}
          {activeBreak && (
            <p className="text-sm font-medium text-amber-800" data-testid="clock-active-break">
              {breakName(activeBreak)} started at {formatClockTime(activeBreak.startedAt, activeBreak.timezone)}
              {activeBreak.breakType !== 'unpaid_meal'
                ? ' (paid)'
                : asksMealRelief
                  ? ` · Unpaid only if you do no work for the entire break${lunchMinimumPhrase(activeBreak, ' and it lasts at least')}.`
                  : lunchMinimumMinutes(activeBreak) > 0
                    ? ` · Unpaid · ${lunchMinimumMinutes(activeBreak)}+ min. A shorter lunch counts as paid.`
                    : ' · Unpaid.'}
            </p>
          )}
          <BreakTotalsLine shift={active} />
        </div>
      ) : !canSubmit && (
        <p className="text-neutral-700">No active shift right now.</p>
      )}

      {data.status === 'clocked_out' && data.scheduleWindow && (
        <ScheduleWindowNote window={contractor ? { ...data.scheduleWindow, message: contractorWording(data.scheduleWindow.message) } : data.scheduleWindow} />
      )}
      {!openedWithJob && workPickers}

      {canSubmit && data.status === 'clocked_out' && practice && practice.clients.length > 0 && (
        <div className="space-y-2" data-testid="practice-choices">
          <label className="block text-sm">
            <span className="emp-label-quiet mb-1 block">Client (optional)</span>
            <select
              aria-label="Client"
              className="emp-input w-full"
              disabled={submitting}
              value={selectedClientId}
              onChange={(event) => {
                setSelectedClientId(event.target.value);
                setSelectedPracticeCategoryId('');
                setSelectedTaskId('');
              }}
            >
              <option value="">No client selected</option>
              {practice.clients.map((client) => (
                <option key={client.id} value={client.id}>{client.name}</option>
              ))}
            </select>
          </label>
          {selectedClient && (
            <label className="block text-sm">
              <span className="emp-label-quiet mb-1 block">Category (optional)</span>
              <select
                aria-label="Client category"
                className="emp-input w-full"
                disabled={submitting}
                value={selectedPracticeCategoryId}
                onChange={(event) => {
                  setSelectedPracticeCategoryId(event.target.value);
                  setSelectedTaskId('');
                }}
              >
                <option value="">No category selected</option>
                {practiceCategories.map((category) => (
                  <option key={category.id} value={category.id}>{category.name}</option>
                ))}
              </select>
            </label>
          )}
          {selectedPracticeCategoryId && practiceTasks.length > 0 && (
            <label className="block text-sm">
              <span className="emp-label-quiet mb-1 block">Task (optional)</span>
              <select
                aria-label="Task"
                className="emp-input w-full"
                disabled={submitting}
                value={selectedTaskId}
                onChange={(event) => setSelectedTaskId(event.target.value)}
              >
                <option value="">No task selected</option>
                {practiceTasks.map((task) => (
                  <option key={task.id} value={task.id}>{task.name}</option>
                ))}
              </select>
            </label>
          )}
          <div className="flex flex-wrap items-center gap-2">
            <EmpButton variant="secondary" size="sm" disabled={submitting || reloadingChoices} onClick={() => { void reloadChoices(); }}>
              <RefreshCw aria-hidden="true" className={`size-4${reloadingChoices ? ' animate-spin' : ''}`} />
              Reload list
            </EmpButton>
            {practice.stale && (
              <span className="emp-hint">This list hasn't updated lately. A newly added client may appear after the next scheduled update or an office refresh.</span>
            )}
          </div>
          {choicesNotice && <p className="emp-hint" role="status" data-testid="choices-notice">{choicesNotice}</p>}
        </div>
      )}

      {canSubmit && (
        <div className="space-y-2">
          {/* What this tap will record, above the button. Its line stays, so changing the job never moves the button. */}
          {data.status === 'clocked_out' && openedWithJob && (
            <p className="text-neutral-800" id="clock-in-as" data-testid="clock-in-as">
              {pickedSite && pickedJob
                ? <><span className="font-semibold">{pickedJob.name}</span> at {pickedSite.name}</>
                : partialChoice ? 'Pick both where and which job below.' : 'No site or job picked. You can still clock in.'}
            </p>
          )}
          {data.status === 'clocked_out' && (
            <EmpButton
              block
              aria-describedby={openedWithJob ? 'clock-in-as' : undefined}
              disabled={submitting || partialChoice}
              onClick={() => {
                const practicePick = practice && selectedClientId
                  ? { clientId: selectedClientId, categoryId: selectedPracticeCategoryId || null, taskId: selectedTaskId || null }
                  : undefined;
                if (hasChoices && selectedSiteId && selectedWorkCategoryId) {
                  void clockIn({
                    siteId: selectedSiteId,
                    workCategoryId: selectedWorkCategoryId,
                    assignmentVersion: data.workChoices?.assignmentVersion ?? null,
                  }, practicePick);
                } else {
                  void clockIn(undefined, practicePick);
                }
              }}
            >
              <LogIn aria-hidden="true" className="size-5" />
              Clock in
            </EmpButton>
          )}
          {openedWithJob && workPickers}
          {data.status === 'clocked_out' && locationRules && (
            <p className="emp-hint flex items-start gap-1.5" data-testid="clock-location-notice">
              <MapPin aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
              <span>{contractor ? contractorWording(locationRules.notice) : locationRules.notice}</span>
            </p>
          )}
          {data.status === 'working' && active && (
            <>
              {breakOptions.length > 0 && (
                <div className="space-y-1.5">
                  <div className={breakOptions.length > 1 ? 'grid gap-2 sm:grid-cols-2' : 'grid gap-2'} data-testid="clock-break-buttons">
                    {breakOptions.map((option) => (
                      <EmpButton
                        key={option.id}
                        variant="secondary"
                        disabled={submitting}
                        data-break-option={option.id}
                        onClick={() => startBreak(option.companyBreakTypeId ? option : option.kind, active.id)}
                      >
                        {option.kind === 'paid_rest' ? <Coffee aria-hidden="true" className="size-5 shrink-0" /> : <Utensils aria-hidden="true" className="size-5 shrink-0" />}
                        {breakButtonLabel(option)}
                      </EmpButton>
                    ))}
                  </div>
                  <p className="emp-hint" data-testid="clock-break-hint">{breakOptionsHint(breakOptions, asksMealRelief)}</p>
                </div>
              )}
              <WorkCategorySwitcher clock={clock} disabled={submitting} />
              {stopCheck ? (
                <StopCheckPanel
                  check={stopCheck}
                  headingRef={stopCheckHeadingRef}
                  onConfirm={() => submitClockOut(stopCheck)}
                  onCancel={cancelStopCheck}
                  onStoppedEarlier={stoppedEarlier}
                />
              ) : (
                <EmpButton ref={clockOutButtonRef} variant="secondary" block disabled={submitting} onClick={() => requestClockOut(false)}>
                  <LogOut aria-hidden="true" className="size-5" />
                  Clock out
                </EmpButton>
              )}
            </>
          )}
          {data.status === 'on_break' && active && (
            <div className="space-y-2">
              {activeBreak?.breakType === 'unpaid_meal' && asksMealRelief && (
                <label className="flex items-start gap-2 rounded-lg border border-neutral-200 bg-neutral-50 p-2.5 text-sm text-neutral-800">
                  <input
                    type="checkbox"
                    className="mt-0.5"
                    checked={mealFullyRelieved}
                    onChange={(e) => setMealFullyRelieved(e.target.checked)}
                  />
                  <span>I was completely off duty and did no work for the entire lunch.</span>
                </label>
              )}
              <EmpButton
                block
                disabled={submitting}
                onClick={() => endBreak(
                  active.id,
                  activeBreak?.id,
                  activeBreak?.breakType === 'unpaid_meal' && asksMealRelief ? mealFullyRelieved : undefined,
                )}
              >
                <CheckCircle2 aria-hidden="true" className="size-5" />
                {activeBreak?.breakType === 'unpaid_meal' ? 'Back from lunch' : 'End break'}
              </EmpButton>
              {stopCheck ? (
                <StopCheckPanel
                  check={stopCheck}
                  headingRef={stopCheckHeadingRef}
                  onConfirm={() => submitClockOut(stopCheck)}
                  onCancel={cancelStopCheck}
                  onStoppedEarlier={stoppedEarlier}
                />
              ) : (
                <EmpButton ref={clockOutButtonRef} variant="secondary" block disabled={submitting} onClick={() => requestClockOut(true)}>
                  <LogOut aria-hidden="true" className="size-5" />
                  {activeBreak?.breakType === 'unpaid_meal' ? 'End lunch & clock out' : 'End break & clock out'}
                </EmpButton>
              )}
            </div>
          )}
        </div>
      )}

      {/* Feedback sits below the action buttons so mounting a banner never moves the primary tap target (UI-07). */}
      {savedNotice && (
        <FormMessage tone="good">
          <span className="inline-flex items-start gap-2">
            <CheckCircle2 aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
            <span>{words(savedNotice)}</span>
          </span>
        </FormMessage>
      )}

      {undoOffer && !submitting && (
        <FormMessage tone="info">
          <div className="flex flex-wrap items-center justify-between gap-2" data-testid="clock-undo">
            <span>
              {undoOffer.kind === 'end_break'
                ? `Started ${undoOffer.label.toLowerCase() === 'lunch' ? 'lunch' : 'a break'} by mistake? Undo takes it back, so it won't show as a break.`
                : `That lunch was only ${formatShortSeconds(undoOffer.durationSeconds)}. Ended it by mistake? Undo puts you back on lunch.`}
            </span>
            <EmpButton variant="secondary" size="sm" onClick={undo}>
              <Undo2 aria-hidden="true" className="size-4" />
              Undo
            </EmpButton>
          </div>
        </FormMessage>
      )}

      {locating && <FormMessage tone="info">Checking your location for this clock-in…</FormMessage>}
      {saving && !savedNotice && <FormMessage tone="info">Saving your punch…</FormMessage>}

      {!submitting && (errorNotice || (pending && canSubmit)) && (
        <div ref={errorRef} className="emp-clear-tabbar">
        <FormMessage tone={errorNotice ? 'bad' : 'info'}>
          <div className="space-y-2">
            <p>{words(errorNotice ?? pendingRecoveryMessage(pending!))}</p>
            {locationBlock && canSubmit && data.status === 'clocked_out' && (
              onRecoverLocation ? (
                <EmpButton variant="secondary" className="emp-btn-small" onClick={onRecoverLocation}>
                  <Wrench aria-hidden="true" className="size-4" />
                  Record the time I worked
                </EmpButton>
              ) : (
                <Link to="/clock?recover=location_blocked" className="emp-link" onClick={focusHeadingOnNextScreen}>
                  Record the time I worked
                </Link>
              )
            )}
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
        </div>
      )}

      {/* Under the buttons: on a phone it pushed Clock in below the tabs (round 2). */}
      {data.hoursAlerts && <HoursAlertLine alerts={data.hoursAlerts} contractor={contractor} />}

      {/* Straight to the list of shifts, not the top of another clock screen (round 1, M2). */}
      {showHistoryLink && (
        <Link to={{ pathname: '/clock', hash: RECENT_SHIFTS_ID }} className="emp-link">
          View time history
        </Link>
      )}
    </div>
  );
}

/** A 1099 contractor (context worker_type): they log hours, but have no manager or employer of record. */
function useContractor(): boolean {
  return useReadySession().state.info.workerType === '1099';
}

/** Employee wording as this worker reads it: a contractor's says "the company", never "your manager". */
function useWorkerWords(): (text: string) => string {
  return useContractor() ? contractorWording : sameText;
}

function sameText(text: string): string {
  return text;
}

function thresholdText(label: string, threshold: HoursAlertThreshold): string {
  return `${label} ${hoursLabel(threshold.workedSeconds)} of ${hoursLabel(threshold.thresholdMinutes * 60)}`;
}

/**
 * Today's and this workweek's hours against the company's alerts (p3.02). It sits
 * under the clock buttons, so passing an alert never moves one (UI-07). It's a
 * heads-up only; pay doesn't change.
 */
function HoursAlertLine({ alerts, contractor = false }: { alerts: ClockHoursAlerts; contractor?: boolean }): ReactElement | null {
  // A contractor has no 40-hour overtime week, so the weekly progress line is left out.
  const weekly = contractor ? null : alerts.weekly;
  const parts = [
    alerts.daily && thresholdText('Today', alerts.daily),
    weekly && thresholdText('This week', weekly),
  ].filter((part): part is string => Boolean(part));
  if (parts.length === 0) return null;
  const passed = [
    alerts.daily?.exceeded && "today's",
    weekly?.exceeded && "this week's",
  ].filter((part): part is string => Boolean(part));
  const triggered = passed.length > 0;
  const headline = triggered ? `Hours alert: you passed ${passed.join(' and ')} hours alert` : 'Hours so far';
  return (
    <div
      className={`rounded-lg border p-2.5 text-sm ${triggered ? 'border-amber-300 bg-amber-50 text-amber-900' : 'border-neutral-200 bg-neutral-50 text-neutral-700'}`}
      data-testid="hours-alert"
    >
      {/* The hours below change with every read, so only the alert itself is announced, once, when it triggers. */}
      <p role="status" className="sr-only" data-testid="hours-alert-announcement">{triggered ? headline : ''}</p>
      <p className="font-semibold" aria-hidden={triggered ? true : undefined}>{headline}</p>
      <p>{parts.join(' · ')}{triggered && `. This is a heads-up for you and ${contractor ? 'the company' : 'your manager'}. It doesn't change your pay.`}</p>
    </div>
  );
}

// Mirrors Timekeeping::CategorySwitches::MIN_SEGMENT_SECONDS (60), which the
// clock payload doesn't send, plus a second because its times drop the
// fraction. The server's check still decides.
const SWITCH_WAIT_MS = 61_000;

/** "Switch to Prep?": what the switch will do, with Switch and Cancel, when there is only one other job. */
function SwitchWorkConfirm({
  clock,
  timezone,
  currentName,
  nextName,
  saving,
  switchDisabled,
  onSwitch,
  onCancel,
}: {
  clock: ServerClock;
  timezone: string;
  currentName: string | null;
  nextName: string;
  saving: boolean;
  switchDisabled: boolean;
  onSwitch: () => void;
  onCancel: () => void;
}): ReactElement {
  const time = formatClockTime(new Date(useServerNowMs(clock, 1_000)).toISOString(), timezone);
  const headingId = useId();
  const headingRef = useRef<HTMLHeadingElement>(null);
  // The button that opened this is gone, so focus moves to the question.
  useEffect(() => { headingRef.current?.focus(); }, []);
  return (
    <div role="group" aria-labelledby={headingId} className="space-y-2" data-testid="work-category-confirm">
      <h3 id={headingId} ref={headingRef} tabIndex={-1} className="break-words font-semibold text-neutral-900 outline-none">Switch to {nextName}?</h3>
      <p className="break-words text-sm text-neutral-700">
        {currentName ? `${currentName} ends at ${time} and ${nextName} starts now.` : `${nextName} starts at ${time}.`}
      </p>
      <div className="grid grid-cols-2 gap-2">
        <EmpButton disabled={switchDisabled} aria-busy={saving} onClick={onSwitch}>
          {saving ? 'Switching…' : 'Switch'}
        </EmpButton>
        <EmpButton variant="secondary" disabled={saving} onClick={onCancel}>Cancel</EmpButton>
      </div>
    </div>
  );
}

/**
 * Switch what you're working on without clocking out (p3.02). The shift stays
 * one shift; the switch is saved under its own action key, so tapping again
 * after a lost connection never saves it twice.
 */
function WorkCategorySwitcher({
  clock,
  disabled,
}: {
  clock: ReturnType<typeof usePhoneClock>;
  disabled: boolean;
}): ReactElement | null {
  const { api, state: session, reportError } = useReadySession();
  // Demo companies only (p3.02), even where the phone clock is open.
  const enabled = session.info.features.clockRules === true;
  const [targetId, setTargetId] = useState('');
  const [attempt, setAttempt] = useState<{ categoryId: string; actionKey: string } | null>(null);
  const [saving, setSaving] = useState(false);
  const [notice, setNotice] = useState<{ tone: 'good' | 'bad'; text: string } | null>(null);
  const [refreshWarning, setRefreshWarning] = useState(false);
  const [confirmingId, setConfirmingId] = useState<string | null>(null);
  const openButtonRef = useRef<HTMLButtonElement>(null);
  const returnFocusRef = useRef(false);

  const data = clock.state.status === 'ready' ? clock.state.data : null;
  const currentId = data?.workCategory?.current?.id ?? null;
  const allowed = data?.workChoices?.allowedWorkCategories;
  const options = useMemo(() => (allowed ?? []).filter((category) => category.id !== currentId), [allowed, currentId]);
  useEffect(() => {
    if (targetId && !options.some((category) => category.id === targetId)) setTargetId('');
  }, [options, targetId]);

  // With one other job there is nothing to pick: its name is on the button, and a tap asks first.
  const onlyOption = options.length === 1 ? options[0] : null;
  const onlyOptionId = onlyOption?.id ?? null;
  const confirming = onlyOptionId !== null && confirmingId === onlyOptionId;
  useEffect(() => {
    // The question was about another job (or none is left), so it never comes back by itself.
    if (data && confirmingId !== null && confirmingId !== onlyOptionId) {
      setConfirmingId(null);
      setAttempt(null);
      // "Tap Switch again" has no Switch left to tap. A refusal (no attempt kept) still needs reading.
      if (attempt) setNotice(null);
    }
  }, [data, confirmingId, onlyOptionId, attempt]);
  useEffect(() => {
    if (confirming || !returnFocusRef.current) return;
    returnFocusRef.current = false;
    openButtonRef.current?.focus();
  }, [confirming]);

  // The server refuses a switch less than a minute into the current segment
  // (segment_too_short), so the switcher waits that minute out instead of
  // offering a tap that can only fail. Browser time, offset to serverNow.
  const readyAt = useMemo(() => {
    const active = data?.activeShift;
    if (!active) return null;
    const starts = [active.clockedInAt, ...(data.workCategory?.switches ?? []).map((entry) => entry.switchedAt)]
      .map((iso) => Date.parse(iso))
      .filter((ms) => !Number.isNaN(ms));
    const serverOffsetMs = Date.parse(data.serverNow) - data.observedAtMs;
    if (starts.length === 0 || Number.isNaN(serverOffsetMs)) return null;
    return Math.max(...starts) + SWITCH_WAIT_MS - serverOffsetMs;
  }, [data]);
  const [waitingFor, setWaitingFor] = useState<number | null>(null);
  // Layout effect, so a fresh segment never paints an enabled switcher first.
  useLayoutEffect(() => {
    // Capped at the wait itself, so a skewed clock never holds it longer.
    const wait = readyAt === null ? 0 : Math.min(readyAt - Date.now(), SWITCH_WAIT_MS);
    if (wait <= 0) {
      setWaitingFor(null);
      return;
    }
    setWaitingFor(readyAt);
    const id = window.setTimeout(() => setWaitingFor(null), wait);
    return () => window.clearTimeout(id);
  }, [readyAt]);
  const waiting = readyAt !== null && waitingFor === readyAt;

  // With nothing left to switch to, the picker goes but a switch's
  // confirmation and any refresh warning stay.
  const canSwitch = options.length > 0;
  if (!enabled || !data || clock.isViewOnly || (!canSwitch && !notice && !refreshWarning)) return null;

  // Counted as the worker's own save, so a background read never lands over it.
  const submit = (categoryId: string) => clock.trackUserWork(async () => {
    if (!categoryId) return;
    const next = attempt?.categoryId === categoryId ? attempt : { categoryId, actionKey: createActionKey() };
    setAttempt(next);
    setSaving(true);
    setNotice(null);
    setRefreshWarning(false);
    try {
      const result = await api.switchWorkCategory(clock.linkId, next.actionKey, next.categoryId);
      setAttempt(null);
      setTargetId('');
      setConfirmingId(null);
      setNotice({ tone: 'good', text: `Switched to ${result.entry.toWorkCategoryName}.` });
      notifyTimekeepingLiveChange('category_switch');
      if (!(await clock.reconcileSwitch(result.workCategory))) setRefreshWarning(true);
    } catch (error: unknown) {
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      if (isRetryableClockError(error)) {
        setNotice({ tone: 'bad', text: `We couldn't confirm the switch. Tap ${onlyOption ? 'Switch' : 'Switch work'} again to finish it safely.` });
        return;
      }
      setAttempt(null);
      setNotice({ tone: 'bad', text: error instanceof EmployeeApiError ? conflictMessage(error) : 'We could not switch your work. Try again.' });
      if (!(await clock.reconcileSwitch(null))) setRefreshWarning(true);
    } finally {
      setSaving(false);
    }
  });

  const cancelConfirm = () => {
    const unconfirmed = attempt !== null;
    returnFocusRef.current = true;
    setConfirmingId(null);
    setAttempt(null);
    setNotice(null);
    setRefreshWarning(false);
    // A switch we couldn't confirm may have saved, so show the job the server has now.
    if (unconfirmed) void clock.reconcileSwitch(null).then((fresh) => { if (!fresh) setRefreshWarning(true); });
  };

  return (
    <div className="space-y-2 rounded-lg border border-neutral-200 p-2.5" data-testid="work-category-switch">
      {onlyOption && (confirming ? (
        <SwitchWorkConfirm
          clock={data}
          timezone={data.activeShift?.timezone ?? data.timezone}
          currentName={data.workCategory?.current?.name?.trim() || null}
          nextName={onlyOption.name}
          saving={saving}
          switchDisabled={disabled || saving || waiting}
          onSwitch={() => { void submit(onlyOption.id); }}
          onCancel={cancelConfirm}
        />
      ) : (
        // The wait shows on the button itself, so nothing moves when it ends (UI-07).
        <EmpButton
          ref={openButtonRef}
          variant="secondary"
          block
          disabled={disabled || saving || waiting}
          onClick={() => { setNotice(null); setRefreshWarning(false); setConfirmingId(onlyOption.id); }}
        >
          {waiting ? <Clock aria-hidden="true" className="size-4 shrink-0" /> : <Repeat aria-hidden="true" className="size-4 shrink-0" />}
          <span className="min-w-0 break-words">{waiting ? 'You can switch in a moment' : `Switch to ${onlyOption.name}`}</span>
        </EmpButton>
      ))}
      {options.length > 1 && (
        <>
          <label className="block text-sm">
            <span className="emp-label-quiet mb-1 block">Switch job</span>
            <select
              aria-label="Switch to job"
              className="emp-input w-full"
              disabled={disabled || saving || waiting}
              value={targetId}
              onChange={(event) => setTargetId(event.target.value)}
            >
              <option value="">Choose a job</option>
              {options.map((category) => (
                <option key={category.id} value={category.id}>{category.name}</option>
              ))}
            </select>
          </label>
          {/* The wait shows on the button itself, so nothing moves when it ends (UI-07). */}
          <EmpButton variant="secondary" block disabled={disabled || saving || waiting || !targetId} onClick={() => { void submit(targetId); }}>
            {waiting ? <Clock aria-hidden="true" className="size-4" /> : <Repeat aria-hidden="true" className="size-4" />}
            {saving ? 'Switching…' : waiting ? 'You can switch in a moment' : 'Switch work'}
          </EmpButton>
        </>
      )}
      {notice && <FormMessage tone={notice.tone}>{notice.text}</FormMessage>}
      {refreshWarning && (
        <FormMessage tone="bad">
          Your time clock couldn&apos;t be refreshed just now, so other details here may be out of date. Reopen Time to see the latest.
        </FormMessage>
      )}
    </div>
  );
}

/** Compact clock card shown on the Home screen only when timekeeping.phone_clock is on. */
export function ClockHomeCard(): ReactElement | null {
  const clock = usePhoneClock();
  const clockRevision = useClockRevision(clock.state);
  if (!clock.enabled) return null;
  const cutoffAvailable = clock.state.status === 'ready' && clock.state.data.cutoffControlsEnabled === true;

  return (
    <Card title="Time clock">
      <ClockActionControls clock={clock} showHistoryLink />
      <PhoneCutoffNoticeBlock available={cutoffAvailable} refreshKey={clockRevision} />
    </Card>
  );
}

function PunchEvidenceList({ punches }: { punches: ClockPunch[] }): ReactElement | null {
  if (punches.length === 0) return null;
  return (
    <ul className="mt-2 space-y-1 text-sm text-neutral-600" aria-label="Saved punches">
      {punches.map((punch) => {
        const location = punch.locationCheck ? locationCheckLabel(punch.locationCheck) : null;
        return (
          <li key={punch.id} className="flex flex-wrap items-center justify-between gap-2">
            <span className="inline-flex flex-wrap items-center gap-1.5">
              {punch.punchType === 'clock_in' ? 'Clock in' : 'Clock out'}
              {punch.captureChannel === 'manual_recovery' ? ' (added later)' : ''}
              {location && <Chip tone={location.tone}>{location.label}</Chip>}
            </span>
            <span>{formatClockDateTime(punch.occurredAt, punch.timezone)}</span>
          </li>
        );
      })}
    </ul>
  );
}

/** A corrected shift's first punches, closed by default so the old times never read as the current ones. */
function OriginalPunches({ punches }: { punches: ClockPunch[] }): ReactElement | null {
  if (punches.length === 0) return null;
  return (
    <details className="emp-details mt-1" data-testid="shift-original-punches">
      <summary className="text-xs">Original punches (before change)</summary>
      <PunchEvidenceList punches={punches} />
    </details>
  );
}

/**
 * The minimum a lunch recorded at start, in minutes: 0 from Dec 26, 2026 (a lunch of any length is unpaid),
 * 30 on a lunch recorded earlier, which keeps its own rule.
 */
function lunchMinimumMinutes(brk: ClockBreak): number {
  return Math.floor((brk.minimumUnpaidMealSeconds ?? 0) / 60);
}

function lunchMinimumPhrase(brk: ClockBreak, lead: string): string {
  const minutes = lunchMinimumMinutes(brk);
  return minutes > 0 ? `${lead} ${minutes} min` : '';
}

/** Why a break was paid or not. A lunch recorded before Dec 26, 2026 is paid when under its 30-minute minimum. */
function breakPayTag(brk: ClockBreak): string {
  if (brk.status === 'active') return 'In progress';
  const minimumSeconds = brk.minimumUnpaidMealSeconds ?? 0;
  // Unpaid by company policy, with no question asked (W-B1): a plain "unpaid", no off-duty wording.
  if (brk.qualifyingUnpaidMeal && brk.mealReliefSource === 'company_policy') return 'Unpaid';
  if (brk.qualifyingUnpaidMeal) return minimumSeconds > 0 ? `Unpaid · ${minimumSeconds / 60}+ min off duty` : 'Unpaid · off duty';
  if (brk.breakType !== 'unpaid_meal') return 'Paid';
  if (minimumSeconds > 0 && brk.durationSeconds !== null && brk.durationSeconds < minimumSeconds) return `Paid · under ${minimumSeconds / 60} min`;
  if (brk.mealReliefSource === 'company_policy') return 'Paid';
  return brk.fullyRelieved === false ? 'Paid · interrupted' : 'Paid · off duty not confirmed';
}

function BreakEvidenceList({ breaks }: { breaks: ClockBreak[] }): ReactElement | null {
  if (breaks.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Breaks</p>
      <ul className="mt-1 space-y-1 text-sm text-neutral-700" aria-label="Recorded breaks">
        {breaks.map((brk) => {
          const dur = formatDuration(brk.durationSeconds, true);
          const tag = breakPayTag(brk);
          return (
            <li key={brk.id} className="flex flex-wrap items-center justify-between gap-2">
              <span>
                {breakName(brk)}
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
  if (isClockReviewException(exc.exceptionType)) return { label: 'Sent to your manager to check', tone: 'neutral' };
  switch (exc.authorizationStatus) {
    case 'effective':
      return { label: 'Confirmed', tone: 'good' };
    case 'pending_employer_attestation':
    case 'pending_employer_approval':
      return { label: 'Waiting for manager', tone: 'warn' };
    case 'ineligible':
      return { label: 'Over 6-hour limit', tone: 'warn' };
    case 'not_applicable':
      return { label: 'Not applicable', tone: 'neutral' };
  }
}

function exceptionLabel(exc: ClockShiftException): string {
  switch (exc.exceptionType) {
    case 'meal_waiver':
      return `Skipped lunch (${shortDate(exc.workDate)})`;
    case 'split_shift_emergency':
      return 'Emergency long day (over 14 hours)';
    case 'long_break_review':
      return 'Long break';
    case 'stale_shift_review':
      return 'Forgotten clock-out';
    case 'late_delivery_review':
      return 'Late delivery';
  }
}

function ExceptionEvidenceList({ exceptions }: { exceptions: ClockShiftException[] }): ReactElement | null {
  const words = useWorkerWords();
  if (exceptions.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Shift notes</p>
      <ul className="mt-1 space-y-1.5 text-sm text-neutral-700" aria-label="Shift notes">
        {exceptions.map((exc) => {
          const chip = exceptionStatusChip(exc);
          const status = { ...chip, label: words(chip.label) };
          return (
            <li key={exc.id} className="rounded-lg bg-neutral-50 p-2">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="font-medium text-neutral-900">
                  {exceptionLabel(exc)}
                </span>
                <Chip tone={status.tone}>{status.label}</Chip>
              </div>
              <p className="mt-0.5 text-xs text-neutral-600">
                What happened: {exc.reason} · Reference: {exc.evidenceSummary}
              </p>
              <p className="text-xs text-neutral-500">
                {exc.authorityKind === 'employer_attestation' ? 'Confirmed' : 'Reported'} by {exc.actorName} at {formatClockDateTime(exc.recordedAt, exc.timezone)}
              </p>
            </li>
          );
        })}
      </ul>
    </div>
  );
}

/** The saved change note in the worker's words. The "(outage)" style source is already the row's title. */
function plainChangeSummary(summary: string): string {
  const plain: Record<string, string> = {
    'Logged completed work': 'You added this work after finishing it.',
    'Created recovered shift': 'This shift was added later.',
    'Closed active shift with recovered clock-out': 'A missed clock-out was added.',
    'Closed active break and shift with recovered clock-out': 'A missed break end and clock-out were added.',
    'Staff clocked the worker out': 'Your manager or office clocked you out.',
    'Staff clocked the worker out at a corrected time': 'Your manager or office clocked you out at a corrected time.',
    'Supervisor clocked the worker out': 'Your supervisor clocked you out.',
    'Supervisor clocked the worker out at a corrected time': 'Your supervisor clocked you out at a corrected time.',
    'Staff recorded shift': 'Your manager or office added this shift.',
  };
  return plain[summary.replace(/ \([^)]*\)$/, '')] ?? summary;
}

function RecoveryEvidenceList({ recoveries }: { recoveries: ClockRecoveryEvent[] }): ReactElement | null {
  const words = useWorkerWords();
  if (recoveries.length === 0) return null;
  return (
    <div className="mt-2 border-t border-neutral-100 pt-2">
      <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">
        {recoveries.every((rec) => rec.entryKind === 'completed_work') ? 'Logged after finishing' : 'Time added or changed'}
      </p>
      <ul className="mt-1 space-y-1.5 text-sm text-neutral-700" aria-label="Recovery history">
        {recoveries.map((rec) => (
          <li key={rec.id} className="rounded-lg bg-amber-50/70 p-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="font-medium text-neutral-900">
                {rec.entryKind === 'completed_work' ? 'Logged completed work' : recoverySourceLabel(rec.recoverySource)}
              </span>
              <span className="text-xs text-neutral-500">
                By {rec.actorName} · {formatClockDateTime(rec.occurredAt, rec.timezone)}
              </span>
            </div>
            <p className="mt-0.5 text-xs text-neutral-700">{rec.entryKind === 'completed_work' ? 'Note' : 'Reason'}: {rec.reason}</p>
            {rec.changesSummary.summary && (
              <p className="text-xs text-neutral-600">{words(plainChangeSummary(rec.changesSummary.summary))}</p>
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
  pending,
}: {
  shift: ClockShift;
  pending: boolean;
  onSubmit: ReturnType<typeof usePhoneClock>['recordException'];
  onCancel: () => void;
}): ReactElement {
  const evaluatedDates = Object.keys(shift.policySummary?.workdayMealWaivers ?? {});
  const affectedWorkDates = evaluatedDates.length > 0
    ? evaluatedDates.sort()
    : [...new Set([shift.clockInWorkDate, shift.clockOutWorkDate ?? shift.clockInWorkDate])];
  const words = useWorkerWords();
  const [exceptionType, setExceptionType] = useState<ClockExceptionType>('meal_waiver');
  const [workDate, setWorkDate] = useState(shift.clockInWorkDate);
  const selectedWorkDate = affectedWorkDates.includes(workDate) ? workDate : affectedWorkDates[0];
  const [workerConsented, setWorkerConsented] = useState(false);
  const [extraordinaryEmergency, setExtraordinaryEmergency] = useState(false);
  const [reason, setReason] = useState('');
  const [evidenceSummary, setEvidenceSummary] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleSubmit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (pending || submitting) return;
    setSubmitting(true);
    setError(null);
    const result = await onSubmit({
      shiftId: shift.id,
      ...(exceptionType === 'meal_waiver' ? { workDate: selectedWorkDate } : {}),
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
      setError(result.error ?? 'Could not save your note.');
    }
  };

  return (
    <form onSubmit={handleSubmit} aria-labelledby={`shift-note-heading-${shift.id}`} className="mt-3 space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
      <div className="flex items-center justify-between gap-2">
        <span className="text-sm font-semibold text-neutral-900" id={`shift-note-heading-${shift.id}`}>Skipped lunch or long-day note</span>
        <button type="button" className="text-xs font-medium text-neutral-600 underline" onClick={onCancel}>
          Cancel
        </button>
      </div>

      <label className="block text-xs font-medium text-neutral-700">
        What is this about?
        <select
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          value={exceptionType}
          onChange={(e) => setExceptionType(e.target.value as ClockExceptionType)}
        >
          <option value="meal_waiver">Skipped lunch (6-hour day or less)</option>
          <option value="split_shift_emergency">Emergency long day (over 14 hours)</option>
        </select>
      </label>

      {exceptionType === 'meal_waiver' ? (
        <div className="space-y-1.5 text-sm text-neutral-800">
          {affectedWorkDates.length > 1 && (
            <label className="block text-xs font-medium text-neutral-700">
              Guam workday
              <select
                className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
                value={selectedWorkDate}
                onChange={(e) => setWorkDate(e.target.value)}
              >
                {affectedWorkDates.map((date) => <option key={date} value={date}>{shortDate(date)}</option>)}
              </select>
            </label>
          )}
          <label className="flex items-center gap-2">
            <input type="checkbox" checked={workerConsented} onChange={(e) => setWorkerConsented(e.target.checked)} />
            <span>I agree to skip my 30-minute lunch for this workday</span>
          </label>
          <p className="text-xs text-neutral-600">
            {words('Your manager also has to agree before this counts.')}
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
            <span>An emergency needed me to work shifts spread over more than 14 hours</span>
          </label>
          <p className="text-xs text-neutral-600">
            {words('We save your note. Your manager reviews it and approves it separately.')}
          </p>
        </div>
      )}

      <label className="block text-xs font-medium text-neutral-700">
        What happened
        <input
          type="text"
          required
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          placeholder={exceptionType === 'meal_waiver' ? words('Short 5.5-hour day, my manager and I agreed') : 'Power outage, stayed to help'}
          value={reason}
          onChange={(e) => setReason(e.target.value)}
        />
      </label>

      <label className="block text-xs font-medium text-neutral-700">
        Who agreed, or a reference
        <input
          type="text"
          required
          className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-2 text-sm"
          placeholder={words("Manager's name or a signed note")}
          value={evidenceSummary}
          onChange={(e) => setEvidenceSummary(e.target.value)}
        />
      </label>

      {error && <FormMessage tone="bad">{error}</FormMessage>}

      <EmpButton type="submit" className="emp-btn-small" disabled={submitting || pending}>
        <FileCheck2 aria-hidden="true" className="size-4" />
        {submitting ? 'Saving…' : 'Save note'}
      </EmpButton>
    </form>
  );
}

/** "1:30 PM", "1:30 PM and 3:05 PM", "9:00 AM, 1:30 PM and 3:05 PM". */
function joinTimes(times: string[]): string {
  return times.length <= 1 ? (times[0] ?? '') : `${times.slice(0, -1).join(', ')} and ${times[times.length - 1]}`;
}

/** The site and every work category the shift ran under, in order: "Main Hangar · Prep line → Dish station". */
function ShiftWorkLine({ shift }: { shift: ClockShift }): ReactElement | null {
  const switches = shift.workCategorySwitches ?? [];
  if (!shift.workChoice && switches.length === 0) return null;
  const first = shift.workChoice?.workCategoryName ?? switches[0]?.fromWorkCategoryName;
  const categories = [first, ...switches.map((entry) => entry.toWorkCategoryName)].filter((name): name is string => Boolean(name));
  const work = categories.join(' → ');
  return (
    <div className="mt-1 text-xs text-neutral-600" data-testid="shift-work-line">
      <p className="break-words">{shift.workChoice ? `${shift.workChoice.siteName} · ${work}` : work}</p>
      {switches.length > 0 && (
        <p className="text-neutral-500">
          Changed work at {joinTimes(switches.map((entry) => formatClockTime(entry.switchedAt, shift.timezone)))}
        </p>
      )}
    </div>
  );
}

/** Keep the saved confirmation for older responses without a review status. */
function finishedShiftChip(shift: ClockShift): { label: string; tone: 'good' | 'warn' | 'bad' } {
  switch (shift.reviewStatus) {
    case 'approved': return { label: 'Approved', tone: 'good' };
    case 'denied': return { label: 'Not approved', tone: 'bad' };
    case 'needs_correction': return { label: 'Needs correction', tone: 'warn' };
    case 'pending': return { label: 'Waiting for approval', tone: 'warn' };
    default: return { label: 'Saved', tone: 'good' };
  }
}

/**
 * "I worked during lunch" (W-B v2, v2.1, v3): the plain, optional way to say a lunch saved as
 * unpaid wasn't a real break. One tap files the report and the shift goes back to the manager,
 * who can mark the lunch paid. It never blocks clocking in. A refusal shows the server's own
 * sentence ("Ask your manager to mark the lunch paid.").
 */
function WorkedLunchAction({
  lunch,
  showTime = false,
  sent,
  onReport,
}: {
  lunch: ClockReportableLunch;
  showTime?: boolean;
  sent: boolean;
  onReport: (breakId: string) => Promise<{ ok: boolean; error?: string }>;
}): ReactElement {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const words = useWorkerWords();
  if (sent) {
    return (
      <p className="emp-hint mt-2 flex items-start gap-1.5" role="status" data-testid="worked-lunch-sent">
        <CheckCircle2 aria-hidden="true" className="mt-0.5 size-4 shrink-0" />
        <span>{words(`Sent to your manager. They'll check your ${lunch.label.toLowerCase()} and can mark it paid.`)}</span>
      </p>
    );
  }
  const report = async (): Promise<void> => {
    if (busy) return;
    setBusy(true);
    setError(null);
    const result = await onReport(lunch.breakId);
    setBusy(false);
    if (!result.ok) setError(result.error ?? 'That was not sent. Ask your manager to mark this lunch paid.');
  };
  return (
    <div className="mt-2 space-y-1.5" data-testid="worked-lunch">
      <EmpButton variant="secondary" size="sm" disabled={busy} aria-busy={busy} onClick={() => void report()}>
        <Utensils aria-hidden="true" className="size-4 shrink-0" />
        {busy ? 'Sending…' : showTime ? `I worked during my ${lunchStartLabel(lunch.startedAt)} lunch` : 'I worked during lunch'}
      </EmpButton>
      {error && <FormMessage tone="bad">{error}</FormMessage>}
    </div>
  );
}

/** "12:00 PM": a lunch's start, Guam time, for telling two lunches apart. */
function lunchStartLabel(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' }).format(date);
}

function ShiftHistoryRow({
  shift,
  canEdit,
  onRecordException,
  recordPending,
  entryChanges,
  onEntryChanged,
  reportableLunches = [],
  lunchReports = {},
  onReportWorkedLunch,
}: {
  shift: ClockShift;
  canEdit: boolean;
  recordPending: boolean;
  onRecordException: ReturnType<typeof usePhoneClock>['recordException'];
  entryChanges?: ShiftEntryChanges;
  onEntryChanged: (shiftId: string, kind: 'withdraw' | 'change') => void;
  /** This shift's finished unpaid lunches the worker can still report (W-B). */
  reportableLunches?: ClockReportableLunch[];
  lunchReports?: Record<string, 'sent'>;
  onReportWorkedLunch?: (breakId: string) => Promise<{ ok: boolean; error?: string }>;
}): ReactElement {
  const [showExceptionForm, setShowExceptionForm] = useState(false);
  const correction = shift.correction ?? null;
  // How the shift counts now: a reviewer's correction wins over the punches.
  const duration = formatDuration(correction ? correction.workedSeconds : shift.workedSeconds);
  const shownIn = correction?.clockedInAt ?? shift.clockedInAt;
  const shownOut = correction?.clockedOutAt ?? shift.clockedOutAt;
  const recordedDuration = formatDuration(shift.workedSeconds);
  const crossesMidnight = correction ? correction.clockOutWorkDate !== correction.clockInWorkDate : shift.crossesMidnight;
  const policy = shift.policySummary;
  const review = finishedShiftChip(shift);
  // An approved day with nothing waiting is one short row: its punches, breaks and notes open on a tap (round 2).
  // A change the worker can still ask for, or its answer, always shows.
  const settled = shift.status === 'completed' && shift.reviewStatus === 'approved'
    && !entryChanges?.changeRequest && !entryChanges?.canRequestChange && !entryChanges?.canWithdraw;
  const evidence = (
    <>
      {correction ? <OriginalPunches punches={shift.punches} /> : <PunchEvidenceList punches={shift.punches} />}
      <BreakEvidenceList breaks={shift.breaks} />
      <ExceptionEvidenceList exceptions={shift.exceptions} />
      <RecoveryEvidenceList recoveries={shift.recoveries} />
    </>
  );
  const entryControls = <ShiftEntryChangeControls info={entryChanges} canEdit={canEdit} onChanged={(kind) => onEntryChanged(shift.id, kind)} />;
  const noteButton = canEdit && !showExceptionForm && (
    <div className="mt-2.5">
      <button
        type="button"
        className="inline-flex min-h-[44px] items-center gap-1.5 text-xs font-medium text-neutral-700 underline hover:text-neutral-950"
        onClick={() => setShowExceptionForm(true)}
      >
        <ShieldAlert aria-hidden="true" className="size-3.5" />
        Add a skipped-lunch or long-day note
      </button>
    </div>
  );

  return (
    <li className="rounded-xl border border-neutral-200 bg-white p-3.5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="font-semibold text-neutral-900">{shiftDateLabel(shift)}</span>
        <div className="flex flex-wrap items-center gap-1.5">
          {shift.entrySource === 'manual_recovery' && (
            shift.recoveries.length > 0 && shift.recoveries.every((rec) => rec.entryKind === 'completed_work')
              ? <Chip tone="warn">Logged work</Chip>
              : <Chip tone="warn">Added later</Chip>
          )}
          {crossesMidnight && <Chip tone="brand">Overnight</Chip>}
          {policy?.splitShiftExceeds14Hours && (
            <Chip tone={policy.splitShiftEmergencyRecorded ? 'good' : 'warn'}>
              {policy.splitShiftEmergencyRecorded ? 'Long-day note saved' : 'Long day (over 14h)'}
            </Chip>
          )}
          {shift.status === 'completed'
            ? <Chip tone={review.tone}>{review.label}</Chip>
            : shift.status === 'on_break'
              ? <Chip tone="warn">On break</Chip>
              : <Chip tone="good">Active</Chip>}
        </div>
      </div>

      <p className="mt-1 text-sm text-neutral-700" data-testid="shift-times">
        {/* "Guam time" once, after both times. */}
        {shownOut ? clockTimeOnly(shownIn, shift.timezone) : formatClockTime(shownIn, shift.timezone)}
        {' – '}
        {shownOut ? formatClockTime(shownOut, shift.timezone) : 'In progress'}
        {duration ? ` · ${duration}` : ''}
      </p>
      {correction && (
        <p className="mt-0.5 text-xs text-neutral-500" data-testid="shift-recorded-times">
          Updated by your reviewer. First recorded {formatClockTime(shift.clockedInAt, shift.timezone)}
          {' – '}
          {shift.clockedOutAt ? formatClockTime(shift.clockedOutAt, shift.timezone) : 'in progress'}
          {recordedDuration ? ` · ${recordedDuration}` : ''}.
        </p>
      )}
      <ShiftWorkLine shift={shift} />
      {shift.practiceChoice && <PracticeChoiceLine choice={shift.practiceChoice} />}

      <BreakTotalsLine shift={shift} />
      {settled ? (
        <details className="emp-details mt-1" data-testid="shift-details">
          <summary className="text-sm">See details</summary>
          {evidence}
          {entryControls}
          {noteButton}
        </details>
      ) : <>{evidence}{entryControls}</>}

      {canEdit && onReportWorkedLunch && shift.status === 'completed' && workedLunchRows(shift, reportableLunches, lunchReports).map((lunch, _index, rows) => (
        <WorkedLunchAction
          key={lunch.breakId}
          lunch={lunch}
          // Two lunches on one shift: each button names its start time.
          showTime={rows.length > 1}
          sent={lunchReports[lunch.breakId] === 'sent'}
          onReport={onReportWorkedLunch}
        />
      ))}

      {!settled && noteButton}

      {canEdit && showExceptionForm && (
        <ShiftExceptionForm
          shift={shift}
          onSubmit={onRecordException}
          pending={recordPending}
          onCancel={() => setShowExceptionForm(false)}
        />
      )}
    </li>
  );
}

/**
 * The lunches a finished shift offers to report: the server's reportable ones, plus any reported
 * in this visit (the server drops those from the list, and the row keeps its confirmation).
 */
function workedLunchRows(shift: ClockShift, reportable: ClockReportableLunch[], reports: Record<string, 'sent'>): ClockReportableLunch[] {
  const rows = [...reportable];
  for (const brk of shift.breaks) {
    if (reports[brk.id] !== 'sent' || rows.some((row) => row.breakId === brk.id) || !brk.endedAt) continue;
    rows.push({ breakId: brk.id, shiftId: shift.id, label: breakName(brk), startedAt: brk.startedAt, endedAt: brk.endedAt, durationSeconds: brk.durationSeconds });
  }
  return rows;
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

const MAX_RECOVERY_BREAKS = 10;
const MAX_RECOVERY_SHIFT_MS = 24 * 3600 * 1000;

/** The day after a YYYY-MM-DD date, for work that ends past midnight. */
function nextDate(dateStr: string): string {
  const [y, m, d] = dateStr.split('-').map(Number);
  const next = new Date(Date.UTC(y, m - 1, d + 1));
  return next.toISOString().slice(0, 10);
}

function ManualRecoveryCard({
  clock,
  presetLocationBlocked = false,
  presetMissedClockOut = false,
  entry = 'recovery',
}: {
  clock: ReturnType<typeof usePhoneClock>;
  /** Opened from a clock-in the site location rules refused (p3.03). */
  presetLocationBlocked?: boolean;
  /** Opened from "I stopped earlier": the missed clock-out form, end time first. */
  presetMissedClockOut?: boolean;
  /**
   * completed_work is the routine "Log completed work" form: a finished
   * flight, lesson or job recorded afterwards. Same payable pipeline and
   * checks as a recovered shift, without incident framing.
   */
  entry?: 'recovery' | 'completed_work';
}): ReactElement | null {
  const { state, isViewOnly, recoverTime } = clock;
  const words = useWorkerWords();
  const completedWork = entry === 'completed_work';
  const locationRulesOn = state.status === 'ready' && state.data.locationRules != null;
  const presetLocation = !completedWork && presetLocationBlocked && locationRulesOn;
  const presetShift = !completedWork && presetMissedClockOut && state.status === 'ready' ? state.data.activeShift : null;
  const presetDate = state.status === 'ready' ? state.data.localDate : '';
  const [presetChecked, setPresetChecked] = useState(state.status === 'ready');
  const [open, setOpen] = useState(presetLocation || presetShift !== null);
  const [recoveryKind, setRecoveryKind] = useState<ClockRecoveryKind>(presetShift ? 'missed_clock_out' : 'outage_shift');
  const [recoverySource, setRecoverySource] = useState<ClockRecoverySource>(
    presetLocation ? 'location_blocked' : presetShift ? 'missed_punch' : 'outage',
  );
  const [startDate, setStartDate] = useState(presetLocation ? presetDate : '');
  const [startTime, setStartTime] = useState(completedWork ? '' : '08:00');
  const [endDate, setEndDate] = useState(presetLocation || presetShift ? presetDate : '');
  const [endTime, setEndTime] = useState(completedWork || presetShift ? '' : '17:00');
  const [selectedSiteId, setSelectedSiteId] = useState('');
  const [selectedWorkCategoryId, setSelectedWorkCategoryId] = useState('');
  const [target, setTarget] = useState<{ shiftId: string | null; breakId: string | null } | null>(
    presetShift ? { shiftId: presetShift.id, breakId: presetShift.activeBreak?.id ?? null } : null,
  );
  const [activeBreakEndDate, setActiveBreakEndDate] = useState(presetShift ? (presetShift.activeBreak?.startWorkDate ?? presetDate) : '');
  const [activeBreakEndTime, setActiveBreakEndTime] = useState('');
  const [activeBreakFullyRelieved, setActiveBreakFullyRelieved] = useState(false);
  const [reason, setReason] = useState('');
  const [breaks, setBreaks] = useState<RecoveryBreakDraft[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [choicesRefreshWarning, setChoicesRefreshWarning] = useState<string | null>(null);
  const [unconfirmedRefresh, setUnconfirmedRefresh] = useState(false);
  const lastChoiceContextRef = useRef<{ shiftStartIso: string | null; windowKey: string } | null>(null);
  // A job and site a date change made unavailable, so changing the date back restores them.
  const droppedChoiceRef = useRef<{ siteId: string; workCategoryId: string } | null>(null);
  const endTimeRef = useRef<HTMLInputElement | null>(null);
  const cardRef = useRef<HTMLDivElement | null>(null);
  const focusEndRef = useRef(presetMissedClockOut && !completedWork);
  // "Send for approval" closes the form; its confirmation shows right here,
  // in view, not only in the status card at the top (Dec 19 QA #10).
  const completedSavedNotice = completedWork && clock.savedRecordKind === 'completed_work' ? clock.savedNotice : null;
  const completedSavedRef = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    if (!completedSavedNotice) return;
    completedSavedRef.current?.scrollIntoView?.({ block: 'center', behavior: 'smooth' });
    completedSavedRef.current?.focus({ preventScroll: true });
  }, [completedSavedNotice]);

  const readyWorkChoices = state.status === 'ready' ? state.data.workChoices : undefined;
  const recoveryShiftStartIso = recoveryKind === 'outage_shift'
    ? guamLocalToIso(startDate, startTime)
    : null;
  const resolvedChoices = useMemo(
    () => resolveWorkChoicesAt(readyWorkChoices, recoveryShiftStartIso),
    [readyWorkChoices, recoveryShiftStartIso],
  );
  const hasChoices = resolvedChoices.status === 'matched';

  useEffect(() => {
    if (state.status !== 'ready' || presetChecked) return;
    setPresetChecked(true);
    if (completedWork) return;
    if (presetLocationBlocked && state.data.locationRules != null && !open) {
      setOpen(true);
      setRecoverySource('location_blocked');
      setStartDate((prev) => prev || state.data.localDate);
      setEndDate((prev) => prev || state.data.localDate);
    }
    const shift = state.data.activeShift;
    if (presetMissedClockOut && shift && !open) {
      setOpen(true);
      setRecoveryKind('missed_clock_out');
      setRecoverySource('missed_punch');
      setTarget({ shiftId: shift.id, breakId: shift.activeBreak?.id ?? null });
      setEndDate(state.data.localDate);
      setEndTime('');
      setActiveBreakEndDate(shift.activeBreak?.startWorkDate ?? state.data.localDate);
    }
  }, [completedWork, open, presetChecked, presetLocationBlocked, presetMissedClockOut, state]);

  // "I stopped earlier" lands on the actual end time.
  useEffect(() => {
    if (!focusEndRef.current || !open || recoveryKind !== 'missed_clock_out') return;
    focusEndRef.current = false;
    cardRef.current?.scrollIntoView?.({ block: 'start' });
    endTimeRef.current?.focus();
  }, [open, recoveryKind]);

  useEffect(() => {
    if (!open) {
      lastChoiceContextRef.current = null;
      droppedChoiceRef.current = null;
      setChoicesRefreshWarning(null);
      setUnconfirmedRefresh(false);
      return;
    }
    if (state.status !== 'ready') return;

    const prev = lastChoiceContextRef.current;
    if (!prev) {
      lastChoiceContextRef.current = { shiftStartIso: recoveryShiftStartIso, windowKey: resolvedChoices.windowKey };
      // Logged work starts on the worker's last job when it is still assigned.
      const lastUsed = completedWork && resolvedChoices.status === 'matched'
        ? lastUsedWorkChoice(state.data.recentShifts, resolvedChoices)
        : null;
      const defaults = lastUsed ?? singleChoiceDefaults(resolvedChoices);
      setSelectedSiteId(defaults.siteId);
      setSelectedWorkCategoryId(defaults.workCategoryId);
      setChoicesRefreshWarning(null);
      setUnconfirmedRefresh(false);
      return;
    }

    if (recoveryKind === 'outage_shift' && recoveryShiftStartIso === null) {
      // Start date/time is temporarily blank/incomplete while retyping: keep
      // prior windowKey and pending refresh confirmation intact until valid again.
      return;
    }

    const shiftStartChanged = prev.shiftStartIso !== recoveryShiftStartIso;
    const windowChanged = prev.windowKey !== resolvedChoices.windowKey;
    lastChoiceContextRef.current = { shiftStartIso: recoveryShiftStartIso, windowKey: resolvedChoices.windowKey };

    // The user moved the shift start into a different assignment window (for
    // example a new date). The job and site they had stay whenever that date
    // still offers them; a choice the date doesn't offer is never dropped
    // quietly: the form says so and waits for a new pick or an explicit
    // "Continue without" (Dec 19 QA #4).
    if (shiftStartChanged && windowChanged) {
      setChoicesRefreshWarning(null);
      setUnconfirmedRefresh(false);
      // Each half is restored on its own: when only the category was unavailable,
      // going back to a date that offers it brings the category back too.
      const remembered = droppedChoiceRef.current;
      const wantSite = selectedSiteId || remembered?.siteId || '';
      const wantCategory = selectedWorkCategoryId || remembered?.workCategoryId || '';
      const matched = resolvedChoices.status === 'matched';
      const siteOk = matched && resolvedChoices.allowedSites.some((site) => site.id === wantSite);
      const categoryOk = matched && resolvedChoices.allowedWorkCategories.some((cat) => cat.id === wantCategory);
      const lostChoice = (wantSite !== '' && !siteOk) || (wantCategory !== '' && !categoryOk);
      if (lostChoice) {
        droppedChoiceRef.current = { siteId: wantSite, workCategoryId: wantCategory };
        setSelectedSiteId(siteOk ? wantSite : '');
        setSelectedWorkCategoryId(categoryOk ? wantCategory : '');
        setChoicesRefreshWarning(matched
          ? "The job or site you picked isn't available on that date. Pick one below, change the date back, or tap Continue without site & category."
          : "The job and site you picked aren't listed for that date. Change the date back, or tap Continue without site & category.");
        setUnconfirmedRefresh(true);
        return;
      }
      droppedChoiceRef.current = null;
      if (!matched) {
        setSelectedSiteId('');
        setSelectedWorkCategoryId('');
        return;
      }
      const nextSite = wantSite !== ''
        ? wantSite
        : (resolvedChoices.allowedSites.length === 1 ? resolvedChoices.allowedSites[0].id : '');
      const nextCategory = wantCategory !== ''
        ? wantCategory
        : (resolvedChoices.allowedWorkCategories.length === 1 ? resolvedChoices.allowedWorkCategories[0].id : '');
      if (nextSite !== selectedSiteId) setSelectedSiteId(nextSite);
      if (nextCategory !== selectedWorkCategoryId) setSelectedWorkCategoryId(nextCategory);
      return;
    }

    // Either start time moved within the same assignment window (preserve any
    // pending refresh warning and never auto-substitute), or a background
    // refresh changed available choices without moving windows.
    const siteInvalid = selectedSiteId !== ''
      && (resolvedChoices.status !== 'matched' || !resolvedChoices.allowedSites.some((site) => site.id === selectedSiteId));
    const categoryInvalid = selectedWorkCategoryId !== ''
      && (resolvedChoices.status !== 'matched' || !resolvedChoices.allowedWorkCategories.some((cat) => cat.id === selectedWorkCategoryId));
    if (siteInvalid || categoryInvalid) {
      if (siteInvalid) setSelectedSiteId('');
      if (categoryInvalid) setSelectedWorkCategoryId('');
      setChoicesRefreshWarning(
        'Available work sites or categories changed while you were editing. Select a current option below, or confirm submitting without a work site and category.',
      );
      setUnconfirmedRefresh(true);
    }
  }, [completedWork, open, state, recoveryKind, recoveryShiftStartIso, resolvedChoices, selectedSiteId, selectedWorkCategoryId]);

  if (state.status !== 'ready') return null;
  const data = state.data;
  if (!data.canClock || isViewOnly) return null;

  const activeShift = data.activeShift;
  const activeBreak = activeShift?.activeBreak ?? null;
  const defaultDate = data.localDate;
  const activeShiftId = activeShift?.id ?? null;
  const activeBreakId = activeBreak?.id ?? null;
  const hasDifferentShift = target !== null && target.shiftId !== activeShiftId;
  const targetChanged = target === null || hasDifferentShift || target.breakId !== activeBreakId;
  const missedClockOut = recoveryKind === 'missed_clock_out';
  const allowedSites = resolvedChoices.status === 'matched' ? resolvedChoices.allowedSites : [];
  const allowedCategories = resolvedChoices.status === 'matched' ? resolvedChoices.allowedWorkCategories : [];
  const offeredBreakTypes: readonly ClockBreakType[] = data.breakTypes && data.breakTypes.length > 0
    ? data.breakTypes
    : ['unpaid_meal'];
  // The after-lunch relief question is the company's choice (W-B1, off by default): with it off the
  // checkboxes are hidden and no answer is sent, so the company's lunch policy applies.
  const asksMealRelief = data.mealReliefQuestion === true;
  const siteAutoOnly = !unconfirmedRefresh && allowedSites.length === 1 && selectedSiteId === allowedSites[0].id && selectedWorkCategoryId === '';
  const categoryAutoOnly = !unconfirmedRefresh && allowedCategories.length === 1 && selectedWorkCategoryId === allowedCategories[0].id && selectedSiteId === '';
  const partialChoice = !missedClockOut && hasChoices && ((selectedSiteId !== '') !== (selectedWorkCategoryId !== '')) && !siteAutoOnly && !categoryAutoOnly;

  const bindCurrentTarget = (): void => {
    if (hasDifferentShift) {
      setEndDate(defaultDate);
      setEndTime('');
      setReason('');
    }
    if (targetChanged) {
      setActiveBreakEndDate(activeBreak?.startWorkDate ?? defaultDate);
      setActiveBreakEndTime('');
      setActiveBreakFullyRelieved(false);
    }
    setTarget({ shiftId: activeShiftId, breakId: activeBreakId });
    setError(null);
  };

  const openForm = (): void => {
    // Opening (and then cancelling) the form never brings the last confirmation back.
    if (completedWork) clock.clearSavedRecordKind();
    setStartDate((prev) => prev || defaultDate);
    setEndDate((prev) => prev || defaultDate);
    if (missedClockOut && !target) bindCurrentTarget();
    setOpen(true);
    setError(null);
  };

  const addBreakDraft = (): void => {
    if (breaks.length >= MAX_RECOVERY_BREAKS) return;
    const baseDate = startDate || defaultDate;
    const defaultType: ClockBreakType = offeredBreakTypes.includes('unpaid_meal') ? 'unpaid_meal' : offeredBreakTypes[0];
    setError(null);
    setBreaks((current) => [
      ...current,
      {
        id: createActionKey(),
        breakType: defaultType,
        startDate: baseDate,
        startTime: '12:00',
        endDate: baseDate,
        endTime: '12:30',
        fullyRelieved: false,
      },
    ]);
  };

  const handleSubmit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (clock.pendingRecord || clock.recordSubmitting || submitting) return;
    setError(null);

    if (missedClockOut && (!activeShift || targetChanged)) {
      setError('Confirm the current shift before saving a missed clock-out.');
      return;
    }
    const workDate = startDate || defaultDate;
    if (completedWork && startTime !== '' && endTime === startTime) {
      setError('The end time must be different from the start time.');
      return;
    }
    // Logged work ends the same day, or the next day when the end time is earlier.
    const effectiveEndDate = completedWork
      ? (endTime !== '' && startTime !== '' && endTime < startTime ? nextDate(workDate) : workDate)
      : (endDate || defaultDate);
    const outIso = guamLocalToIso(effectiveEndDate, endTime);
    if (!outIso) {
      setError(completedWork ? 'Enter the time you finished.' : 'Enter a valid Guam clock-out date and time.');
      return;
    }

    const inIso = missedClockOut ? null : guamLocalToIso(workDate, startTime);
    if (!missedClockOut && !inIso) {
      setError(completedWork ? 'Enter the date and the time you started.' : 'Enter a valid Guam clock-in date and time.');
      return;
    }
    if (completedWork && Date.parse(outIso) > serverNowMs(data)) {
      setError("That end time hasn't happened yet. For work you're doing now, use Clock in.");
      return;
    }
    if (!missedClockOut && inIso) {
      const inMs = Date.parse(inIso);
      const outMs = Date.parse(outIso);
      if (outMs <= inMs) {
        setError('Clock-out time must be after clock-in time.');
        return;
      }
      if (outMs - inMs > MAX_RECOVERY_SHIFT_MS) {
        setError(completedWork ? 'Logged work cannot be longer than 24 hours.' : 'Recovered shift cannot exceed 24 hours.');
        return;
      }
    }
    if (!missedClockOut && unconfirmedRefresh) {
      setError('Available work sites or categories changed while you were editing. Select a current option or click Continue without site & category before saving.');
      return;
    }
    if (partialChoice) {
      setError('Choose both a site and a job, or leave both blank.');
      return;
    }

    const breakToClose = missedClockOut ? activeBreak : null;
    const activeBreakEndIso = breakToClose ? guamLocalToIso(activeBreakEndDate, activeBreakEndTime) : null;
    if (breakToClose && !activeBreakEndIso) {
      setError('Enter the actual Guam date and time your active break ended.');
      return;
    }
    if (breakToClose && activeBreakEndIso) {
      const breakStartMs = Date.parse(breakToClose.startedAt);
      const breakEndMs = Date.parse(activeBreakEndIso);
      const shiftOutMs = Date.parse(outIso);
      if (!Number.isNaN(breakStartMs) && breakEndMs <= breakStartMs) {
        setError('Active break end time must be after the break started.');
        return;
      }
      if (breakEndMs > shiftOutMs) {
        setError('Active break end time cannot be after clock-out time.');
        return;
      }
    }

    const formattedBreaks: NonNullable<RecoveryInput['breaks']> = [];
    if (!missedClockOut && inIso) {
      const inMs = Date.parse(inIso);
      const outMs = Date.parse(outIso);
      const validatedIntervals: Array<{ startMs: number; endMs: number }> = [];
      for (let idx = 0; idx < breaks.length; idx += 1) {
        const item = breaks[idx];
        const bStart = guamLocalToIso(item.startDate, item.startTime);
        const bEnd = guamLocalToIso(item.endDate, item.endTime);
        if (!bStart || !bEnd) {
          setError('Enter valid Guam dates and times for each break.');
          return;
        }
        const bStartMs = Date.parse(bStart);
        const bEndMs = Date.parse(bEnd);
        if (bEndMs <= bStartMs) {
          setError(`Break ${idx + 1} must end after it starts.`);
          return;
        }
        if (bStartMs < inMs || bEndMs > outMs) {
          setError(`Break ${idx + 1} must fall within the shift window.`);
          return;
        }
        validatedIntervals.push({ startMs: bStartMs, endMs: bEndMs });
        formattedBreaks.push({
          breakType: item.breakType,
          startedAt: bStart,
          endedAt: bEnd,
          ...(item.breakType === 'unpaid_meal' && asksMealRelief ? { fullyRelieved: item.fullyRelieved } : {}),
        });
      }
      validatedIntervals.sort((a, b) => a.startMs - b.startMs || a.endMs - b.endMs);
      for (let idx = 1; idx < validatedIntervals.length; idx += 1) {
        if (validatedIntervals[idx].startMs < validatedIntervals[idx - 1].endMs) {
          setError('Breaks cannot overlap each other.');
          return;
        }
      }
    }

    const includeWorkChoice = !missedClockOut && resolvedChoices.status === 'matched' && selectedSiteId !== '' && selectedWorkCategoryId !== '';

    setSubmitting(true);
    const result = await recoverTime({
      ...(completedWork ? { recoveryKind: 'completed_work' as const } : { recoveryKind, recoverySource }),
      reason,
      shiftId: missedClockOut ? target?.shiftId : null,
      clockedInAt: inIso,
      clockedOutAt: outIso,
      ...(includeWorkChoice ? {
        siteId: selectedSiteId,
        workCategoryId: selectedWorkCategoryId,
        assignmentVersion: resolvedChoices.assignmentVersion,
      } : {}),
      ...(breakToClose ? {
        activeBreakId: target?.breakId,
        activeBreakEndedAt: activeBreakEndIso,
        ...(breakToClose.breakType === 'unpaid_meal' && asksMealRelief ? { activeBreakFullyRelieved } : {}),
      } : {}),
      breaks: formattedBreaks,
    });
    if (result.ok) return;
    setSubmitting(false);
    setError(result.error ?? (completedWork ? 'Could not save this work.' : 'Could not save missed time.'));
  };

  const recoveryWorkChoices = (
    <>
          {recoveryKind === 'outage_shift' && choicesRefreshWarning && (
            <div className="space-y-2 rounded-lg border border-amber-300 bg-amber-50 p-3" role="alert" data-testid="recovery-choices-refresh-warning">
              <p className="text-xs font-medium text-amber-900">{choicesRefreshWarning}</p>
              <EmpButton
                type="button"
                variant="secondary"
                size="sm"
                onClick={() => {
                  setError(null);
                  setSelectedSiteId('');
                  setSelectedWorkCategoryId('');
                  setUnconfirmedRefresh(false);
                  setChoicesRefreshWarning(null);
                  droppedChoiceRef.current = null;
                }}
              >
                Continue without site &amp; category
              </EmpButton>
            </div>
          )}

          {recoveryKind === 'outage_shift' && resolvedChoices.status === 'no_assignment_for_date' && (
            <p
              className="rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-xs text-neutral-700"
              data-testid="recovery-no-assignment-for-date"
            >
              Assignment details for that shift date aren&apos;t available here — you can still submit this shift untagged.
            </p>
          )}

          {recoveryKind === 'outage_shift' && hasChoices && (
            <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3" data-testid="recovery-work-choices">
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <label className="block text-xs font-medium text-neutral-700">
                  Work site (optional)
                  <select
                    aria-label={completedWork ? "Completed work site" : "Recovery work site"}
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    disabled={submitting}
                    value={selectedSiteId}
                    onChange={(e) => {
                      const nextSite = e.target.value;
                      setError(null);
                      // A choice the worker makes replaces anything a date change set aside.
                      droppedChoiceRef.current = null;
                      setSelectedSiteId(nextSite);
                      if (unconfirmedRefresh && nextSite !== '' && selectedWorkCategoryId !== '') {
                        setUnconfirmedRefresh(false);
                        setChoicesRefreshWarning(null);
                      }
                    }}
                  >
                    <option value="">No site selected</option>
                    {allowedSites.map((site) => (
                      <option key={site.id} value={site.id}>
                        {site.name}{site.isPrimary ? ' (Primary)' : ''}
                      </option>
                    ))}
                  </select>
                </label>

                <label className="block text-xs font-medium text-neutral-700">
                  Job (optional)
                  <select
                    aria-label={completedWork ? "Job for completed work" : "Job for missed time"}
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    disabled={submitting}
                    value={selectedWorkCategoryId}
                    onChange={(e) => {
                      const nextCategory = e.target.value;
                      setError(null);
                      droppedChoiceRef.current = null;
                      setSelectedWorkCategoryId(nextCategory);
                      if (unconfirmedRefresh && selectedSiteId !== '' && nextCategory !== '') {
                        setUnconfirmedRefresh(false);
                        setChoicesRefreshWarning(null);
                      }
                    }}
                  >
                    <option value="">No job selected</option>
                    {allowedCategories.map((category) => (
                      <option key={category.id} value={category.id}>
                        {category.name}
                      </option>
                    ))}
                  </select>
                </label>
              </div>
              {partialChoice && (
                <p className="text-xs text-amber-800">Choose both a site and a job, or leave both blank.</p>
              )}
              {siteAutoOnly && (
                <p className="text-xs text-neutral-600">
                  Choose a job for this shift at {allowedSites[0].name}, or leave it blank.
                </p>
              )}
              {categoryAutoOnly && (
                <p className="text-xs text-neutral-600">
                  Choose a site for this shift under {allowedCategories[0].name}, or leave it blank.
                </p>
              )}
            </div>
          )}
    </>
  );
  const recoveryBreaks = (
    <>
          {recoveryKind === 'outage_shift' && (
            <div className="space-y-2">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="text-xs font-medium text-neutral-700">Breaks (optional)</span>
                <button
                  type="button"
                  disabled={submitting || breaks.length >= MAX_RECOVERY_BREAKS}
                  className="inline-flex min-h-[44px] items-center gap-1 rounded-lg px-2 text-xs font-medium text-neutral-800 underline disabled:opacity-50"
                  onClick={addBreakDraft}
                >
                  <Plus aria-hidden="true" className="size-3.5" />
                  Add break
                </button>
              </div>
              {breaks.length >= MAX_RECOVERY_BREAKS && (
                <p className="text-xs text-neutral-600">You can record up to {MAX_RECOVERY_BREAKS} breaks per shift.</p>
              )}
              {breaks.map((item, idx) => (
                <div key={item.id} className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                  <div className="flex items-center justify-between gap-2">
                    <select
                      aria-label={`Break ${idx + 1} type`}
                      className="min-h-[44px] rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                      value={item.breakType}
                      onChange={(e) => {
                        const next = e.target.value as ClockBreakType;
                        setError(null);
                        setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, breakType: next } : row));
                      }}
                    >
                      {offeredBreakTypes.map((type) => (
                        <option key={type} value={type}>
                          {breakTypeLabel(type)}
                        </option>
                      ))}
                    </select>
                    <button
                      type="button"
                      className="inline-flex min-h-[44px] min-w-[44px] items-center justify-center rounded-lg text-xs text-red-700 hover:bg-red-50"
                      aria-label={`Remove break ${idx + 1}`}
                      onClick={() => {
                        setError(null);
                        setBreaks((curr) => curr.filter((row) => row.id !== item.id));
                      }}
                    >
                      <Trash2 aria-hidden="true" className="size-4" />
                    </button>
                  </div>
                  <div className="grid gap-2 sm:grid-cols-2">
                    {(['start', 'end'] as const).map((endpoint) => (
                      <div key={endpoint} className="space-y-1.5">
                        <p className="text-xs font-medium text-neutral-700">{endpoint === 'start' ? 'Start' : 'End'} (Guam time)</p>
                        <input
                          type="date"
                          required
                          aria-label={`Break ${idx + 1} ${endpoint} date`}
                          className="min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                          value={endpoint === 'start' ? item.startDate : item.endDate}
                          onChange={(e) => {
                            setError(null);
                            setBreaks((curr) => curr.map((row) => row.id === item.id
                              ? { ...row, [`${endpoint}Date`]: e.target.value }
                              : row));
                          }}
                        />
                        <input
                          type="time"
                          required
                          aria-label={`Break ${idx + 1} ${endpoint} time`}
                          className="min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                          value={endpoint === 'start' ? item.startTime : item.endTime}
                          onChange={(e) => {
                            setError(null);
                            setBreaks((curr) => curr.map((row) => row.id === item.id
                              ? { ...row, [`${endpoint}Time`]: e.target.value }
                              : row));
                          }}
                        />
                      </div>
                    ))}
                  </div>
                  {item.breakType === 'unpaid_meal' && !asksMealRelief && (
                    <p className="text-xs text-neutral-600">
                      Lunch is unpaid, whatever its length.
                    </p>
                  )}
                  {item.breakType === 'unpaid_meal' && asksMealRelief && (
                    <div className="space-y-1">
                      <label className="flex min-h-[44px] items-center gap-2 text-xs text-neutral-700">
                        <input
                          type="checkbox"
                          checked={item.fullyRelieved}
                          onChange={(e) => {
                            setError(null);
                            setBreaks((curr) => curr.map((row) => row.id === item.id ? { ...row, fullyRelieved: e.target.checked } : row));
                          }}
                        />
                        <span>Fully relieved of all duty (uninterrupted)</span>
                      </label>
                      <p className="text-xs text-neutral-600">
                        Unpaid only if off duty for the whole lunch; an interrupted lunch stays paid.
                      </p>
                    </div>
                  )}
                </div>
              ))}
            </div>
          )}
    </>
  );

  const overnightEntry = completedWork && startTime !== '' && endTime !== '' && endTime < startTime;

  if (completedWork) {
    return (
      <Card title="Log completed work">
        <div ref={cardRef}>
          {!open && completedSavedNotice && (
            <div
              ref={completedSavedRef}
              tabIndex={-1}
              role="status"
              className="mb-3 flex items-start gap-2 rounded-lg border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-900 outline-none"
              data-testid="completed-work-saved"
            >
              <CheckCircle2 aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
              <span>{completedSavedNotice} It&apos;s listed under Recent shifts.</span>
            </div>
          )}
          {!open ? (
            <div className="space-y-3">
              <p className="text-sm text-neutral-700">
                {words('Finished a shift or job without clocking in? Log it here. It goes to your manager for approval before it counts toward pay.')}
              </p>
              <EmpButton variant="secondary" size="sm" onClick={openForm}>
                <ClipboardList aria-hidden="true" className="size-4" />
                Log completed work
              </EmpButton>
            </div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4" aria-label="Log completed work" data-testid="completed-work-form">
              <label className="block text-xs font-medium text-neutral-700">
                Date (Guam time)
                <input
                  type="date"
                  required
                  className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                  value={startDate}
                  onChange={(e) => {
                    setError(null);
                    setStartDate(e.target.value);
                  }}
                />
              </label>
              <div className="grid grid-cols-2 gap-3">
                <label className="block text-xs font-medium text-neutral-700">
                  Start time
                  <input
                    type="time"
                    required
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    value={startTime}
                    onChange={(e) => {
                      setError(null);
                      setStartTime(e.target.value);
                    }}
                  />
                </label>
                <label className="block text-xs font-medium text-neutral-700">
                  End time
                  <input
                    type="time"
                    required
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    value={endTime}
                    onChange={(e) => {
                      setError(null);
                      setEndTime(e.target.value);
                    }}
                  />
                </label>
              </div>
              {overnightEntry && <p className="emp-hint" data-testid="completed-work-overnight">Ends the next day.</p>}
              {recoveryWorkChoices}
              {recoveryBreaks}
              <label className="block text-xs font-medium text-neutral-700">
                Note (optional)
                <textarea
                  rows={2}
                  maxLength={1000}
                  className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                  placeholder="What you did, for example a site visit"
                  value={reason}
                  onChange={(e) => {
                    setError(null);
                    setReason(e.target.value);
                  }}
                />
              </label>
              {error && <FormMessage tone="bad">{error}</FormMessage>}
              <div className="flex flex-wrap gap-2">
                <EmpButton
                  type="submit"
                  size="sm"
                  disabled={submitting || clock.recordSubmitting || !!clock.pendingRecord}
                >
                  <CheckCircle2 aria-hidden="true" className="size-4" />
                  {submitting ? 'Sending…' : 'Send for approval'}
                </EmpButton>
                <EmpButton variant="secondary" type="button" size="sm" disabled={submitting} onClick={() => setOpen(false)}>
                  Cancel
                </EmpButton>
              </div>
            </form>
          )}
        </div>
      </Card>
    );
  }

  return (
    <Card title="Fix a missed punch">
      <div ref={cardRef}>
      {!open ? (
        <div className="space-y-3">
          <p className="text-sm text-neutral-700">
            Forgot to clock in or out, or the time clock was down? Add the time you worked and what happened. Use Guam time.
          </p>
          <EmpButton variant="secondary" size="sm" onClick={openForm}>
            <Wrench aria-hidden="true" className="size-4" />
            Add missed time
          </EmpButton>
        </div>
      ) : (
        <form onSubmit={handleSubmit} className="space-y-4">
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <label className="block text-xs font-medium text-neutral-700">
              What to fix
              <select
                className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                value={recoveryKind}
                onChange={(e) => {
                  const nextKind = e.target.value as ClockRecoveryKind;
                  setError(null);
                  setRecoveryKind(nextKind);
                  if (nextKind !== 'outage_shift' && recoverySource === 'location_blocked') setRecoverySource('missed_punch');
                  if (nextKind === 'missed_clock_out' && target === null) bindCurrentTarget();
                }}
              >
                <option value="outage_shift">A shift I missed</option>
                {(activeShift || missedClockOut) && <option value="missed_clock_out">A clock-out I missed</option>}
              </select>
            </label>

            <label className="block text-xs font-medium text-neutral-700">
              Why it was missed
              <select
                className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                value={recoverySource}
                onChange={(e) => {
                  setError(null);
                  setRecoverySource(e.target.value as ClockRecoverySource);
                }}
              >
                <option value="outage">Time clock was down</option>
                <option value="missed_punch">Missed punch</option>
                <option value="device_offline">My device was offline</option>
                {locationRulesOn && recoveryKind === 'outage_shift' && (
                  <option value="location_blocked">Location blocked my clock-in</option>
                )}
              </select>
            </label>
          </div>

          {missedClockOut && !activeShift && (
            <FormMessage tone="bad">There is no active shift to close. Choose A shift I missed to add it instead.</FormMessage>
          )}
          {missedClockOut && activeShift && targetChanged && (
            <div className="space-y-2">
              <FormMessage tone="bad">
                {hasDifferentShift ? 'The active shift changed.' : 'The active break changed.'} Confirm the shift that started at{' '}
                {formatClockDateTime(activeShift.clockedInAt, activeShift.timezone)} before saving.
              </FormMessage>
              <EmpButton variant="secondary" type="button" size="sm" onClick={bindCurrentTarget}>
                Use current shift
              </EmpButton>
            </div>
          )}
          {missedClockOut && activeShift?.workChoice && !targetChanged && (
            <p className="rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-xs text-neutral-700">
              Recorded at clock-in: {activeShift.workChoice.siteName} · {activeShift.workChoice.workCategoryName}
            </p>
          )}

          {missedClockOut && activeBreak && !targetChanged && (
            <div className="space-y-2 rounded-lg border border-amber-200 bg-amber-50/60 p-3">
              <p className="text-xs font-medium text-amber-900">
                Active {breakName(activeBreak)} started at {formatClockTime(activeBreak.startedAt, activeBreak.timezone)}. Enter when it actually ended:
              </p>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end date (Guam time)
                  <input
                    type="date"
                    required
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    value={activeBreakEndDate}
                    onChange={(e) => {
                      setError(null);
                      setActiveBreakEndDate(e.target.value);
                    }}
                  />
                </label>
                <label className="block text-xs font-medium text-neutral-700">
                  Active break end time (Guam time)
                  <input
                    type="time"
                    required
                    className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                    value={activeBreakEndTime}
                    onChange={(e) => {
                      setError(null);
                      setActiveBreakEndTime(e.target.value);
                    }}
                  />
                </label>
              </div>
              {activeBreak.breakType === 'unpaid_meal' && asksMealRelief && (
                <label className="flex min-h-[44px] items-center gap-2 text-xs text-neutral-800">
                  <input
                    type="checkbox"
                    checked={activeBreakFullyRelieved}
                    onChange={(e) => {
                      setError(null);
                      setActiveBreakFullyRelieved(e.target.checked);
                    }}
                  />
                  <span>Fully off duty for the whole lunch, with no interruptions</span>
                </label>
              )}
            </div>
          )}

          {recoveryKind === 'outage_shift' && (
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <label className="block text-xs font-medium text-neutral-700">
                Clock-in date (Guam time)
                <input
                  type="date"
                  required
                  className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                  value={startDate}
                  onChange={(e) => {
                    setError(null);
                    setStartDate(e.target.value);
                  }}
                />
              </label>
              <label className="block text-xs font-medium text-neutral-700">
                Clock-in time (Guam time)
                <input
                  type="time"
                  required
                  className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                  value={startTime}
                  onChange={(e) => {
                    setError(null);
                    setStartTime(e.target.value);
                  }}
                />
              </label>
            </div>
          )}

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <label className="block text-xs font-medium text-neutral-700">
              Clock-out date (Guam time)
              <input
                type="date"
                required
                className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                value={endDate}
                onChange={(e) => {
                  setError(null);
                  setEndDate(e.target.value);
                }}
              />
            </label>
            <label className="block text-xs font-medium text-neutral-700">
              Clock-out time (Guam time)
              <input
                ref={endTimeRef}
                type="time"
                required
                className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
                value={endTime}
                onChange={(e) => {
                  setError(null);
                  setEndTime(e.target.value);
                }}
              />
            </label>
          </div>

          {recoveryWorkChoices}
          {recoveryBreaks}

          <label className="block text-xs font-medium text-neutral-700">
            What happened
            <textarea
              required
              rows={2}
              className="mt-1 min-h-[44px] w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
              placeholder={recoverySource === 'location_blocked' ? 'Where you worked and why the phone placed you off site' : 'For example, I forgot to clock in at 8:00'}
              value={reason}
              onChange={(e) => {
                setError(null);
                setReason(e.target.value);
              }}
            />
          </label>

          {error && <FormMessage tone="bad">{error}</FormMessage>}

          <div className="flex flex-wrap gap-2">
            <EmpButton
              type="submit"
              size="sm"
              disabled={submitting || clock.recordSubmitting || !!clock.pendingRecord || (missedClockOut && (!activeShift || targetChanged))}
            >
              <Wrench aria-hidden="true" className="size-4" />
              {submitting ? 'Saving…' : 'Save missed time'}
            </EmpButton>
            <EmpButton variant="secondary" type="button" size="sm" disabled={submitting} onClick={() => setOpen(false)}>
              Cancel
            </EmpButton>
          </div>
        </form>
      )}
      </div>
    </Card>
  );
}

/** Dedicated /clock screen with current shift status, break controls, manual recovery, and saved shift/punch history. */
/** The Recent shifts card's id: "View time history" on Home opens the clock screen there. */
const RECENT_SHIFTS_ID = 'recent-shifts';

/** Once the shifts are on screen, scrolls to the Recent shifts card and moves focus to its heading. */
function useOpenAtRecentShifts(ready: boolean): void {
  const { hash } = useLocation();
  const wanted = hash === `#${RECENT_SHIFTS_ID}`;
  const done = useRef(false);
  useEffect(() => {
    if (!wanted || !ready || done.current) return;
    done.current = true;
    const card = document.getElementById(RECENT_SHIFTS_ID);
    const heading = card?.querySelector<HTMLElement>('h2');
    if (!card || !heading) return;
    heading.tabIndex = -1;
    heading.focus({ preventScroll: true });
    card.scrollIntoView?.({ block: 'start' });
  }, [wanted, ready]);
}

export function ClockScreen(): ReactElement {
  const clock = usePhoneClock(true);
  useOpenAtRecentShifts(clock.state.status !== 'loading');
  const clockRevision = useClockRevision(clock.state);
  const entryChanges = useEntryChanges(clock.enabled);
  const { refresh: refreshEntryChanges } = entryChanges;
  const { refresh: refreshClock, linkId } = clock;
  // A newly saved record can change what each shift allows.
  const firstSavedKey = useRef(clock.savedRecordKey);
  useEffect(() => {
    if (clock.savedRecordKey === firstSavedKey.current) return;
    firstSavedKey.current = clock.savedRecordKey;
    void refreshEntryChanges();
  }, [clock.savedRecordKey, refreshEntryChanges]);
  // Where the last withdrawn entry sat, so its outcome shows in that spot
  // instead of the row silently closing up.
  const [withdrawnSpot, setWithdrawnSpot] = useState<{ linkId: string; shiftId: string; index: number } | null>(null);
  // After a withdrawal or change request saves, both lists refresh in place,
  // so the page neither blanks nor jumps. The screen (not the closed form)
  // moves focus to the result once fresh data is on screen: the new request's
  // status, or the note where the withdrawn entry was.
  const entryFocusRef = useRef<{ shiftId: string; kind: 'withdraw' | 'change'; staleClock: unknown; staleChanges: unknown } | null>(null);
  const onEntryChanged = useCallback((shiftId: string, kind: 'withdraw' | 'change') => {
    entryFocusRef.current = { shiftId, kind, staleClock: clock.state, staleChanges: entryChanges.state };
    if (kind === 'withdraw' && clock.state.status === 'ready') {
      setWithdrawnSpot({ linkId, shiftId, index: clock.state.data.recentShifts.findIndex((shift) => shift.id === shiftId) });
    }
    void refreshEntryChanges();
    void refreshClock();
  }, [refreshEntryChanges, refreshClock, linkId, clock.state, entryChanges.state]);
  useEffect(() => {
    const request = entryFocusRef.current;
    if (!request) return;
    if (clock.state.status === 'error' || entryChanges.state.status === 'error') {
      entryFocusRef.current = null;
      return;
    }
    if (clock.state.status !== 'ready' || entryChanges.state.status !== 'ready') return;
    if (clock.state === request.staleClock || entryChanges.state === request.staleChanges) return;
    entryFocusRef.current = null;
    // Focus only fell to the page when the form closed or its row went away.
    // If the person has since moved on to another control, leave them there.
    const active = document.activeElement;
    if (active && active !== document.body && active.isConnected) return;
    const controls = Array.from(document.querySelectorAll<HTMLElement>('[data-testid^="entry-changes-"]'))
      .find((element) => element.dataset.testid === `entry-changes-${request.shiftId}`);
    const target = request.kind === 'withdraw'
      ? document.querySelector<HTMLElement>('[data-testid="entry-just-withdrawn"]')
      : controls?.querySelector<HTMLElement>('[data-testid="entry-change-status"]');
    // If the result is not listed, the shift's own next action is the closest place.
    const place = target ?? controls?.querySelector<HTMLElement>('button');
    place?.focus({ preventScroll: true });
    // Only as far as it takes to see it, and not at all when it is already in view.
    place?.scrollIntoView?.({ block: 'nearest' });
  }, [clock.state, entryChanges.state]);
  const recentShifts = clock.state.status === 'ready' ? clock.state.data.recentShifts : [];
  const reportableLunches = clock.state.status === 'ready' ? clock.state.data.reportableLunches ?? [] : [];
  const withdrawnAt = withdrawnSpot?.linkId === linkId && clock.state.status === 'ready' && !recentShifts.some((shift) => shift.id === withdrawnSpot.shiftId)
    ? Math.min(Math.max(withdrawnSpot.index, 0), recentShifts.length)
    : null;
  const withdrawnNote = (
    <li
      key="just-withdrawn"
      tabIndex={-1}
      data-testid="entry-just-withdrawn"
      className="scroll-mb-28 scroll-mt-4 rounded-xl border border-dashed border-neutral-300 bg-neutral-50 p-3.5 text-sm text-neutral-700"
    >
      Entry withdrawn. It no longer counts toward your hours, and it stays listed under Withdrawn entries.
    </li>
  );
  const entryChangesByShift = entryChanges.state.status === 'ready' ? entryChanges.state.data.shifts : {};
  // A decision can arrive after its shift has rolled out of Recent shifts.
  const changeDecisions = Object.entries(entryChangesByShift).flatMap(([shiftId, { changeRequest, effective }]) =>
    changeRequest?.status === 'approved' || changeRequest?.status === 'rejected'
      ? [{
          request: changeRequest,
          shiftDate: effective.clockedInAt,
          shiftId: Number(shiftId),
          answeredAt: Date.parse(changeRequest.decidedAt ?? changeRequest.requestedAt),
        }]
      : [],
  ).sort((a, b) => b.answeredAt - a.answeredAt || b.shiftId - a.shiftId);
  const [searchParams] = useSearchParams();
  // The location preset belongs to the saved-record count it was asked at, so
  // once a record saves it is spent and the card does not pop back open.
  const [locationRecoveryAt, setLocationRecoveryAt] = useState<{ savedKey: string | null } | null>(
    () => (searchParams.get('recover') === 'location_blocked' ? { savedKey: null } : null),
  );
  const locationRecovery = locationRecoveryAt !== null && locationRecoveryAt.savedKey === clock.savedRecordKey;
  // "I stopped earlier" opens the missed clock-out form, spent the same way.
  const [stoppedEarlierAt, setStoppedEarlierAt] = useState<{ savedKey: string | null } | null>(
    () => (searchParams.get('recover') === 'missed_clock_out' ? { savedKey: null } : null),
  );
  const stoppedEarlier = stoppedEarlierAt !== null && stoppedEarlierAt.savedKey === clock.savedRecordKey;
  const [recoveryOpenCount, setRecoveryOpenCount] = useState(0);
  const recoverLocation = (): void => {
    setStoppedEarlierAt(null);
    setLocationRecoveryAt({ savedKey: clock.savedRecordKey });
    setRecoveryOpenCount((count) => count + 1);
  };
  const recordEarlierStop = (): void => {
    setLocationRecoveryAt(null);
    setStoppedEarlierAt({ savedKey: clock.savedRecordKey });
    setRecoveryOpenCount((count) => count + 1);
  };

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
  const cutoffAvailable = clock.state.status === 'ready' && clock.state.data.cutoffControlsEnabled === true;

  return (
    <Page title="Time clock" before={back}>
      <Card title="Current status">
        <ClockActionControls clock={clock} showHistoryLink={false} onRecoverLocation={recoverLocation} onStoppedEarlier={recordEarlierStop} />
        <PhoneCutoffNoticeBlock available={cutoffAvailable} refreshKey={clockRevision} />
      </Card>

      {changeDecisions.length > 0 && (
        <Card title="Time change answers">
          <ul className="space-y-2">
            {changeDecisions.slice(0, 3).map(({ request, shiftDate }) => {
              const chip = changeRequestChip(request);
              return (
                <li key={request.id} className="space-y-1 break-words text-sm text-neutral-700">
                  <div className="flex flex-wrap items-center gap-2">
                    <span>Shift starting {formatClockDateTime(shiftDate)}</span>
                    <Chip tone={chip.tone}>{chip.label}</Chip>
                  </div>
                  {request.decisionReason && <p>Reviewer note: {request.decisionReason}</p>}
                </li>
              );
            })}
          </ul>
          {changeDecisions.length > 3 && (
            <p className="mt-3 text-sm text-neutral-700">For older answers, check the shift’s card if it’s still listed under Recent shifts.</p>
          )}
        </Card>
      )}

      {canEdit && (clock.pendingRecord || clock.recordRetryError) && (
        <Card title="Confirm saved time">
          {clock.pendingRecord ? (
            <>
              <p className="text-sm text-neutral-700">Confirm whether your previous request saved. Retrying sends the same request.</p>
              <EmpButton variant="secondary" className="emp-btn-small mt-2" disabled={clock.recordSubmitting} onClick={() => void clock.retryRecord()}>
                {clock.recordSubmitting ? 'Saving…' : `Retry ${clock.pendingRecord.action === 'exception' ? 'note' : clock.pendingRecord.action}`}
              </EmpButton>
            </>
          ) : null}
          {clock.recordRetryError && <FormMessage tone="bad">{clock.recordRetryError}</FormMessage>}
        </Card>
      )}

      {clock.state.status === 'ready' && Boolean(clock.state.data.practiceChoices?.clients.length) && (
        <Card title="Work details">
          <p className="text-sm text-neutral-700">
            Log your day by client and task, or split a finished shift across clients. This describes time you already clocked. To add paid time you didn&apos;t clock, use Log completed work.
          </p>
          <Link to={WORK_LINES_PATH} className="emp-btn emp-btn-secondary emp-btn-small mt-3" onClick={focusHeadingOnNextScreen}>
            <ClipboardList aria-hidden="true" className="size-4" />
            Log my day or split a shift
          </Link>
        </Card>
      )}

      {clock.state.status === 'ready' && (
        <Card title="My hours">
          <p className="text-sm text-neutral-700">See your hours for a pay period, and download them.</p>
          <Link to={WORK_SUMMARY_PATH} className="emp-btn emp-btn-secondary emp-btn-small mt-3" onClick={focusHeadingOnNextScreen}>
            <ChartColumn aria-hidden="true" className="size-4" />
            See my hours
          </Link>
        </Card>
      )}

      <ManualRecoveryCard
        key={`completed:${clock.linkId}:${clock.savedRecordKey}`}
        clock={clock}
        entry="completed_work"
      />

      <ManualRecoveryCard
        key={`${clock.linkId}:${clock.savedRecordKey}:${recoveryOpenCount}`}
        clock={clock}
        presetLocationBlocked={locationRecovery}
        presetMissedClockOut={stoppedEarlier}
      />

      <Card title="Recent shifts" id={RECENT_SHIFTS_ID}>
        {clock.state.status === 'loading' ? (
          <SkeletonRows rows={3} label="Loading your recent shifts" />
        ) : clock.state.status === 'error' ? (
          <LoadProblem kind={clock.state.kind} onRetry={clock.reload} what="your recent shifts" />
        ) : recentShifts.length === 0 && withdrawnAt === null ? (
          <Placeholder icon={History} title="No shifts recorded yet">
            <p>Your saved clock-ins and clock-outs will show here.</p>
          </Placeholder>
        ) : (
          <ul className="space-y-3" aria-label="Recent shifts">
            {recentShifts.map((shift, index) => (
              <Fragment key={`${clock.linkId}:${shift.id}:${clock.savedRecordKey}`}>
                {withdrawnAt === index && withdrawnNote}
                <ShiftHistoryRow
                  shift={shift}
                  canEdit={canEdit}
                  recordPending={!!clock.pendingRecord || clock.recordSubmitting}
                  onRecordException={clock.recordException}
                  entryChanges={entryChangesByShift[shift.id]}
                  onEntryChanged={onEntryChanged}
                  reportableLunches={reportableLunches.filter((lunch) => lunch.shiftId === shift.id)}
                  lunchReports={clock.lunchReports}
                  onReportWorkedLunch={clock.reportWorkedLunch}
                />
              </Fragment>
            ))}
            {withdrawnAt === recentShifts.length && withdrawnNote}
          </ul>
        )}
        {entryChanges.state.status === 'ready' && <WithdrawnEntriesList entries={entryChanges.state.data.withdrawnEntries} />}
      </Card>
    </Page>
  );
}
