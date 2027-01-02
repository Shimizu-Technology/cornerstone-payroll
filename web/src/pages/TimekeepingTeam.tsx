import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Link } from 'react-router';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { ForgottenClockOut } from '@/components/timekeeping/ForgottenClockOut';
import { ReviewerNeeded } from '@/components/timekeeping/ReviewerNeeded';
import { ShortLunchNote } from '@/components/timekeeping/ShortLunchNote';
import { LiveDuration } from '@/components/timekeeping/LiveDuration';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { controlClassName } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { formatGuamInstant } from '@/lib/guam-instant';
import { monotonicNowMs } from '@/lib/live-elapsed';
import { notifyTimekeepingLiveChange, subscribeTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { resolveWorkChoicesAt, singleChoiceDefaults, type WorkChoiceCatalog } from '@/lib/timekeeping-work-choices';
import { ApiError } from '@/services/api';
import { breakSecondsAsOf, formatBreakLabel, formatStaleReason, formatWorkingSince, isForgottenClockOut } from '@/services/timekeeping-today';
import {
  formatBoardDay,
  formatGuamTime,
  formatHours,
  formatShiftRange,
  guamLocalToIso,
  isoToGuamLocal,
  timekeepingScheduleApi,
  clientTimekeepingScheduleApi,
  type RecordableWorker,
  type RecoverySource,
  type RefusedClockIn,
  type StaffAssistedBreakInput,
  type StaffAssistedBreakOption,
  type StaffAssistedBreakType,
  type TeamActivity,
  type WhosWorking,
  type WorkerWorkChoices,
} from '@/services/timekeeping-schedule';

const REFRESH_MS = 30_000;

const NOT_CLOCKED_IN_LABELS = { starting: 'Starting now', late: 'Late, not clocked in', missed: 'Missed', upcoming: 'Upcoming' } as const;
const REFUSAL_LABELS = { clock_in_too_early: 'Too early', scheduled_shift_ended: 'After shift', schedule_required: 'No shift scheduled' } as const;

// What the reviewer needs to know about a refused clock-in. The stored
// message is addressed to the worker ("Ask your manager…"), so it is not shown.
function refusalDescription(refusal: RefusedClockIn): string {
  if (refusal.code === 'schedule_required') return 'Tried to clock in with no shift scheduled that day, and a schedule is required.';
  const shift = refusal.scheduled_shift;
  const range = shift ? ` the ${formatShiftRange(shift.starts_at, shift.ends_at)} shift` : ' the scheduled shift';
  return refusal.code === 'clock_in_too_early'
    ? `Tried to clock in before the early window for${range}.`
    : `Tried to clock in after${range} ended.`;
}

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function accessMessage(err: unknown, fallback: string): string {
  const code = errorCode(err);
  if (code === 'review_unauthorized') return 'You are not authorized to view team timekeeping activity for this company.';
  return err instanceof Error ? err.message : fallback;
}

function newActionKey(): string {
  return `staff-${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`}`;
}

interface RecordTarget {
  employeeId: number | null;
  name: string;
  refusal: RefusedClockIn | null;
}

interface StaffAssistedBreakDraft {
  id: string;
  breakType: StaffAssistedBreakType;
  startLocal: string;
  endLocal: string;
  fullyRelieved: boolean;
}

const MAX_RECORD_BREAKS = 10;
const MAX_RECORD_SHIFT_MS = 24 * 3600 * 1000;

function toWorkChoiceCatalog(choices: WorkerWorkChoices | undefined): WorkChoiceCatalog | undefined {
  if (!choices) return undefined;
  return {
    assignmentVersion: choices.assignment_version,
    allowedSites: choices.allowed_sites.map((site) => ({
      id: site.id,
      name: site.name,
      isPrimary: site.is_primary === true,
    })),
    allowedWorkCategories: choices.allowed_work_categories.map((cat) => ({
      id: cat.id,
      name: cat.name,
    })),
    ...(choices.history ? {
      history: choices.history.map((snap) => ({
        assignmentVersion: snap.assignment_version,
        effectiveFrom: snap.effective_from,
        effectiveTo: snap.effective_to,
        allowedSites: snap.allowed_sites.map((site) => ({
          id: site.id,
          name: site.name,
          isPrimary: site.is_primary === true,
        })),
        allowedWorkCategories: snap.allowed_work_categories.map((cat) => ({
          id: cat.id,
          name: cat.name,
        })),
      })),
    } : {}),
  };
}

function defaultBreakWindow(shiftStart: string, shiftEnd: string): { startLocal: string; endLocal: string } {
  const dateMatch = shiftStart.match(/^(\d{4}-\d{2}-\d{2})T/);
  if (!dateMatch) return { startLocal: '', endLocal: '' };
  const lunchStart = `${dateMatch[1]}T12:00`;
  const lunchEnd = `${dateMatch[1]}T12:30`;
  const startIso = guamLocalToIso(shiftStart);
  const endIso = guamLocalToIso(shiftEnd);
  const lunchStartIso = guamLocalToIso(lunchStart);
  const lunchEndIso = guamLocalToIso(lunchEnd);
  if (startIso && endIso && lunchStartIso && lunchEndIso) {
    const startMs = Date.parse(startIso);
    const endMs = Date.parse(endIso);
    if (Date.parse(lunchStartIso) >= startMs && Date.parse(lunchEndIso) <= endMs) {
      return { startLocal: lunchStart, endLocal: lunchEnd };
    }
  }
  return { startLocal: '', endLocal: '' };
}

// A live punch a reviewer makes for a worker (p2.09): clock in, or clock out
// of the open shift now or at the corrected time they actually stopped.
type PunchTarget =
  | { kind: 'in'; employeeId: number; name: string }
  | { kind: 'out'; employeeId: number; name: string; shiftId: string; workingSince: string; forgotten: boolean };

// A work category switch the worker missed on their open shift (p3.02).
interface SwitchTarget {
  employeeId: number;
  name: string;
  shiftId: string;
  currentName: string | null;
  categories: { id: string; name: string }[];
}

// A live break start or end recorded by a reviewer on an active shift.
interface BreakTarget {
  kind: 'start' | 'end';
  employeeId: number;
  name: string;
  shiftId: string;
  clockedInAt: string;
  /** When the board was answered, so a start on an earlier day names its day. */
  asOf: string;
  onBreakSince?: string | null;
  activeBreakType?: StaffAssistedBreakType | null;
}

function breakTypeLabel(breakType: StaffAssistedBreakType | string | null | undefined): string {
  switch (breakType) {
    case 'unpaid_meal':
      return 'Lunch';
    case 'on_duty_meal':
      return 'On-duty meal';
    case 'paid_rest':
      return 'Short break';
    default:
      return 'Break';
  }
}

const BUILT_IN_OPTION_NAMES: Record<StaffAssistedBreakType, string> = {
  paid_rest: 'Short break',
  unpaid_meal: 'Lunch',
  on_duty_meal: 'On-duty meal',
};

/**
 * The breaks a manager can start (W-B): the company's configured options, or,
 * from an older payload with only break_types, one built-in option per kind.
 */
function offeredBreakOptions(
  options: readonly StaffAssistedBreakOption[] | undefined,
  kinds: readonly StaffAssistedBreakType[] | undefined,
): StaffAssistedBreakOption[] {
  if (options) return [...options];
  return (kinds ?? ['unpaid_meal']).map((kind) => ({
    id: `built_in:${kind}`,
    company_break_type_id: null,
    built_in_key: kind,
    name: BUILT_IN_OPTION_NAMES[kind],
    kind,
    paid: kind !== 'unpaid_meal',
    expected_minutes: 0,
  }));
}

function breakOptionLabel(option: StaffAssistedBreakOption): string {
  const length = option.expected_minutes > 0 ? `${option.expected_minutes} min, ` : '';
  if (option.kind === 'unpaid_meal') {
    return `${option.name} (${length}unpaid)`;
  }
  return `${option.name} (${length}paid)`;
}

function breakErrorMessage(err: unknown): string {
  const code = errorCode(err);
  if (code === 'action_key_conflict') return 'This break update was already submitted with different details. Check the time and reason, then try again.';
  if (code === 'period_locked') return 'That time is in a locked period. Ask an organization admin to unlock it or correct it in shift review.';
  if (code === 'already_on_break') return 'This worker is already on a break. Refresh Who’s working to see their current status.';
  if (code === 'not_on_break') return 'This worker is not currently on a break. Refresh Who’s working to see their current status.';
  if (code === 'shift_not_active') return err instanceof Error ? err.message : 'This shift is no longer active.';
  return err instanceof Error ? err.message : 'Could not save the break update.';
}

function guamNowLocal(): string {
  return isoToGuamLocal(new Date().toISOString());
}

const CLIENT_LOCKED_MESSAGE = 'Open Review shifts to unlock the period or correct the shift with a reason.';

function punchErrorMessage(err: unknown): string {
  const code = errorCode(err);
  if (code === 'action_key_conflict') return 'This punch was already submitted with different details. Check the time and reason, then try again.';
  if (code === 'period_locked') return 'That time is in a locked period. Ask an organization admin to unlock it or correct it in shift review.';
  if (code === 'already_clocked_in') {
    return 'This worker is already clocked in. Refresh Who’s working. If the shift still isn’t listed, ask a manager who can see it to check the clock-in.';
  }
  if (code === 'shift_not_active') return err instanceof Error ? err.message : 'This shift was already clocked out.';
  return err instanceof Error ? err.message : 'Could not save the punch.';
}

/** "Mon, Dec 21" for a Guam work date. */
function shortLunchDay(isoDay: string): string {
  const [year, month, day] = isoDay.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', timeZone: 'UTC' })
    .format(new Date(Date.UTC(year, month - 1, day)));
}

export default function TimekeepingTeam({ audience = 'staff' }: { audience?: 'staff' | 'client' }): ReactElement {
  const workspaceApi = audience === 'client' ? clientTimekeepingScheduleApi : timekeepingScheduleApi;
  const [working, setWorking] = useState<WhosWorking | null>(null);
  // When the Who's working answer arrived (not the slower weekly activity beside it): its times are
  // as of then, and the live durations count on from there.
  const [workingReceivedAtMs, setWorkingReceivedAtMs] = useState(0);
  const [activity, setActivity] = useState<TeamActivity | null>(null);
  // The after-lunch "I did no work" question is opt-in per company (W-B).
  // Off: no relief checkbox, and the server's company policy decides.
  const askMealRelief = (working?.meal_relief_question ?? activity?.meal_relief_question) === true;
  const [weekStart, setWeekStart] = useState<string | undefined>(undefined);
  const [loading, setLoading] = useState(true);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [error, setError] = useState('');
  // In none of this company's review groups, and not a firm owner or admin: nothing to show yet.
  const [reviewerNeeded, setReviewerNeeded] = useState(false);
  // An owner or admin in no review group sees the live board only, so later refreshes don't ask for the week.
  const boardOnlyRef = useRef(false);
  const [feedback, setFeedback] = useState('');

  const [recordTarget, setRecordTarget] = useState<RecordTarget | null>(null);
  const [recordStart, setRecordStart] = useState('');
  const [recordEnd, setRecordEnd] = useState('');
  const [recordSource, setRecordSource] = useState<RecoverySource>('missed_punch');
  const [recordSiteId, setRecordSiteId] = useState('');
  const [recordWorkCategoryId, setRecordWorkCategoryId] = useState('');
  const [recordBreaks, setRecordBreaks] = useState<StaffAssistedBreakDraft[]>([]);
  const [recordReason, setRecordReason] = useState('');
  const [recordError, setRecordError] = useState('');
  const [recordChoicesWarning, setRecordChoicesWarning] = useState<string | null>(null);
  const [recordUnconfirmedRefresh, setRecordUnconfirmedRefresh] = useState(false);
  const [recordSaving, setRecordSaving] = useState(false);
  const lastRecordContextRef = useRef<{ employeeId: number | null; shiftStartIso: string | null; windowKey: string } | null>(null);
  const [punchTarget, setPunchTarget] = useState<PunchTarget | null>(null);
  const [punchTime, setPunchTime] = useState('');
  const [punchReason, setPunchReason] = useState('');
  const [punchError, setPunchError] = useState('');
  const [punchSaving, setPunchSaving] = useState(false);
  const [switchTarget, setSwitchTarget] = useState<SwitchTarget | null>(null);
  const [switchCategoryId, setSwitchCategoryId] = useState('');
  const [switchTime, setSwitchTime] = useState('');
  const [switchReason, setSwitchReason] = useState('');
  const [switchError, setSwitchError] = useState('');
  const [switchSaving, setSwitchSaving] = useState(false);
  const [breakTarget, setBreakTarget] = useState<BreakTarget | null>(null);
  const [breakOptionId, setBreakOptionId] = useState('');
  const [breakTime, setBreakTime] = useState('');
  const [breakTimeEdited, setBreakTimeEdited] = useState(false);
  const [breakFullyRelieved, setBreakFullyRelieved] = useState(false);
  const [breakReason, setBreakReason] = useState('');
  const [breakError, setBreakError] = useState('');
  const [breakSaving, setBreakSaving] = useState(false);
  const actionKeyRef = useRef('');
  const seqRef = useRef(0);
  const liveSourceIdRef = useRef(
    `timekeeping-team-${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`}`,
  );
  // Where focus goes when the Record work dialog closes: the opener, or the
  // status banner after a save removes the opener.
  const returnFocusRef = useRef<HTMLElement | null>(null);
  const statusRef = useRef<HTMLDivElement>(null);

  const load = useCallback(async (targetWeek?: string, quiet = false) => {
    const seq = ++seqRef.current;
    if (!quiet) setLoading(true);
    try {
      const [who, firstWeek] = await Promise.all([
        workspaceApi.getWhosWorking().then((answer) => ({ answer, receivedAtMs: monotonicNowMs() })),
        boardOnlyRef.current ? null : workspaceApi.getActivity(targetWeek).catch((err: unknown) => {
          // Settled below: only someone who may see the whole board goes on without the week.
          if (errorCode(err) === 'reviewer_scope_required') return null;
          throw err;
        }),
      ]);
      if (seq !== seqRef.current) return;
      const boardOnly = who.answer.whole_team === true && who.answer.review_groups_assigned === false;
      // Added to a review group since the last answer: the week was skipped, so ask for it now.
      const week = firstWeek ?? (boardOnly ? null : await workspaceApi.getActivity(targetWeek));
      if (seq !== seqRef.current) return;
      boardOnlyRef.current = boardOnly;
      setWorking(who.answer);
      setWorkingReceivedAtMs(who.receivedAtMs);
      setActivity(week);
      setSwitchedOff(false);
      setReviewerNeeded(false);
      setError('');
    } catch (err) {
      if (seq !== seqRef.current) return;
      if (errorCode(err) === 'reviewer_scope_required') {
        // Also when someone is taken out of their last group while the page is open: hide the names.
        setReviewerNeeded(true);
        setWorking(null);
        setActivity(null);
        setError('');
      } else if (err instanceof ApiError && err.status === 404 && errorCode(err) === 'module_switched_off') {
        setSwitchedOff(true);
      } else {
        setError(accessMessage(err, 'Failed to load team activity.'));
      }
    } finally {
      if (seq === seqRef.current) setLoading(false);
    }
  }, [workspaceApi]);

  useEffect(() => {
    void load(weekStart);
    const timer = window.setInterval(() => {
      if (document.visibilityState === 'visible') void load(weekStart, true);
    }, REFRESH_MS);
    // Catch up as soon as the tab is visible again instead of waiting for the next tick.
    const onVisible = () => {
      if (document.visibilityState === 'visible') void load(weekStart, true);
    };
    document.addEventListener('visibilitychange', onVisible);
    const unsubscribeLive = subscribeTimekeepingLiveChange(
      () => {
        void load(weekStart, true);
      },
      { ignoreSourceId: liveSourceIdRef.current },
    );
    return () => {
      window.clearInterval(timer);
      document.removeEventListener('visibilitychange', onVisible);
      unsubscribeLive();
    };
  }, [load, weekStart]);

  const selectedRecordWorker: RecordableWorker | undefined = recordTarget?.employeeId !== null && recordTarget?.employeeId !== undefined
    ? (activity?.recordable_workers ?? []).find((worker) => worker.employee_id === recordTarget.employeeId)
    : undefined;
  const selectedWorkerChoices = selectedRecordWorker?.work_choices;
  const recordShiftStartIso = guamLocalToIso(recordStart);
  const resolvedRecordChoices = useMemo(
    () => resolveWorkChoicesAt(toWorkChoiceCatalog(selectedWorkerChoices), recordShiftStartIso),
    [selectedWorkerChoices, recordShiftStartIso],
  );
  const hasWorkerChoices = resolvedRecordChoices.status === 'matched';

  useEffect(() => {
    if (!recordTarget) {
      lastRecordContextRef.current = null;
      setRecordChoicesWarning(null);
      setRecordUnconfirmedRefresh(false);
      return;
    }
    const prev = lastRecordContextRef.current;
    const employeeChanged = !prev || prev.employeeId !== recordTarget.employeeId;
    if (employeeChanged) {
      lastRecordContextRef.current = {
        employeeId: recordTarget.employeeId,
        shiftStartIso: recordShiftStartIso,
        windowKey: resolvedRecordChoices.windowKey,
      };
      const defaults = singleChoiceDefaults(resolvedRecordChoices);
      setRecordSiteId(defaults.siteId);
      setRecordWorkCategoryId(defaults.workCategoryId);
      setRecordChoicesWarning(null);
      setRecordUnconfirmedRefresh(false);
      return;
    }

    if (recordShiftStartIso === null && prev.shiftStartIso !== null) {
      // Start date/time is temporarily blank/incomplete while retyping: keep
      // prior windowKey and pending refresh confirmation intact until valid again.
      return;
    }

    const shiftStartChanged = prev.shiftStartIso !== recordShiftStartIso;
    const windowChanged = prev.windowKey !== resolvedRecordChoices.windowKey;
    lastRecordContextRef.current = {
      employeeId: recordTarget.employeeId,
      shiftStartIso: recordShiftStartIso,
      windowKey: resolvedRecordChoices.windowKey,
    };

    // Only clear refresh confirmation / re-seed single choices when the user
    // moved the shift start into a different assignment window.
    if (shiftStartChanged && windowChanged) {
      setRecordChoicesWarning(null);
      setRecordUnconfirmedRefresh(false);
      if (resolvedRecordChoices.status !== 'matched') {
        setRecordSiteId('');
        setRecordWorkCategoryId('');
        return;
      }
      const nextSite = recordSiteId && resolvedRecordChoices.allowedSites.some((site) => site.id === recordSiteId)
        ? recordSiteId
        : (recordSiteId === '' && resolvedRecordChoices.allowedSites.length === 1 ? resolvedRecordChoices.allowedSites[0].id : '');
      const nextCategory = recordWorkCategoryId && resolvedRecordChoices.allowedWorkCategories.some((cat) => cat.id === recordWorkCategoryId)
        ? recordWorkCategoryId
        : (recordWorkCategoryId === '' && resolvedRecordChoices.allowedWorkCategories.length === 1 ? resolvedRecordChoices.allowedWorkCategories[0].id : '');
      if (nextSite !== recordSiteId) setRecordSiteId(nextSite);
      if (nextCategory !== recordWorkCategoryId) setRecordWorkCategoryId(nextCategory);
      return;
    }

    // Same worker and either start time stayed within the same assignment
    // window (preserve any pending refresh warning and never auto-substitute),
    // or a background refresh changed available choices without moving windows.
    const siteInvalid = recordSiteId !== ''
      && (resolvedRecordChoices.status !== 'matched' || !resolvedRecordChoices.allowedSites.some((site) => site.id === recordSiteId));
    const categoryInvalid = recordWorkCategoryId !== ''
      && (resolvedRecordChoices.status !== 'matched' || !resolvedRecordChoices.allowedWorkCategories.some((cat) => cat.id === recordWorkCategoryId));
    if (siteInvalid || categoryInvalid) {
      if (siteInvalid) setRecordSiteId('');
      if (categoryInvalid) setRecordWorkCategoryId('');
      setRecordChoicesWarning(
        'Available work sites or categories changed while you were editing. Select a current option below, or confirm submitting without a work site and category.',
      );
      setRecordUnconfirmedRefresh(true);
    }
  }, [recordTarget, recordShiftStartIso, resolvedRecordChoices, recordSiteId, recordWorkCategoryId]);

  function openRecord(target: RecordTarget): void {
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    actionKeyRef.current = newActionKey();
    const start = target.refusal ? isoToGuamLocal(target.refusal.attempted_at) : '';
    const startIso = guamLocalToIso(start);
    const worker = target.employeeId !== null
      ? (activity?.recordable_workers ?? []).find((row) => row.employee_id === target.employeeId)
      : undefined;
    const initialResolved = resolveWorkChoicesAt(toWorkChoiceCatalog(worker?.work_choices), startIso);
    const defaults = singleChoiceDefaults(initialResolved);
    lastRecordContextRef.current = {
      employeeId: target.employeeId,
      shiftStartIso: startIso,
      windowKey: initialResolved.windowKey,
    };
    setRecordStart(start);
    setRecordEnd('');
    setRecordSource('missed_punch');
    setRecordSiteId(defaults.siteId);
    setRecordWorkCategoryId(defaults.workCategoryId);
    setRecordBreaks([]);
    setRecordReason('');
    setRecordError('');
    setRecordChoicesWarning(null);
    setRecordUnconfirmedRefresh(false);
    setRecordTarget(target);
  }

  function addRecordBreak(): void {
    if (recordBreaks.length >= MAX_RECORD_BREAKS) return;
    const offered: readonly StaffAssistedBreakType[] =
      working?.break_types ?? activity?.break_types ?? ['unpaid_meal'];
    if (offered.length === 0) return;
    const defaultType: StaffAssistedBreakType = offered.includes('unpaid_meal') ? 'unpaid_meal' : offered[0];
    const window = defaultBreakWindow(recordStart, recordEnd);
    setRecordError('');
    setRecordBreaks((current) => [
      ...current,
      {
        id: newActionKey(),
        breakType: defaultType,
        startLocal: window.startLocal,
        endLocal: window.endLocal,
        fullyRelieved: false,
      },
    ]);
  }

  async function submitRecord(): Promise<void> {
    if (!recordTarget || recordTarget.employeeId === null) {
      setRecordError('Choose a worker.');
      return;
    }
    const clockedInAt = guamLocalToIso(recordStart);
    const clockedOutAt = guamLocalToIso(recordEnd);
    if (!clockedInAt || !clockedOutAt) {
      setRecordError('Enter both the start and end time.');
      return;
    }
    const shiftStartMs = Date.parse(clockedInAt);
    const shiftEndMs = Date.parse(clockedOutAt);
    if (shiftEndMs <= shiftStartMs) {
      setRecordError('The end time must be after the start time.');
      return;
    }
    if (shiftEndMs - shiftStartMs > MAX_RECORD_SHIFT_MS) {
      setRecordError('A recorded shift cannot be longer than 24 hours.');
      return;
    }

    if (recordUnconfirmedRefresh) {
      setRecordError('Available work sites or categories changed while you were editing. Select a current option or click Continue without site & category before recording.');
      return;
    }

    const allowedSites = resolvedRecordChoices.status === 'matched' ? resolvedRecordChoices.allowedSites : [];
    const allowedCategories = resolvedRecordChoices.status === 'matched' ? resolvedRecordChoices.allowedWorkCategories : [];
    const siteAutoOnly = allowedSites.length === 1 && recordSiteId === allowedSites[0].id && recordWorkCategoryId === '';
    const categoryAutoOnly = allowedCategories.length === 1 && recordWorkCategoryId === allowedCategories[0].id && recordSiteId === '';
    const partialChoice = hasWorkerChoices && ((recordSiteId !== '') !== (recordWorkCategoryId !== '')) && !siteAutoOnly && !categoryAutoOnly;
    if (partialChoice) {
      setRecordError('Choose both a work site and a work category, or leave both blank.');
      return;
    }

    const formattedBreaks: StaffAssistedBreakInput[] = [];
    const breakIntervals: Array<{ startMs: number; endMs: number }> = [];
    for (let idx = 0; idx < recordBreaks.length; idx += 1) {
      const item = recordBreaks[idx];
      const bStart = guamLocalToIso(item.startLocal);
      const bEnd = guamLocalToIso(item.endLocal);
      if (!bStart || !bEnd) {
        setRecordError(`Enter both start and end times for break ${idx + 1}.`);
        return;
      }
      const bStartMs = Date.parse(bStart);
      const bEndMs = Date.parse(bEnd);
      if (bEndMs <= bStartMs) {
        setRecordError(`Break ${idx + 1} must end after it starts.`);
        return;
      }
      if (bStartMs < shiftStartMs || bEndMs > shiftEndMs) {
        setRecordError(`Break ${idx + 1} must fall within the shift window.`);
        return;
      }
      breakIntervals.push({ startMs: bStartMs, endMs: bEndMs });
      formattedBreaks.push({
        break_type: item.breakType,
        started_at: bStart,
        ended_at: bEnd,
        // With the after-lunch question off, the company's policy decides (W-B).
        ...(item.breakType === 'unpaid_meal' && askMealRelief ? { fully_relieved: item.fullyRelieved } : {}),
      });
    }
    breakIntervals.sort((a, b) => a.startMs - b.startMs || a.endMs - b.endMs);
    for (let idx = 1; idx < breakIntervals.length; idx += 1) {
      if (breakIntervals[idx].startMs < breakIntervals[idx - 1].endMs) {
        setRecordError('Breaks cannot overlap each other.');
        return;
      }
    }

    const includeWorkChoice = resolvedRecordChoices.status === 'matched' && recordSiteId !== '' && recordWorkCategoryId !== '';

    setRecordSaving(true);
    setRecordError('');
    try {
      const result = await workspaceApi.createStaffAssistedEntry({
        employee_id: recordTarget.employeeId,
        action_key: actionKeyRef.current,
        clocked_in_at: clockedInAt,
        clocked_out_at: clockedOutAt,
        reason: recordReason.trim(),
        recovery_source: recordSource,
        refused_clock_action_id: recordTarget.refusal?.clock_action_id,
        ...(includeWorkChoice ? {
          site_id: recordSiteId,
          work_category_id: recordWorkCategoryId,
          ...(resolvedRecordChoices.assignmentVersion != null
            ? { assignment_version: resolvedRecordChoices.assignmentVersion }
            : {}),
        } : {}),
        ...(formattedBreaks.length > 0 ? { breaks: formattedBreaks } : {}),
      });
      const review = result.attendance?.unscheduled_review_required ? ' It wasn\'t on the schedule, so it needs a check.' : '';
      setFeedback(`Recorded ${formatHours(result.shift.worked_seconds)} for ${recordTarget.name}. It goes to shift review.${review}`);
      returnFocusRef.current = statusRef.current;
      setRecordTarget(null);
      notifyTimekeepingLiveChange('staff_punch', liveSourceIdRef.current);
      await load(weekStart, true);
    } catch (err) {
      // A refusal saved nothing, so the next attempt gets a fresh key (edited
      // details would otherwise collide with this one). Network and server
      // errors keep the key so a retry stays duplicate-safe.
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = newActionKey();
      setRecordError(audience === 'client' && errorCode(err) === 'period_locked'
        ? CLIENT_LOCKED_MESSAGE
        : errorCode(err) === 'action_key_conflict'
        ? 'This entry was already submitted with different details. Check the times and reason, then record it again.'
        : err instanceof Error ? err.message : 'Could not record the time.');
    } finally {
      setRecordSaving(false);
    }
  }

  function openPunch(target: PunchTarget) {
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    actionKeyRef.current = newActionKey();
    // Open too long: "now" is surely not when they stopped, so the time starts empty.
    setPunchTime(target.kind === 'out' && target.forgotten ? '' : guamNowLocal());
    setPunchReason('');
    setPunchError('');
    setPunchTarget(target);
  }

  async function submitPunch() {
    if (!punchTarget) return;
    const at = guamLocalToIso(punchTime);
    if (!at) {
      setPunchError(punchTarget.kind === 'in' ? 'Enter when the worker started.' : 'Enter when the worker stopped.');
      return;
    }
    setPunchSaving(true);
    setPunchError('');
    try {
      const result = punchTarget.kind === 'in'
        ? await workspaceApi.staffClockIn({
          employee_id: punchTarget.employeeId, action_key: actionKeyRef.current, clocked_in_at: at, reason: punchReason.trim(),
        })
        : await workspaceApi.staffClockOut({
          employee_id: punchTarget.employeeId, shift_id: punchTarget.shiftId, action_key: actionKeyRef.current,
          clocked_out_at: at, reason: punchReason.trim(),
        });
      setFeedback(punchTarget.kind === 'in'
        ? `Clocked ${punchTarget.name} in at ${formatGuamInstant(result.shift.clocked_in_at)}. The shift goes to shift review.`
        : `Clocked ${punchTarget.name} out at ${formatGuamInstant(result.shift.clocked_out_at ?? at)}${result.corrected ? ' (corrected time)' : ''}. The shift goes to shift review.`);
      returnFocusRef.current = statusRef.current;
      setPunchTarget(null);
      notifyTimekeepingLiveChange(punchTarget.kind === 'in' ? 'clock_in' : 'clock_out', liveSourceIdRef.current);
      await load(weekStart, true);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = newActionKey();
      setPunchError(audience === 'client' && errorCode(err) === 'period_locked'
        ? CLIENT_LOCKED_MESSAGE
        : punchErrorMessage(err));
    } finally {
      setPunchSaving(false);
    }
  }

  function openSwitch(target: SwitchTarget) {
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    actionKeyRef.current = newActionKey();
    setSwitchCategoryId('');
    setSwitchTime(guamNowLocal());
    setSwitchReason('');
    setSwitchError('');
    setSwitchTarget(target);
  }

  async function submitSwitch() {
    if (!switchTarget) return;
    const at = guamLocalToIso(switchTime);
    if (!at || !switchCategoryId) {
      setSwitchError('Choose the category and when the worker changed work.');
      return;
    }
    setSwitchSaving(true);
    setSwitchError('');
    try {
      // Staff record under /admin, client portal managers under /client (AP-5).
      const result = await workspaceApi.staffSwitchCategory({
        employee_id: switchTarget.employeeId, shift_id: switchTarget.shiftId, action_key: actionKeyRef.current,
        work_category_id: switchCategoryId, switched_at: at, reason: switchReason.trim(),
      });
      setFeedback(`Recorded ${switchTarget.name}'s switch to ${result.switch.to_work_category_name} at ${formatGuamTime(result.switch.switched_at)}. The shift goes to shift review.`);
      returnFocusRef.current = statusRef.current;
      setSwitchTarget(null);
      notifyTimekeepingLiveChange('category_switch', liveSourceIdRef.current);
      await load(weekStart, true);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = newActionKey();
      setSwitchError(audience === 'client' && errorCode(err) === 'period_locked'
        ? CLIENT_LOCKED_MESSAGE
        : punchErrorMessage(err));
    } finally {
      setSwitchSaving(false);
    }
  }

  function openBreak(target: BreakTarget) {
    const available = offeredBreakOptions(
      working?.break_options ?? activity?.break_options,
      working?.break_types ?? activity?.break_types,
    );
    if (target.kind === 'start' && available.length === 0) return;
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    actionKeyRef.current = newActionKey();
    if (available.length > 0) {
      setBreakOptionId((available.find((option) => option.kind === 'paid_rest') ?? available[0]).id);
    }
    setBreakTime(guamNowLocal());
    setBreakTimeEdited(false);
    setBreakFullyRelieved(false);
    setBreakReason('');
    setBreakError('');
    setBreakTarget(target);
  }

  async function submitBreak() {
    if (!breakTarget) return;
    const selectedOption = breakTarget.kind === 'start'
      ? offeredBreakOptions(
        working?.break_options ?? activity?.break_options,
        working?.break_types ?? activity?.break_types,
      ).find((option) => option.id === breakOptionId)
      : undefined;
    if (breakTarget.kind === 'start' && !selectedOption) {
      setBreakError('Choose a break this company offers.');
      return;
    }
    const explicitAt = breakTimeEdited ? guamLocalToIso(breakTime) : null;
    if (breakTimeEdited && !explicitAt) {
      setBreakError(breakTarget.kind === 'start' ? 'Enter when the break started.' : 'Enter when the break ended.');
      return;
    }
    setBreakSaving(true);
    setBreakError('');
    try {
      const result = breakTarget.kind === 'start'
        ? await workspaceApi.staffStartBreak({
          employee_id: breakTarget.employeeId,
          shift_id: breakTarget.shiftId,
          action_key: actionKeyRef.current,
          break_type: selectedOption!.kind,
          ...(selectedOption!.company_break_type_id ? { company_break_type_id: selectedOption!.company_break_type_id } : {}),
          ...(explicitAt ? { started_at: explicitAt } : {}),
          reason: breakReason.trim(),
        })
        : await workspaceApi.staffEndBreak({
          employee_id: breakTarget.employeeId,
          shift_id: breakTarget.shiftId,
          action_key: actionKeyRef.current,
          ...(explicitAt ? { ended_at: explicitAt } : {}),
          reason: breakReason.trim(),
          ...(breakTarget.activeBreakType === 'unpaid_meal' && askMealRelief ? { fully_relieved: breakFullyRelieved } : {}),
        });
      const label = breakTypeLabel(result.break.break_type).toLowerCase();
      setFeedback(breakTarget.kind === 'start'
        ? `Started ${label} for ${breakTarget.name} at ${formatGuamTime(result.break.started_at)}.`
        : `Ended ${label} for ${breakTarget.name} at ${formatGuamTime(result.break.ended_at ?? explicitAt ?? result.break.started_at)} (${result.break.paid ? 'paid' : 'unpaid'}).`);
      returnFocusRef.current = statusRef.current;
      setBreakTarget(null);
      notifyTimekeepingLiveChange(breakTarget.kind === 'start' ? 'break_start' : 'break_end', liveSourceIdRef.current);
      await load(weekStart, true);
    } catch (err) {
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = newActionKey();
      setBreakError(audience === 'client' && errorCode(err) === 'period_locked'
        ? CLIENT_LOCKED_MESSAGE
        : breakErrorMessage(err));
    } finally {
      setBreakSaving(false);
    }
  }

  if (loading && !working) {
    return <div className="p-6 text-sm text-neutral-600">Loading team activity…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">Phone clock is switched off for this company.</Alert>
      </div>
    );
  }

  if (reviewerNeeded) {
    return (
      <div className="space-y-4 p-6">
        <h1 className="text-2xl font-semibold">Who&apos;s working</h1>
        <ReviewerNeeded />
      </div>
    );
  }

  const boardOnly = working?.whole_team === true && working.review_groups_assigned === false;
  if (!working || (!activity && !boardOnly)) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load team activity.'}</Alert>
      </div>
    );
  }

  const recordableWorkers: RecordableWorker[] = activity?.recordable_workers
    ?? activity?.workers.map((worker): RecordableWorker => ({ employee_id: worker.employee_id, full_name: worker.full_name })) ?? [];
  // The weekly report only includes scheduled or worked shifts. Use the
  // server's current reviewer scope for actions, even in an empty week.
  const reportedIds = new Set(activity?.workers.map((row) => row.employee_id));
  const liveIds = new Set(working.working.map((row) => row.employee_id));
  const workingRows = [...working.working].sort((a, b) => Number(!!b.stale) - Number(!!a.stale));
  const otherWorkers = recordableWorkers.filter((row) => !reportedIds.has(row.employee_id));
  const selectableWorkers: RecordableWorker[] = (() => {
    if (!recordTarget || recordTarget.employeeId === null) return recordableWorkers;
    if (recordableWorkers.some((worker) => worker.employee_id === recordTarget.employeeId)) return recordableWorkers;
    return [{ employee_id: recordTarget.employeeId, full_name: recordTarget.name }, ...recordableWorkers];
  })();
  const recordReady = recordTarget?.employeeId !== null && recordReason.trim() !== '' && Boolean(recordStart) && Boolean(recordEnd);
  const offeredBreakTypes: readonly StaffAssistedBreakType[] =
    working.break_types ?? activity?.break_types ?? ['unpaid_meal'];
  const startBreakOptions = offeredBreakOptions(
    working.break_options ?? activity?.break_options,
    working.break_types ?? activity?.break_types,
  );
  const workerAllowedSites = resolvedRecordChoices.status === 'matched' ? resolvedRecordChoices.allowedSites : [];
  const workerAllowedCategories = resolvedRecordChoices.status === 'matched' ? resolvedRecordChoices.allowedWorkCategories : [];
  const recordSiteAutoOnly = !recordUnconfirmedRefresh && workerAllowedSites.length === 1 && recordSiteId === workerAllowedSites[0].id && recordWorkCategoryId === '';
  const recordCategoryAutoOnly = !recordUnconfirmedRefresh && workerAllowedCategories.length === 1 && recordWorkCategoryId === workerAllowedCategories[0].id && recordSiteId === '';
  const recordPartialChoice = hasWorkerChoices && ((recordSiteId !== '') !== (recordWorkCategoryId !== '')) && !recordSiteAutoOnly && !recordCategoryAutoOnly;

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Who&apos;s working</h1>
        <p className="mt-1 text-sm text-neutral-600">
          {working.whole_team
            ? `Everyone clocked in at this company.${boardOnly ? '' : ' You can see schedules and change hours for the people whose time you approve.'}`
            : 'People whose time you approve.'} Who&apos;s working refreshes every 30 seconds. Times are Guam time.
        </p>
      </div>

      {boardOnly && <ReviewerNeeded canSeeTeam companyId={working.company_id} />}
      {error && <Alert tone="error">{error}</Alert>}
      <div ref={statusRef} tabIndex={-1} className="outline-none">
        {feedback && <Alert tone="success">{feedback}</Alert>}
      </div>

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <CardTitle>Who&apos;s working</CardTitle>
            <Button variant="outline" size="sm" onClick={() => void load(weekStart, true)}>Refresh</Button>
          </div>
          {/* Not a live region: it changes every 30 seconds. */}
          <p className="text-sm text-neutral-600">
            As of {formatGuamTime(working.as_of)} · {working.summary.working_count} working · {working.summary.on_break_count} on break
            {!boardOnly && <>
              {' · '}{working.summary.late_count} late · {working.summary.missed_count} missed · {working.summary.starting_count + working.summary.upcoming_count} still to start
              {working.whole_team && ' among people whose time you approve'}
            </>}
          </p>
        </CardHeader>
        <CardContent className="space-y-4">
          {working.working.length === 0 ? (
            <p className="text-sm text-neutral-600">Nobody is clocked in.</p>
          ) : (
            <ul className="divide-y">
              {workingRows.map((row) => {
                const canAct = !row.view_only && !row.own_record;
                const forgotten = isForgottenClockOut(row);
                const openClockOut = () => openPunch({
                  kind: 'out',
                  employeeId: row.employee_id,
                  name: row.full_name,
                  shiftId: row.shift_id,
                  workingSince: formatWorkingSince(row.clocked_in_at, working.as_of),
                  forgotten,
                });
                return (
                <li key={row.shift_id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                  <span className="min-w-0">
                    <span className="font-medium">{row.full_name}</span>{' '}
                    <span className="text-neutral-600">
                      since {formatWorkingSince(row.clocked_in_at, working.as_of)} ·{' '}
                      {/* View only: how long they've been in. Their break's kind and times stay with their reviewer. */}
                      {row.view_only ? <>
                        in for{' '}
                        <LiveDuration
                          seconds={row.elapsed_seconds ?? null}
                          baseAtMs={workingReceivedAtMs}
                          identity={`${row.shift_id}:in:${row.clocked_in_at}`}
                          className="tabular-nums"
                          testId="team-live-in"
                        />
                      </> : <><LiveDuration
                        // During an unpaid lunch the server sends the worked time as of the lunch's
                        // start, and it holds there; a paid break is worked time and keeps counting.
                        seconds={row.worked_seconds_before_break ?? row.worked_seconds_so_far ?? null}
                        baseAtMs={workingReceivedAtMs}
                        identity={`${row.shift_id}:worked:${row.clocked_in_at}`}
                        running={!(row.status === 'on_break' && row.break_type === 'unpaid_meal')}
                        className="tabular-nums"
                        testId="team-live-worked"
                      />{' '}worked</>}
                      {row.status === 'on_break' && !row.view_only && (
                        <>
                          {' · '}
                          <span className="whitespace-nowrap font-medium text-neutral-800">
                            On {formatBreakLabel(row.break_type ?? null, row.break_type_label).toLowerCase()}
                            {breakSecondsAsOf(row, working.as_of) !== null && (
                              <>
                                {' · '}
                                <LiveDuration
                                  seconds={breakSecondsAsOf(row, working.as_of)}
                                  baseAtMs={workingReceivedAtMs}
                                  identity={`${row.shift_id}:break:${row.on_break_since ?? ''}`}
                                  className="tabular-nums"
                                  testId="team-live-break"
                                />
                              </>
                            )}
                          </span>
                          {row.on_break_since && ` (since ${formatWorkingSince(row.on_break_since, working.as_of)})`}
                        </>
                      )}
                      {row.work_category_name && ` · ${row.work_category_name}`}
                    </span>
                  </span>
                  <span className="flex min-w-0 flex-wrap items-center gap-2">
                    {row.stale && !forgotten && <Badge variant="danger" wrap>{formatStaleReason(row.stale_reason ?? null)}</Badge>}
                    <Badge variant={row.status === 'on_break' ? 'info' : 'success'}>{row.status === 'on_break' ? 'On break' : 'Working'}</Badge>
                    <AttendanceBadge attendance={row.attendance} />
                    {canAct && row.status === 'working' && startBreakOptions.length > 0 && (
                      <Button
                        variant="outline"
                        size="sm"
                        className="min-h-11 sm:min-h-11"
                        onClick={() => openBreak({
                          kind: 'start',
                          employeeId: row.employee_id,
                          name: row.full_name,
                          shiftId: row.shift_id,
                          clockedInAt: row.clocked_in_at,
                          asOf: working.as_of,
                        })}
                      >
                        Start break
                      </Button>
                    )}
                    {canAct && row.status === 'on_break' && (
                      <Button
                        variant="outline"
                        size="sm"
                        className="min-h-11 sm:min-h-11"
                        onClick={() => openBreak({
                          kind: 'end',
                          employeeId: row.employee_id,
                          name: row.full_name,
                          shiftId: row.shift_id,
                          clockedInAt: row.clocked_in_at,
                          asOf: working.as_of,
                          onBreakSince: row.on_break_since,
                          activeBreakType: (row.break_type as StaffAssistedBreakType | null) ?? null,
                        })}
                      >
                        End break
                      </Button>
                    )}
                    {canAct && row.status === 'working' && (row.allowed_work_categories ?? []).some((category) => category.id !== row.work_category_id) && (
                      <Button
                        variant="outline"
                        size="sm"
                        onClick={() => openSwitch({
                          employeeId: row.employee_id, name: row.full_name, shiftId: row.shift_id, currentName: row.work_category_name,
                          categories: (row.allowed_work_categories ?? []).filter((category) => category.id !== row.work_category_id),
                        })}
                      >
                        Switch work
                      </Button>
                    )}
                    {canAct && !forgotten && <Button variant="outline" size="sm" onClick={openClockOut}>Clock out</Button>}
                  </span>
                  {forgotten && (
                    <div className="w-full">
                      <ForgottenClockOut
                        row={row}
                        asOf={working.as_of}
                        onFix={canAct ? openClockOut : undefined}
                        reviewersPath={audience === 'staff' ? `/companies/${working.company_id}/timekeeping-assignments#review-groups` : undefined}
                      />
                    </div>
                  )}
                </li>
                );
              })}
            </ul>
          )}

          {working.scheduled_not_clocked_in.length > 0 && (
            <div>
              <h2 className="mb-1 text-sm font-semibold">Scheduled today, not clocked in</h2>
              <ul className="divide-y">
                {working.scheduled_not_clocked_in.map((row) => (
                  <li key={row.scheduled_shift.id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                    <span>
                      <span className="font-medium">{row.full_name}</span>{' '}
                      <span className="text-neutral-600">{formatShiftRange(row.scheduled_shift.starts_at, row.scheduled_shift.ends_at)}</span>
                    </span>
                    <Badge variant={row.state === 'upcoming' || row.state === 'starting' ? 'outline' : 'warning'}>{NOT_CLOCKED_IN_LABELS[row.state]}</Badge>
                  </li>
                ))}
              </ul>
            </div>
          )}
        </CardContent>
      </Card>

      {activity && <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <CardTitle>Team activity, week of {formatBoardDay(activity.week_start)}</CardTitle>
            <div className="flex flex-wrap gap-2">
              {recordableWorkers.length > 0 && (
                <Button
                  variant="outline"
                  size="sm"
                  onClick={() => openRecord({ employeeId: null, name: '', refusal: null })}
                >
                  Record work
                </Button>
              )}
              <Button variant="outline" size="sm" onClick={() => setWeekStart(activity.previous_week_start)}>Previous week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(undefined)}>This week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(activity.next_week_start)}>Next week</Button>
            </div>
          </div>
          <p className="text-sm text-neutral-600">
            {formatHours(activity.summary.worked_seconds)} worked of {formatHours(activity.summary.scheduled_seconds)} scheduled · {activity.summary.late_count} late · {activity.summary.review_flag_count} not on the schedule, to check
          </p>
        </CardHeader>
        <CardContent>
          {otherWorkers.length > 0 && (
            <section className="mb-4">
              <h3 className="font-medium">Workers without shifts this week</h3>
              <ul className="divide-y">
                {otherWorkers.map(({ employee_id: employeeId, full_name: name }) => (
                  <li key={employeeId} className="flex flex-wrap items-center justify-between gap-2 py-2">
                    <span>{name}</span>
                    <div className="flex flex-wrap gap-2">
                      {!liveIds.has(employeeId) && (
                        <Button variant="outline" size="sm" onClick={() => openPunch({ kind: 'in', employeeId, name })}>
                          Clock in
                        </Button>
                      )}
                      <Button variant="outline" size="sm" onClick={() => openRecord({ employeeId, name, refusal: null })}>
                        Record work
                      </Button>
                    </div>
                  </li>
                ))}
              </ul>
            </section>
          )}
          {activity.workers.length === 0 ? (
            <p className="text-sm text-neutral-600">No scheduled or worked time this week.</p>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full min-w-[48rem] border-collapse text-sm">
                <caption className="sr-only">Hours and attendance by worker for the week</caption>
                <thead>
                  <tr className="border-b text-left text-neutral-600">
                    <th scope="col" className="py-2 pr-3">Worker</th>
                    <th scope="col" className="py-2 pr-3">Scheduled</th>
                    <th scope="col" className="py-2 pr-3">Worked</th>
                    <th scope="col" className="py-2 pr-3">Early / on time / late</th>
                    <th scope="col" className="py-2 pr-3">Not on the schedule</th>
                    <th scope="col" className="py-2 pr-3">Now</th>
                    <th scope="col" className="py-2 pr-3"><span className="sr-only">Actions</span></th>
                  </tr>
                </thead>
                <tbody>
                  {activity.workers.map((row) => (
                    <tr key={row.employee_id} className="border-b">
                      <th scope="row" className="py-2 pr-3 text-left font-medium">
                        {row.full_name}
                        {(row.short_lunches ?? []).length > 0 && (
                          <div className="mt-1.5 max-w-md space-y-1.5 font-normal">
                            {(row.short_lunches ?? []).map((lunch) => (
                              <ShortLunchNote key={lunch.break_id} lunch={lunch} prefix={shortLunchDay(lunch.work_date)}>
                                <Link
                                  to="../timekeeping-review"
                                  relative="path"
                                  aria-label={`Open shift review for ${row.full_name}, ${shortLunchDay(lunch.work_date)}`}
                                  className="inline-flex min-h-11 items-center rounded-lg px-2 text-xs font-medium text-primary-700 hover:bg-primary-50"
                                >
                                  Open shift review
                                </Link>
                              </ShortLunchNote>
                            ))}
                          </div>
                        )}
                      </th>
                      <td className="py-2 pr-3">{formatHours(row.scheduled_seconds)}</td>
                      <td className="py-2 pr-3">{formatHours(row.worked_seconds)}</td>
                      <td className="py-2 pr-3">
                        <span aria-hidden="true">{row.early_count} / {row.on_time_count} / {row.late_count}</span>
                        <span className="sr-only">{row.early_count} early, {row.on_time_count} on time, {row.late_count} late</span>
                      </td>
                      <td className="py-2 pr-3">
                        {row.unscheduled_count}
                        {row.review_flag_count > 0 && <span className="text-amber-800"> ({row.review_flag_count} for review)</span>}
                      </td>
                      <td className="py-2 pr-3">{row.currently === 'off' ? 'Off' : row.currently === 'on_break' ? 'On break' : 'Working'}</td>
                      <td className="py-2 pr-3 text-right">
                        <span className="inline-flex gap-2">
                          {row.currently === 'off' && !liveIds.has(row.employee_id) && (
                            <Button variant="outline" size="sm" onClick={() => openPunch({ kind: 'in', employeeId: row.employee_id, name: row.full_name })}>
                              Clock in
                            </Button>
                          )}
                          <Button variant="outline" size="sm" onClick={() => openRecord({ employeeId: row.employee_id, name: row.full_name, refusal: null })}>
                            Record work
                          </Button>
                        </span>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </CardContent>
      </Card>}

      {activity && <Card>
        <CardHeader>
          <CardTitle>Refused clock-ins this week</CardTitle>
          <p className="text-sm text-neutral-600">
            When the clock refuses a punch, record the time the worker actually worked. Each entry keeps your name and reason and goes to shift review.
          </p>
          {activity.summary.refused_clock_ins_truncated && (
            <p className="text-sm text-neutral-600">Showing the latest {activity.refused_clock_ins.length} refused clock-ins this week.</p>
          )}
        </CardHeader>
        <CardContent>
          {activity.refused_clock_ins.length === 0 ? (
            <p className="text-sm text-neutral-600">No refused clock-ins this week.</p>
          ) : (
            <ul className="divide-y">
              {activity.refused_clock_ins.map((refusal) => (
                <li key={refusal.clock_action_id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                  <span>
                    <span className="font-medium">{refusal.full_name}</span>{' '}
                    <Badge variant="outline">{REFUSAL_LABELS[refusal.code]}</Badge>{' '}
                    <span className="text-neutral-600">{formatBoardDay(isoToGuamLocal(refusal.attempted_at).slice(0, 10))}, {formatGuamTime(refusal.attempted_at)}</span>
                    <span className="block text-neutral-600">{refusalDescription(refusal)}</span>
                  </span>
                  {refusal.work_recorded ? (
                    <Badge variant="success">Work recorded</Badge>
                  ) : (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => openRecord({ employeeId: refusal.employee_id, name: refusal.full_name ?? 'Worker', refusal })}
                    >
                      Record work
                    </Button>
                  )}
                </li>
              ))}
            </ul>
          )}
        </CardContent>
      </Card>}

      <Dialog
        open={recordTarget !== null}
        onOpenChange={(open) => { if (!open && !recordSaving) setRecordTarget(null); }}
        returnFocusRef={returnFocusRef}
      >
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>{recordTarget?.name ? `Record work for ${recordTarget.name}` : 'Record work'}</DialogTitle>
            <DialogDescription>
              Enter the time worked in Guam time. The entry is saved under your name with your reason and goes to shift review.
            </DialogDescription>
          </DialogHeader>
          <form
            className="space-y-4"
            onSubmit={(e) => {
              e.preventDefault();
              void submitRecord();
            }}
          >
            {recordError && <Alert tone="error">{recordError}</Alert>}
            {recordTarget && !recordTarget.refusal && (
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Worker</span>
                <select
                  className="min-h-[44px] w-full rounded border px-3 py-2 text-base sm:text-sm"
                  value={recordTarget.employeeId ?? ''}
                  onChange={(e) => {
                    const selectedId = e.target.value ? Number(e.target.value) : null;
                    const chosen = selectableWorkers.find((worker) => worker.employee_id === selectedId);
                    const nextResolved = resolveWorkChoicesAt(toWorkChoiceCatalog(chosen?.work_choices), recordShiftStartIso);
                    const defaults = singleChoiceDefaults(nextResolved);
                    lastRecordContextRef.current = {
                      employeeId: selectedId,
                      shiftStartIso: recordShiftStartIso,
                      windowKey: nextResolved.windowKey,
                    };
                    actionKeyRef.current = newActionKey();
                    setRecordError('');
                    setRecordChoicesWarning(null);
                    setRecordUnconfirmedRefresh(false);
                    setRecordSiteId(defaults.siteId);
                    setRecordWorkCategoryId(defaults.workCategoryId);
                    setRecordBreaks([]);
                    setRecordTarget((prev) => (prev ? { ...prev, employeeId: selectedId, name: chosen?.full_name ?? '' } : prev));
                  }}
                  required
                >
                  <option value="">Choose a worker</option>
                  {selectableWorkers.map((worker) => (
                    <option key={worker.employee_id} value={worker.employee_id}>{worker.full_name}</option>
                  ))}
                </select>
              </label>
            )}
            <div className="grid gap-3 sm:grid-cols-2">
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Started</span>
                <Input
                  type="datetime-local"
                  className="min-h-[44px]"
                  value={recordStart}
                  onChange={(e) => {
                    setRecordError('');
                    setRecordStart(e.target.value);
                  }}
                  required
                />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Stopped</span>
                <Input
                  type="datetime-local"
                  className="min-h-[44px]"
                  value={recordEnd}
                  onChange={(e) => {
                    setRecordError('');
                    setRecordEnd(e.target.value);
                  }}
                  required
                />
              </label>
            </div>
            {recordChoicesWarning && (
              <div className="space-y-2 rounded-lg border border-amber-300 bg-amber-50 p-3" role="alert" data-testid="staff-choices-refresh-warning">
                <p className="text-xs font-medium text-amber-900">{recordChoicesWarning}</p>
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  onClick={() => {
                    setRecordError('');
                    setRecordSiteId('');
                    setRecordWorkCategoryId('');
                    setRecordUnconfirmedRefresh(false);
                    setRecordChoicesWarning(null);
                  }}
                >
                  Continue without site &amp; category
                </Button>
              </div>
            )}
            {resolvedRecordChoices.status === 'no_assignment_for_date' && (
              <p
                className="rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-xs text-neutral-700"
                data-testid="staff-no-assignment-for-date"
              >
                Assignment details for that shift date aren&apos;t available here — you can still submit this shift untagged.
              </p>
            )}
            {hasWorkerChoices && (
              <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3" data-testid="staff-record-work-choices">
                <div className="grid gap-3 sm:grid-cols-2">
                  <label className="block text-sm">
                    <span className="mb-1 block font-medium">Work site (optional)</span>
                    <select
                      aria-label="Work site"
                      className="min-h-[44px] w-full rounded border bg-white px-3 py-2 text-base sm:text-sm"
                      disabled={recordSaving}
                      value={recordSiteId}
                      onChange={(e) => {
                        const nextSite = e.target.value;
                        setRecordError('');
                        setRecordSiteId(nextSite);
                        if (recordUnconfirmedRefresh && nextSite !== '' && recordWorkCategoryId !== '') {
                          setRecordUnconfirmedRefresh(false);
                          setRecordChoicesWarning(null);
                        }
                      }}
                    >
                      <option value="">No site selected</option>
                      {workerAllowedSites.map((site) => (
                        <option key={site.id} value={site.id}>
                          {site.name}{site.isPrimary ? ' (Primary)' : ''}
                        </option>
                      ))}
                    </select>
                  </label>
                  <label className="block text-sm">
                    <span className="mb-1 block font-medium">Work category / job (optional)</span>
                    <select
                      aria-label="Work category / job"
                      className="min-h-[44px] w-full rounded border bg-white px-3 py-2 text-base sm:text-sm"
                      disabled={recordSaving}
                      value={recordWorkCategoryId}
                      onChange={(e) => {
                        const nextCategory = e.target.value;
                        setRecordError('');
                        setRecordWorkCategoryId(nextCategory);
                        if (recordUnconfirmedRefresh && recordSiteId !== '' && nextCategory !== '') {
                          setRecordUnconfirmedRefresh(false);
                          setRecordChoicesWarning(null);
                        }
                      }}
                    >
                      <option value="">No work category selected</option>
                      {workerAllowedCategories.map((category) => (
                        <option key={category.id} value={category.id}>
                          {category.name}
                        </option>
                      ))}
                    </select>
                  </label>
                </div>
                {recordPartialChoice && (
                  <p className="text-xs text-amber-800">Choose both a work site and a work category, or leave both blank.</p>
                )}
                {recordSiteAutoOnly && (
                  <p className="text-xs text-neutral-600">
                    Choose a work category to tag this shift at {workerAllowedSites[0].name}, or leave it blank.
                  </p>
                )}
                {recordCategoryAutoOnly && (
                  <p className="text-xs text-neutral-600">
                    Choose a work site to tag this shift under {workerAllowedCategories[0].name}, or leave it blank.
                  </p>
                )}
              </div>
            )}
            <div className="space-y-2">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="text-sm font-medium">Breaks (optional)</span>
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  disabled={recordSaving || offeredBreakTypes.length === 0 || recordBreaks.length >= MAX_RECORD_BREAKS}
                  onClick={addRecordBreak}
                >
                  <Plus aria-hidden="true" className="mr-1 size-4" />
                  Add break
                </Button>
              </div>
              {recordBreaks.length >= MAX_RECORD_BREAKS && (
                <p className="text-xs text-neutral-600">You can record up to {MAX_RECORD_BREAKS} breaks per shift.</p>
              )}
              {recordBreaks.map((item, idx) => (
                <div key={item.id} className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                  <div className="flex items-center justify-between gap-2">
                    <select
                      aria-label={`Break ${idx + 1} type`}
                      className="min-h-[44px] rounded border bg-white px-3 py-2 text-base sm:text-sm"
                      disabled={recordSaving}
                      value={item.breakType}
                      onChange={(e) => {
                        const next = e.target.value as StaffAssistedBreakType;
                        setRecordError('');
                        setRecordBreaks((curr) => curr.map((row) => (row.id === item.id ? { ...row, breakType: next } : row)));
                      }}
                    >
                      {offeredBreakTypes.map((type) => (
                        <option key={type} value={type}>
                          {type === 'paid_rest' ? 'Short break' : type === 'unpaid_meal' ? 'Lunch' : 'On-duty meal'}
                        </option>
                      ))}
                    </select>
                    <button
                      type="button"
                      className="inline-flex min-h-[44px] min-w-[44px] items-center justify-center rounded-lg text-red-700 hover:bg-red-50"
                      aria-label={`Remove break ${idx + 1}`}
                      disabled={recordSaving}
                      onClick={() => {
                        setRecordError('');
                        setRecordBreaks((curr) => curr.filter((row) => row.id !== item.id));
                      }}
                    >
                      <Trash2 aria-hidden="true" className="size-4" />
                    </button>
                  </div>
                  <div className="grid gap-2 sm:grid-cols-2">
                    <label className="block text-xs font-medium text-neutral-700">
                      <span className="mb-1 block">Break {idx + 1} start (Guam time)</span>
                      <Input
                        type="datetime-local"
                        className="min-h-[44px]"
                        aria-label={`Break ${idx + 1} start`}
                        value={item.startLocal}
                        onChange={(e) => {
                          setRecordError('');
                          setRecordBreaks((curr) => curr.map((row) => (row.id === item.id ? { ...row, startLocal: e.target.value } : row)));
                        }}
                        required
                      />
                    </label>
                    <label className="block text-xs font-medium text-neutral-700">
                      <span className="mb-1 block">Break {idx + 1} end (Guam time)</span>
                      <Input
                        type="datetime-local"
                        className="min-h-[44px]"
                        aria-label={`Break ${idx + 1} end`}
                        value={item.endLocal}
                        onChange={(e) => {
                          setRecordError('');
                          setRecordBreaks((curr) => curr.map((row) => (row.id === item.id ? { ...row, endLocal: e.target.value } : row)));
                        }}
                        required
                      />
                    </label>
                  </div>
                  {item.breakType === 'unpaid_meal' && !askMealRelief && (
                    <p className="text-xs text-neutral-600" data-testid="lunch-policy-note">
                      Under the company’s policy, a lunch of any length is recorded unpaid. A long lunch stays paid until a
                      manager reviews it.
                    </p>
                  )}
                  {item.breakType === 'unpaid_meal' && askMealRelief && (
                    <div className="space-y-1">
                      <label className="flex min-h-[44px] items-center gap-2 text-xs text-neutral-800">
                        <input
                          type="checkbox"
                          checked={item.fullyRelieved}
                          disabled={recordSaving}
                          onChange={(e) => {
                            setRecordError('');
                            setRecordBreaks((curr) => curr.map((row) => (
                              row.id === item.id ? { ...row, fullyRelieved: e.target.checked } : row
                            )));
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
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Why the clock could not record it</span>
              <select
                className="min-h-[44px] w-full rounded border px-3 py-2 text-base sm:text-sm"
                value={recordSource}
                onChange={(e) => {
                  setRecordError('');
                  setRecordSource(e.target.value as RecoverySource);
                }}
              >
                <option value="missed_punch">Clock refused or punch missed</option>
                <option value="outage">Outage</option>
                <option value="device_offline">Device offline</option>
              </select>
            </label>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Reason</span>
              <Input
                className="min-h-[44px]"
                value={recordReason}
                onChange={(e) => {
                  setRecordError('');
                  setRecordReason(e.target.value);
                }}
                maxLength={1000}
                required
              />
            </label>
            {!recordSaving && !recordReady && (
              <p className="text-xs text-neutral-600">
                {recordTarget?.employeeId === null
                  ? 'Choose a worker, enter when they started and stopped, and give your reason to record the time.'
                  : 'Enter when the worker started and stopped, and your reason, to record the time.'}
              </p>
            )}
            <DialogFooter>
              <Button type="button" variant="outline" className="min-h-[44px] sm:min-h-9" disabled={recordSaving} onClick={() => setRecordTarget(null)}>Cancel</Button>
              <Button type="submit" className="min-h-[44px] sm:min-h-9" disabled={recordSaving || !recordReady}>Record work</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog
        open={punchTarget !== null}
        onOpenChange={(open) => { if (!open && !punchSaving) setPunchTarget(null); }}
        returnFocusRef={returnFocusRef}
      >
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>{punchTarget?.kind === 'in' ? 'Clock in' : 'Clock out'} {punchTarget?.name}</DialogTitle>
            <DialogDescription>
              {punchTarget?.kind === 'out'
                ? `In since ${punchTarget.workingSince}. ${punchTarget.forgotten ? 'Enter when they actually stopped.' : 'Clock them out now, or at the time they actually stopped.'} The punch is saved under your name with your reason.`
                : 'Clock the worker in now, or earlier today if they forgot. The punch is saved under your name with your reason.'}
            </DialogDescription>
          </DialogHeader>
          <form
            className="space-y-3"
            onSubmit={(e) => {
              e.preventDefault();
              void submitPunch();
            }}
          >
            {punchError && <Alert tone="error">{punchError}</Alert>}
            <label className="block text-sm">
              <span className="mb-1 block font-medium">{punchTarget?.kind === 'in' ? 'Started (Guam time)' : 'Stopped (Guam time)'}</span>
              <Input type="datetime-local" value={punchTime} onChange={(e) => setPunchTime(e.target.value)} required />
            </label>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Reason</span>
              <Input value={punchReason} onChange={(e) => setPunchReason(e.target.value)} maxLength={1000} required />
            </label>
            {!punchSaving && (punchReason.trim() === '' || !punchTime) && (
              <p className="text-xs text-neutral-600">Enter the time and your reason to save the punch.</p>
            )}
            <DialogFooter>
              <Button type="button" variant="outline" disabled={punchSaving} onClick={() => setPunchTarget(null)}>Cancel</Button>
              <Button type="submit" disabled={punchSaving || punchReason.trim() === '' || !punchTime}>
                {punchTarget?.kind === 'in' ? 'Clock in' : 'Clock out'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog
        open={switchTarget !== null}
        onOpenChange={(open) => { if (!open && !switchSaving) setSwitchTarget(null); }}
        returnFocusRef={returnFocusRef}
      >
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Switch work for {switchTarget?.name}</DialogTitle>
            <DialogDescription>
              {`Working under ${switchTarget?.currentName ?? 'no work category'} now. Record the switch they missed, now or when they actually changed work. The shift stays one shift, and the switch is saved under your name with your reason.`}
            </DialogDescription>
          </DialogHeader>
          <form
            className="space-y-3"
            onSubmit={(e) => {
              e.preventDefault();
              void submitSwitch();
            }}
          >
            {switchError && <Alert tone="error">{switchError}</Alert>}
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Switched to</span>
              <select
                className={controlClassName()}
                value={switchCategoryId}
                onChange={(e) => setSwitchCategoryId(e.target.value)}
                required
              >
                <option value="">Choose a work category</option>
                {switchTarget?.categories.map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}
              </select>
            </label>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Switched at (Guam time)</span>
              <Input type="datetime-local" value={switchTime} onChange={(e) => setSwitchTime(e.target.value)} required />
            </label>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Reason</span>
              <Input value={switchReason} onChange={(e) => setSwitchReason(e.target.value)} maxLength={1000} required />
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" disabled={switchSaving} onClick={() => setSwitchTarget(null)}>Cancel</Button>
              <Button type="submit" disabled={switchSaving || switchReason.trim() === '' || !switchTime || !switchCategoryId}>Record switch</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog
        open={breakTarget !== null}
        onOpenChange={(open) => { if (!open && !breakSaving) setBreakTarget(null); }}
        returnFocusRef={returnFocusRef}
      >
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>
              {breakTarget?.kind === 'start' ? `Start break for ${breakTarget.name}` : `End break for ${breakTarget?.name ?? ''}`}
            </DialogTitle>
            <DialogDescription>
              {breakTarget?.kind === 'start'
                ? `In since ${formatWorkingSince(breakTarget.clockedInAt, breakTarget.asOf)}. Start a break now, or at the time they stepped away. Saved under your name with your reason.`
                : `On ${breakTypeLabel(breakTarget?.activeBreakType).toLowerCase()}${breakTarget?.onBreakSince ? ` since ${formatWorkingSince(breakTarget.onBreakSince, breakTarget.asOf)}` : ''}. End the break now, or at the time they returned. Saved under your name with your reason.`}
            </DialogDescription>
          </DialogHeader>
          <form
            className="space-y-3"
            onSubmit={(e) => {
              e.preventDefault();
              void submitBreak();
            }}
          >
            {breakError && <Alert tone="error">{breakError}</Alert>}
            {breakTarget?.kind === 'start' && (
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Break type</span>
                <select
                  aria-label="Break type"
                  className="min-h-11 w-full rounded border bg-white px-3 py-2 text-base sm:text-sm"
                  value={breakOptionId}
                  disabled={breakSaving}
                  onChange={(e) => {
                    setBreakError('');
                    setBreakOptionId(e.target.value);
                  }}
                >
                  {startBreakOptions.map((option) => (
                    <option key={option.id} value={option.id}>
                      {breakOptionLabel(option)}
                    </option>
                  ))}
                </select>
              </label>
            )}
            <label className="block text-sm">
              <span className="mb-1 block font-medium">
                {breakTarget?.kind === 'start' ? 'Break started (Guam time)' : 'Break ended (Guam time)'}
              </span>
              <Input
                type="datetime-local"
                className="min-h-11"
                value={breakTime}
                disabled={breakSaving}
                onChange={(e) => {
                  setBreakError('');
                  setBreakTime(e.target.value);
                  setBreakTimeEdited(true);
                }}
                required
              />
            </label>
            {breakTarget?.kind === 'end' && breakTarget.activeBreakType === 'unpaid_meal' && !askMealRelief && (
              <p className="text-xs text-neutral-600" data-testid="lunch-policy-note">
                Under the company’s policy, a lunch of any length is recorded unpaid. A long lunch stays paid until a manager
                reviews it.
                If the worker worked during lunch, mark it paid in shift review.
              </p>
            )}
            {breakTarget?.kind === 'end' && breakTarget.activeBreakType === 'unpaid_meal' && askMealRelief && (
              <div className="space-y-1.5 rounded-lg border border-neutral-200 bg-neutral-50 p-3" data-testid="lunch-relief-prompt">
                <p className="text-sm font-medium text-neutral-900">Lunch relief check</p>
                <label className="flex min-h-11 cursor-pointer items-center gap-2.5 text-sm text-neutral-800">
                  <input
                    type="checkbox"
                    className="h-4 w-4 shrink-0"
                    checked={breakFullyRelieved}
                    disabled={breakSaving}
                    onChange={(e) => {
                      setBreakError('');
                      setBreakFullyRelieved(e.target.checked);
                    }}
                  />
                  <span>Fully relieved of all duty for the entire lunch (uninterrupted)</span>
                </label>
                <p className="text-xs text-neutral-600">
                  Unpaid only if relieved of all duty for the whole lunch; interrupted or unconfirmed lunches stay paid.
                </p>
              </div>
            )}
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Reason</span>
              <Input
                className="min-h-11"
                value={breakReason}
                disabled={breakSaving}
                onChange={(e) => {
                  setBreakError('');
                  setBreakReason(e.target.value);
                }}
                maxLength={1000}
                required
              />
            </label>
            {!breakSaving && (breakReason.trim() === '' || !breakTime) && (
              <p className="text-xs text-neutral-600">Enter the time and your reason to save the break update.</p>
            )}
            <DialogFooter>
              <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" disabled={breakSaving} onClick={() => setBreakTarget(null)}>Cancel</Button>
              <Button type="submit" className="min-h-11 sm:min-h-11" disabled={breakSaving || breakReason.trim() === '' || !breakTime}>
                {breakTarget?.kind === 'start' ? 'Start break' : 'End break'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
