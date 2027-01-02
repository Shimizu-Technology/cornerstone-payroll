import type {
  OvertimeAuthorizationStatus,
  ShiftDecisionStatus,
  ShiftReviewStatus,
  TimekeepingLocationCheck,
  TimekeepingShiftBreak,
  TimekeepingShiftExceptionItem,
  TimekeepingShiftReviewItem,
} from '@/services/timekeeping-reviews';
import { sameLocalSecond, standingKeptPaidAnswers } from '@/lib/long-break-correction';
import { breakDisplayName, BUILT_IN_BREAK_NAMES } from '@/lib/timekeeping-break-names';

// A break recorded from Dec 26, 2026 has minimum 0 (a lunch of any length is unpaid); one recorded earlier has 1800.

export const REVIEW_STATUS_LABEL: Record<ShiftReviewStatus, string> = {
  pending: 'Waiting',
  approved: 'Approved',
  denied: 'Denied',
  needs_correction: 'Needs a fix',
};

export const REVIEW_STATUS_BADGE: Record<ShiftReviewStatus, 'info' | 'success' | 'warning' | 'danger'> = {
  pending: 'info',
  approved: 'success',
  denied: 'danger',
  needs_correction: 'warning',
};

export const OT_STATUS_LABEL: Record<OvertimeAuthorizationStatus, string> = {
  not_applicable: 'No overtime',
  pending: 'Overtime waiting review',
  approved: 'Overtime approved',
  denied_unauthorized: 'Overtime unapproved (hours still paid)',
};

export const WEEKDAY_NAMES = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

export function weeklyOvertimeSummaries(shifts: readonly TimekeepingShiftReviewItem[]) {
  const summaries = new Map<string, { name: string; startsOn: string; worked: number; overtime: number; scoped: boolean }>();
  for (const shift of shifts) {
    const time = shift.compensable_time;
    const weeks = time.workweek_breakdown ?? {
      [shift.pay_policy.workweek.workweek_started_on]: {
        worked_seconds: time.weekly_worked_seconds,
        overtime_seconds: time.weekly_overtime_seconds,
      },
    };
    for (const [startsOn, week] of Object.entries(weeks)) {
      // All overtime that week, daily overtime included.
      const overtime = week.overtime_seconds ?? 0;
      const key = `${shift.clock_subject_id}:${startsOn}`;
      if (overtime <= 0 || summaries.has(key)) continue;
      summaries.set(key, {
        name: workerDisplayName(shift),
        startsOn,
        worked: week.worked_seconds,
        overtime,
        scoped: time.weekly_totals_scope === 'review_group_scoped',
      });
    }
  }
  return summaries;
}

export const REVIEW_EXCEPTION_LABELS: Record<string, string> = {
  long_break_review: 'Long break',
  stale_shift_review: 'Forgotten clock-out',
  late_delivery_review: 'Late delivery',
  meal_waiver: 'Meal waiver',
  split_shift_emergency: 'Split-shift emergency',
  meal_interruption_report: 'Worked during lunch',
};

export const AUTHORITY_KIND_LABELS: Record<string, string> = {
  worker_report: 'Worker report',
  employer_attestation: 'Employer confirmation',
};

export const ENTRY_SOURCE_LABEL: Record<string, string> = {
  phone: 'Phone clock',
  kiosk: 'Time clock',
  manual_recovery: 'Manager entry',
};

/** The built-in break names the worker's Phone and Kiosk use (WG-Fix-2), so reviewers read the same words. */
export const BREAK_TYPE_WORDS = BUILT_IN_BREAK_NAMES;

/** A break's name: the company's configured name when it has one, else the built-in word. */
export function breakName(shiftBreak: Pick<TimekeepingShiftBreak, 'break_type' | 'break_type_label'>): string {
  return breakDisplayName(shiftBreak.break_type, shiftBreak.break_type_label, humanizeStatus(shiftBreak.break_type));
}

/** Optional self-approval: "Approved own time" and friends for a reviewer's own shift, or null. */
const OWN_TIME_LABEL: Record<string, string> = {
  approved: 'Approved own time',
  needs_correction: 'Sent back own time',
  denied: 'Denied own time',
  pending: 'Undid review of own time',
};

export function ownTimeLabel(
  record: { metadata?: Record<string, unknown> | null; review_status?: string },
): string | null {
  if (record.metadata?.self_review !== true) return null;
  if (record.review_status === undefined) return 'Fixed own time';
  return OWN_TIME_LABEL[record.review_status] ?? 'Reviewed own time';
}

export function reviewStatusLabel(status: string): string {
  return REVIEW_STATUS_LABEL[status as ShiftReviewStatus] ?? humanizeStatus(status);
}

/** The shift was approved, then something that counts toward it changed. */
export function needsReapproval(shift: TimekeepingShiftReviewItem): boolean {
  return shift.current_review_status === 'pending' && Boolean(shift.reapproval_reason);
}

/** Status words for a shift: "Needs re-approval" instead of a bare "Waiting" after a stale approval. */
export function shiftStatusLabel(shift: TimekeepingShiftReviewItem): string {
  return needsReapproval(shift) ? 'Needs re-approval' : reviewStatusLabel(shift.current_review_status);
}

export function shiftStatusBadge(shift: TimekeepingShiftReviewItem): 'info' | 'success' | 'warning' | 'danger' | 'default' {
  return needsReapproval(shift) ? 'warning' : (REVIEW_STATUS_BADGE[shift.current_review_status] ?? 'default');
}

export function exceptionTypeLabel(type: TimekeepingShiftExceptionItem['exception_type']): string {
  return REVIEW_EXCEPTION_LABELS[type] ?? humanizeStatus(type);
}

/**
 * How many of the shift's "I worked during lunch" reports still wait for a reviewer. A report whose
 * lunch was marked paid is done. With W-B1's `lunch_paid_sources` each report is tied to its lunch,
 * and one that no longer matches an unpaid lunch has nothing left to pay. An older payload can't tie
 * a report to a lunch, so its reports wait until every finished unpaid lunch is marked paid.
 */
export function waitingLunchReportCount(
  shift: Pick<TimekeepingShiftReviewItem, 'exceptions' | 'lunch_paid_sources' | 'breaks' | 'effective'>,
): number {
  const reports = shift.exceptions.filter((exc) => exc.exception_type === 'meal_interruption_report');
  if (reports.length === 0) return 0;
  if (shift.lunch_paid_sources) {
    const waitingIds = new Set(
      shift.lunch_paid_sources
        .filter((source) => !source.marked_paid && source.worker_report?.status === 'waiting')
        .map((source) => source.worker_report?.id),
    );
    return reports.filter((exc) => waitingIds.has(exc.id)).length;
  }
  const worked = new Set(shift.effective.worked_meal_break_ids ?? []);
  const unpaidLunchLeft = shift.breaks.some(
    (brk) => brk.break_type === 'unpaid_meal' && brk.status === 'completed' && !brk.paid && !worked.has(brk.id),
  );
  return unpaidLunchLeft ? reports.length : 0;
}

/**
 * The exception badges for a shift: one per kind, never two identical pills. "Worked during lunch"
 * counts only the reports still waiting ("Worked during lunch (2)" for more than one) and goes away
 * once every reported lunch is marked paid.
 */
export function shiftExceptionBadgeLabels(
  shift: Pick<TimekeepingShiftReviewItem, 'exceptions' | 'lunch_paid_sources' | 'breaks' | 'effective'>,
): string[] {
  const labels: string[] = [];
  const seen = new Set<string>();
  for (const exc of shift.exceptions) {
    if (seen.has(exc.exception_type)) continue;
    seen.add(exc.exception_type);
    if (exc.exception_type === 'meal_interruption_report') {
      const waiting = waitingLunchReportCount(shift);
      if (waiting === 0) continue;
      const label = exceptionTypeLabel(exc.exception_type);
      labels.push(waiting > 1 ? `${label} (${waiting})` : label);
      continue;
    }
    const label = exceptionTypeLabel(exc.exception_type);
    if (!labels.includes(label)) labels.push(label);
  }
  return labels;
}

export function authorityKindLabel(kind: string): string {
  return AUTHORITY_KIND_LABELS[kind] ?? humanizeStatus(kind);
}

/** "needs_confirmation" -> "Needs confirmation". */
export function humanizeStatus(value: string | null | undefined): string {
  if (!value) return 'Unconfirmed';
  const words = value.replaceAll('_', ' ').trim();
  return words.charAt(0).toUpperCase() + words.slice(1);
}

export const WORKER_ENTRY_LABEL = 'Worker entry';

/**
 * How the shift was started. The opening punch records the real channel: kiosk shifts are stored
 * with the phone default, and a typed-in shift came from the worker's own app or from a manager.
 */
export function shiftSourceLabel(shift: TimekeepingShiftReviewItem): string {
  const opening = shift.punches.find((punch) => punch.punch_type === 'clock_in');
  if (shift.entry_source === 'manual_recovery' && opening?.entered_by === 'worker') return WORKER_ENTRY_LABEL;
  const source = shift.entry_source === 'phone' && opening?.capture_channel === 'kiosk' ? 'kiosk' : shift.entry_source;
  return ENTRY_SOURCE_LABEL[source] ?? humanizeStatus(source);
}

/** How one punch was recorded, for the drawer's punch list. */
export function punchSourceLabel(punch: TimekeepingShiftReviewItem['punches'][number]): string {
  if (punch.entered_by === 'worker') return WORKER_ENTRY_LABEL;
  if (punch.entered_by === 'staff') return ENTRY_SOURCE_LABEL.manual_recovery;
  return punch.capture_channel === 'kiosk' ? ENTRY_SOURCE_LABEL.kiosk : humanizeStatus(punch.capture_channel);
}

export function workerDisplayName(shift: TimekeepingShiftReviewItem): string {
  return shift.employee?.full_name?.trim() || `Unlinked worker (#${shift.clock_subject_id})`;
}

export function formatShiftLabel(shift: TimekeepingShiftReviewItem): string {
  return `${workerDisplayName(shift)} · ${formatGuamWorkDate(shift.effective.clock_in_work_date)}`;
}

export function workerInitials(name: string): string {
  const parts = name
    .replace(/\([^)]*\)/g, ' ')
    .trim()
    .split(/\s+/)
    .filter(Boolean);
  if (parts.length === 0) return '?';
  const last = parts[parts.length - 1];
  // "Employee 01" and "Employee 02" must not both read "E0": a trailing number is kept whole.
  // Characters, not UTF-16 units, so a name starting with an emoji or astral letter stays whole.
  const firstOf = (part: string) => Array.from(part)[0] ?? '';
  if (parts.length > 1 && /^\d+$/.test(last)) {
    // Strip leading zeros as text: Number() would turn a long digit run into "1e+21".
    const number = last.replace(/^0+/, '') || '0';
    return number.length <= 2 ? `${firstOf(parts[0]).toUpperCase()}${number}` : number.slice(-3);
  }
  if (parts.length === 1) return Array.from(parts[0]).slice(0, 2).join('').toUpperCase();
  return `${firstOf(parts[0])}${firstOf(last)}`.toUpperCase();
}

const AVATAR_TONES = [
  'bg-sky-100 text-sky-800',
  'bg-violet-100 text-violet-800',
  'bg-emerald-100 text-emerald-800',
  'bg-amber-100 text-amber-900',
  'bg-rose-100 text-rose-800',
  'bg-cyan-100 text-cyan-800',
  'bg-indigo-100 text-indigo-800',
  'bg-lime-100 text-lime-800',
] as const;

/** The same color for a worker every time, so two workers with the same initials still look different. */
export function workerAvatarTone(key: string): string {
  let hash = 0;
  for (let index = 0; index < key.length; index += 1) {
    hash = (hash * 31 + key.charCodeAt(index)) | 0;
  }
  return AVATAR_TONES[Math.abs(hash) % AVATAR_TONES.length];
}

/** "Ana Cruz, Ben Santos and Cal Reyes" or, past three names, "Ana Cruz, Ben Santos, Cal Reyes and 2 others". */
export function stillClockedInNames(names: string[], total: number): string {
  const unique = Array.from(new Set(names));
  const shown = unique.slice(0, 3);
  const others = Math.max(0, total - shown.length);
  if (others > 0) {
    return `${shown.join(', ')} and ${others} ${others === 1 ? 'other' : 'others'}`;
  }
  if (shown.length <= 1) return shown[0] ?? '';
  return `${shown.slice(0, -1).join(', ')} and ${shown[shown.length - 1]}`;
}

const ACTIVE_SHIFT_STATUSES = new Set<string>(['working', 'on_break']);

export function isShiftStillClockedIn(shift: TimekeepingShiftReviewItem): boolean {
  return ACTIVE_SHIFT_STATUSES.has(shift.status);
}

/**
 * Only clean, completed, non-self-reviewed waiting shifts qualify for one-click Approve.
 * Overtime, location, exception, locked-period, stuck/uncorrected auto-closed, or active shifts route through the Review drawer.
 */
export function canOneClickApprove(shift: TimekeepingShiftReviewItem): boolean {
  const uncorrectedAutoClose = Boolean(shift.auto_closure) && !shift.effective?.corrected;
  return (
    shift.current_review_status === 'pending'
    && shift.status === 'completed'
    && Boolean(shift.effective.clocked_out_at)
    && !shift.self_review_blocked
    && !shift.compensable_time.overtime_flagged
    && !shift.location_flagged
    && !shift.has_exceptions
    && shift.exceptions.length === 0
    && !shift.attendance?.unscheduled_review_required
    && !shift.period_lock
    && !shift.stuck
    && !uncorrectedAutoClose
  );
}

/**
 * Whether a shift may join a bulk review (such as "Send back for a fix").
 * A shift the system closed at the 12-hour mark has a guessed clock-out, so it
 * needs a reviewer's correction before anyone can include it in bulk.
 */
export function isBulkReviewEligible(shift: TimekeepingShiftReviewItem): boolean {
  const uncorrectedAutoClose = Boolean(shift.auto_closure) && !shift.effective?.corrected;
  return !shift.self_review_blocked && shift.status === 'completed' && !shift.period_lock && !uncorrectedAutoClose;
}

/** Hours approved, with the overtime still waiting for a yes or no (CutoffPendingApprovals.overtime_waiting?). */
export function isOvertimeWaiting(shift: TimekeepingShiftReviewItem): boolean {
  return shift.current_review_status === 'approved' && shift.compensable_time.overtime_authorization_status === 'pending';
}

/** "To do": waiting, sent back for a fix, or overtime waiting. The server's CutoffPendingApprovals.to_do?. */
export function isShiftToDo(shift: TimekeepingShiftReviewItem): boolean {
  return shift.current_review_status === 'pending' || shift.current_review_status === 'needs_correction' || isOvertimeWaiting(shift);
}

/** Whether this reviewer can answer the overtime from the list. Locked time and their own shift open the panel instead. */
export function canApproveOvertime(shift: TimekeepingShiftReviewItem): boolean {
  return isOvertimeWaiting(shift) && shift.status === 'completed' && !shift.self_review_blocked && !shift.period_lock;
}

/**
 * Whether a shift can be approved in bulk. Already-approved (and other
 * non-pending) shifts are excluded because bulk Approve only accepts shifts
 * waiting for review.
 */
export function isBulkApproveEligible(shift: TimekeepingShiftReviewItem): boolean {
  return isBulkReviewEligible(shift) && shift.current_review_status === 'pending' && !hasUnsettledLongBreak(shift);
}

/**
 * A break flagged as long (it ran past the company's limit, so it was saved paid) that no reviewer has
 * settled yet. It's settled only by what the drawer shows: a real lunch time saved inside it, the latest
 * correction marking that lunch paid, or a "Keep this break paid" answer that stands
 * (standingKeptPaidAnswers). The same rule as Timekeeping::ShiftReview.unsettled_long_break_ids.
 * Bulk Approve leaves such a shift out; the reviewer opens it and enters the real lunch or keeps it paid.
 */
export function hasUnsettledLongBreak(shift: TimekeepingShiftReviewItem): boolean {
  const sources = shift.long_break_corrections ?? [];
  if (sources.length === 0) return false;
  const latest = [...shift.corrections].sort((a, b) => a.revision_number - b.revision_number).at(-1);
  const settledBreakIds = new Set([
    ...(shift.effective.unpaid_meal_intervals ?? []).map((row) => String(row.source_break_id)),
    ...(latest?.worked_meal_break_ids ?? []).map(String),
  ]);
  const standing = standingKeptPaidAnswers(shift);
  return sources.some((source) => {
    const id = String(source.source_break_id);
    return !settledBreakIds.has(id) && !standing.has(id);
  });
}

export type PolicyAttentionReason = { key: 'minor_break' | 'missed_meal'; label: string; detail: string };

/**
 * Why a shift's break rules need a look, in plain words. A minor (under 18) may not work more than
 * 4 hours in a row without a 30-minute break (19 GCA § 11106(d)), and no waiver clears it. The adult
 * 5-hour meal flag follows the server's meal_required (already false for confirmed exempt staff) and
 * stays quiet after a qualifying meal or an effective waiver.
 */
export function policyAttentionReasons(shift: Pick<TimekeepingShiftReviewItem, 'policy_summary'>): PolicyAttentionReason[] {
  const policy = shift.policy_summary ?? {};
  const reasons: PolicyAttentionReason[] = [];
  if (policy.minor_break_missing === true) {
    reasons.push({
      key: 'minor_break',
      label: 'Minor break needed',
      detail: 'Minor break needed (over 4 continuous hours without a 30-min break)',
    });
  }
  // The server already clears meal_required for confirmed exempt staff, so it alone decides.
  const missedMeal = policy.meal_required === true
    && policy.qualifying_unpaid_meal_taken !== true
    && policy.meal_waiver_effective !== true;
  if (missedMeal) {
    reasons.push({
      key: 'missed_meal',
      label: 'Missed lunch',
      detail: 'Missed lunch (over 5 hours without a 30-min lunch)',
    });
  }
  return reasons;
}

/** The server decides, so the marked cards, the count and the list it opens always agree. */
export function shiftNeedsAttention(shift: TimekeepingShiftReviewItem): boolean {
  if (shift.needs_attention !== undefined) return shift.needs_attention;
  const uncorrectedAutoClose = Boolean(shift.auto_closure) && !shift.effective?.corrected;
  return (
    isShiftStillClockedIn(shift)
    || Boolean(shift.stuck)
    || uncorrectedAutoClose
    || shift.has_exceptions
    || shift.exceptions.length > 0
    || Boolean(shift.location_flagged)
    || (shift.compensable_time.overtime_flagged && shift.current_review_status !== 'approved')
    || (Boolean(shift.attendance?.unscheduled_review_required) && shift.current_review_status !== 'approved')
    || shift.current_review_status === 'needs_correction'
  );
}

/**
 * Plain-English break label (fixes p1.12 nit #4: short meal breaks
 * never read as "Unpaid Meal · Paid", while preserving qualifying unpaid meal detail).
 */
export function formatBreakLabel(
  shiftBreak: Pick<TimekeepingShiftBreak, 'break_type' | 'paid' | 'duration_seconds' | 'qualifying_unpaid_meal' | 'minimum_unpaid_meal_seconds' | 'break_type_label'>,
): string {
  const minimum = shiftBreak.minimum_unpaid_meal_seconds ?? 0;
  const type = shiftBreak.break_type;
  const name = breakName(shiftBreak);
  const isMeal = type === 'unpaid_meal' || type === 'meal';
  if (isMeal) {
    if (shiftBreak.paid) {
      if (shiftBreak.duration_seconds !== null && shiftBreak.duration_seconds < minimum) {
        return `${name} · Paid (under ${minimum / 60} min)`;
      }
      return `${name} · Paid`;
    }
    // Any lunch is unpaid, but only 30 minutes counts as the full meal the 5-hour rule asks for.
    if (!shiftBreak.qualifying_unpaid_meal || (shiftBreak.duration_seconds ?? 0) < 1800) return `${name} · Unpaid`;
    // A company that renamed the break (say "Dinner") gets neutral wording.
    return `${name} · Unpaid · ${name === 'Lunch' ? 'Full lunch break' : 'Full meal break'}`;
  }
  return `${name} · ${shiftBreak.paid ? 'Paid' : 'Unpaid'}`;
}

/**
 * Break length in whole completed minutes, the rule the worker's phone and the time clock use, so
 * 31 min 40 sec is 31 everywhere. A break under a minute reads "< 1", never 0.
 */
export function wholeBreakMinutes(seconds: number): string {
  if (seconds > 0 && seconds < 60) return '< 1';
  return String(Math.max(0, Math.floor(seconds / 60)));
}

export function formatShiftBreakSummary(shift: TimekeepingShiftReviewItem): string {
  if (!shift.effective.corrected && shift.breaks.length > 0) {
    const labels = shift.breaks.map((shiftBreak) => {
      if (!shiftBreak.ended_at || shiftBreak.status !== 'completed') {
        return 'Break in progress';
      }
      const seconds = shiftBreak.duration_seconds ?? 0;
      const minimum = shiftBreak.minimum_unpaid_meal_seconds ?? 0;
      const isMeal = shiftBreak.break_type === 'unpaid_meal' || shiftBreak.break_type === 'meal';
      if (isMeal && shiftBreak.paid && shiftBreak.duration_seconds !== null && seconds < minimum) {
        return `${breakName(shiftBreak)} · Paid (under ${minimum / 60} min, ${wholeBreakMinutes(seconds)}m)`;
      }
      return seconds > 0 ? `${formatBreakLabel(shiftBreak)} (${wholeBreakMinutes(seconds)}m)` : formatBreakLabel(shiftBreak);
    });
    return labels.join(' · ');
  }

  const parts: string[] = [];
  if (shift.effective.unpaid_break_seconds > 0) {
    parts.push(`${wholeBreakMinutes(shift.effective.unpaid_break_seconds)}m unpaid lunch`);
  }
  if (shift.effective.paid_break_seconds > 0) {
    parts.push(`${wholeBreakMinutes(shift.effective.paid_break_seconds)}m paid breaks`);
  }
  return parts.length > 0 ? parts.join(' · ') : 'No breaks recorded';
}

export function toGuamLocalInput(iso: string | null): string {
  if (!iso) return '';
  // ISO strings returned by the backend are already in Pacific/Guam (+10:00).
  // Preserve seconds when present so editing another field never truncates them.
  const secMatch = iso.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})/);
  if (secMatch) return secMatch[1];
  const minMatch = iso.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})/);
  return minMatch ? minMatch[1] : '';
}

export function fromGuamLocalInput(localValue: string): string {
  if (!localValue) return '';
  if (/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/.test(localValue)) {
    return `${localValue}+10:00`;
  }
  return `${localValue}:00+10:00`;
}

export function formatBreakMinutesInput(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds <= 0) return '0';
  return String(Math.floor(seconds / 60));
}

export function parseValidBreakMinutes(raw: string): number | null {
  const trimmed = raw.trim();
  if (!trimmed) return 0;
  const value = Number(trimmed);
  if (!Number.isFinite(value) || value < 0) return null;
  return value;
}

export function breakMinutesToSeconds(minutes: string): number {
  const parsed = parseValidBreakMinutes(minutes);
  return parsed === null ? 0 : Math.round(parsed * 60);
}

export function formatGuamWorkDate(workDate: string): string {
  const match = workDate.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  if (!match) return workDate;
  const date = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]), 12, 0, 0));
  if (Number.isNaN(date.getTime())) return workDate;
  return date.toLocaleDateString('en-US', {
    timeZone: 'UTC',
    weekday: 'short',
    month: 'short',
    day: 'numeric',
  });
}

export function formatGuamClockTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return date.toLocaleTimeString('en-US', {
    timeZone: 'Pacific/Guam',
    hour: 'numeric',
    minute: '2-digit',
  });
}

export function formatGuamTime(iso: string): string {
  return new Date(iso).toLocaleString('en-US', {
    timeZone: 'Pacific/Guam',
    weekday: 'short',
    hour: 'numeric',
    minute: '2-digit',
  });
}

/** Full Guam date and time for admin reading, e.g. "Dec 8, 2026, 6:50:57 PM Guam time" (raw ISO stays in dateTime/title). */
export function formatGuamDateTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return `${date.toLocaleString('en-US', {
    timeZone: 'Pacific/Guam',
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
    second: '2-digit',
  })} Guam time`;
}

export interface WorkerEnteredStop {
  statedAt: string;
  recordedAt: string;
  /** "2:43 PM", or "8:01 AM on Sun, Dec 6" when it was entered on another Guam day. */
  recordedLabel: string;
}

/** The stop time the worker entered themselves ("I stopped earlier"), or null for a live clock-out. */
export function workerEnteredStop(shift: TimekeepingShiftReviewItem): WorkerEnteredStop | null {
  const punch = shift.punches.find((row) => row.punch_type === 'clock_out' && row.worker_entered_at);
  if (!punch?.worker_entered_at) return null;
  const recordedAt = punch.worker_entered_at;
  const guamDay = (iso: string) => new Date(iso).toLocaleDateString('en-CA', { timeZone: 'Pacific/Guam' });
  const time = formatGuamClockTime(recordedAt);
  const day = guamDay(recordedAt);
  return {
    statedAt: punch.occurred_at,
    recordedAt,
    recordedLabel: day === guamDay(punch.occurred_at) ? time : `${time} on ${formatGuamWorkDate(day)}`,
  };
}

/** Whether the shift still ends at the time the worker entered, not at a reviewer's correction. */
export function endsAtWorkerEnteredStop(shift: TimekeepingShiftReviewItem, stop: WorkerEnteredStop): boolean {
  const end = shift.effective.clocked_out_at;
  return end !== null && new Date(end).getTime() === new Date(stop.statedAt).getTime();
}

/** Whether a datetime-local value is a different time from the recorded one. */
export function isClockInputChanged(value: string, recordedIso: string | null): boolean {
  return !sameLocalSecond(value, toGuamLocalInput(recordedIso));
}

/**
 * Whether a break-minutes value would submit different whole seconds from the recorded total, or from
 * the whole minutes the form started with. An invalid value counts as changed.
 */
export function isBreakInputChanged(value: string, recordedSeconds: number): boolean {
  if (parseValidBreakMinutes(value) === null) return true;
  const seconds = breakMinutesToSeconds(value);
  return seconds !== recordedSeconds && seconds !== breakMinutesToSeconds(formatBreakMinutesInput(recordedSeconds));
}

export function decisionReasonRequired(
  status: ShiftDecisionStatus,
  overtimeStatus: OvertimeAuthorizationStatus,
  hasTimeEdits = false,
  lockOverride = false,
): boolean {
  return status !== 'approved' || overtimeStatus === 'denied_unauthorized' || hasTimeEdits || lockOverride;
}

export function decisionReasonLabel(required: boolean): string {
  return required ? 'Note for employee (required)' : 'Note for employee (optional)';
}

export function decisionReasonHelperText(
  status: ShiftDecisionStatus,
  overtimeStatus: OvertimeAuthorizationStatus,
  hasTimeEdits = false,
): string {
  if (status === 'needs_correction') {
    return 'Required for Needs a fix so the employee knows what to fix.';
  }
  if (status === 'denied') {
    return 'Required when denying a shift so the employee and payroll record show why.';
  }
  if (overtimeStatus === 'denied_unauthorized') {
    return 'Required when marking overtime unapproved so the record shows why (worked hours are still paid).';
  }
  if (hasTimeEdits) {
    return 'Required when changing shift times or breaks so the employee and audit log show why.';
  }
  return 'Optional when approving a shift. Leave blank to approve without a note.';
}

export function decisionReasonPlaceholder(
  status: ShiftDecisionStatus,
  overtimeStatus: OvertimeAuthorizationStatus,
  hasTimeEdits = false,
): string {
  if (status === 'needs_correction') {
    return 'Explain what needs to be fixed on this shift';
  }
  if (status === 'denied') {
    return 'Explain why this shift is being denied';
  }
  if (overtimeStatus === 'denied_unauthorized') {
    return 'Explain why overtime was not approved';
  }
  if (hasTimeEdits) {
    return 'Explain why shift times or breaks were changed';
  }
  return 'Optional note for the employee or audit log';
}

export function locationCheckText(check: TimekeepingLocationCheck): string {
  const site = check.site_name ?? 'the site';
  const accuracy = check.accuracy_meters !== null ? `, phone accurate to ${check.accuracy_meters} m` : '';
  switch (check.result) {
    case 'inside':
      return `Location: at ${site} (${check.distance_meters ?? 0} m from the pin${accuracy})`;
    case 'outside':
      return `Location: about ${check.distance_meters ?? '?'} m from ${site}, radius ${check.radius_meters ?? '?'} m${accuracy}`;
    case 'refused':
      return 'Location: the worker did not share it';
    case 'unavailable':
      return `Location: unavailable${check.reason ? ` (${check.reason.replaceAll('_', ' ')})` : ''}`;
    default:
      return 'Location: not checked (site has no pin)';
  }
}

export function derivePairedShiftId(
  exc: { shift_id?: string | null; related_shift_id?: string | null },
  selectedShiftId: string,
): string {
  const anchorId = exc.shift_id?.trim() || '';
  const relatedId = exc.related_shift_id?.trim() || '';
  if (anchorId && anchorId !== selectedShiftId && relatedId === selectedShiftId) {
    return anchorId;
  }
  if (relatedId && relatedId !== selectedShiftId && (!anchorId || anchorId === selectedShiftId)) {
    return relatedId;
  }
  return '';
}

export function findPendingSplitPairedShiftId(shift: TimekeepingShiftReviewItem): string {
  const attestedPairs = new Set(
    shift.exceptions
      .filter((exc) => exc.exception_type === 'split_shift_emergency' && exc.authority_kind === 'employer_attestation')
      .map((exc) => derivePairedShiftId(exc, shift.id))
      .filter(Boolean),
  );
  const workerReports = shift.exceptions.filter(
    (exc) => exc.exception_type === 'split_shift_emergency' && exc.authority_kind === 'worker_report',
  );
  const unattested = workerReports.find((exc) => {
    const otherId = derivePairedShiftId(exc, shift.id);
    return Boolean(otherId) && !attestedPairs.has(otherId);
  });
  const candidate = unattested ?? workerReports.find((exc) => Boolean(derivePairedShiftId(exc, shift.id)));
  return candidate ? derivePairedShiftId(candidate, shift.id) : '';
}
