import type {
  MealReliefBasis,
  TimekeepingShiftReviewItem,
  TimekeepingUnpaidMealIntervalInput,
} from '@/services/timekeeping-reviews';

// Mirrors Timekeeping::ShiftReview's long-break correction rule (spec 8.13) so the manager sees
// the paid and unpaid result before saving. The server stays the authority.

export const QUALIFYING_MEAL_SECONDS = 30 * 60;
const GUAM_OFFSET_MS = 10 * 60 * 60 * 1000; // Pacific/Guam has no daylight saving.

export interface RealBreakDraft {
  enabled: boolean;
  start: string;
  end: string;
  reliefBasis: MealReliefBasis;
}

export type RealBreakDrafts = Record<string, RealBreakDraft>;

export interface LongBreakPreview {
  /** True when at least one real break is switched on. */
  usingRealBreaks: boolean;
  /** True when the latest correction had real breaks and every one is now switched off. */
  clearing: boolean;
  problems: Record<string, string | null>;
  valid: boolean;
  paidSeconds: number;
  unpaidSeconds: number;
  workedSeconds: number;
  intervals: TimekeepingUnpaidMealIntervalInput[];
}

/** Any ISO 8601 instant as a Guam `datetime-local` value, keeping milliseconds when present. */
export function guamLocalInputFromIso(iso: string): string {
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return '';
  const local = new Date(ms + GUAM_OFFSET_MS).toISOString(); // YYYY-MM-DDTHH:MM:SS.sssZ
  return local.endsWith('.000Z') ? local.slice(0, 19) : local.slice(0, 23);
}

/** A Guam `datetime-local` value (minutes, seconds or milliseconds) as an ISO string with +10:00. */
export function isoFromGuamLocalInput(local: string): string {
  if (!local) return '';
  return /T\d{2}:\d{2}$/.test(local) ? `${local}:00+10:00` : `${local}+10:00`;
}

function msFromGuamLocal(local: string): number | null {
  if (!local) return null;
  const ms = Date.parse(isoFromGuamLocalInput(local));
  return Number.isNaN(ms) ? null : ms;
}

function wholeSeconds(startMs: number, endMs: number): number {
  return Math.floor((endMs - startMs) / 1000);
}

export function initialRealBreakDrafts(shift: TimekeepingShiftReviewItem): RealBreakDrafts {
  const saved = shift.effective.unpaid_meal_intervals ?? [];
  return Object.fromEntries((shift.long_break_corrections ?? []).map((source) => {
    const interval = saved.find((row) => String(row.source_break_id) === source.source_break_id);
    return [source.source_break_id, {
      enabled: Boolean(interval),
      start: guamLocalInputFromIso(interval?.started_at ?? source.started_at),
      end: guamLocalInputFromIso(interval?.ended_at ?? source.ended_at),
      reliefBasis: interval?.relief_basis ?? 'confirmed_with_worker',
    }];
  }));
}

export function previewLongBreakCorrection({
  shift,
  drafts,
  clockIn,
  clockOut,
  paidOverrideSeconds,
  unpaidOverrideSeconds,
}: {
  shift: TimekeepingShiftReviewItem;
  drafts: RealBreakDrafts;
  /** Guam `datetime-local` values from the correction form. */
  clockIn: string;
  clockOut: string;
  /** The reviewer's own paid break seconds, when they typed one. */
  paidOverrideSeconds: number | null;
  /** The reviewer's own unpaid break seconds; ignored while real breaks set the unpaid total. */
  unpaidOverrideSeconds: number | null;
}): LongBreakPreview {
  const sources = shift.long_break_corrections ?? [];
  const priorReplaced = new Set((shift.effective.unpaid_meal_intervals ?? []).map((row) => String(row.source_break_id)));
  const inMs = msFromGuamLocal(clockIn);
  const outMs = msFromGuamLocal(clockOut);
  const problems: Record<string, string | null> = {};
  const accepted: { id: string; startMs: number; endMs: number; seconds: number; reliefBasis: MealReliefBasis }[] = [];

  for (const source of sources) {
    const draft = drafts[source.source_break_id];
    problems[source.source_break_id] = null;
    if (!draft?.enabled) continue;

    const startMs = msFromGuamLocal(draft.start);
    const endMs = msFromGuamLocal(draft.end);
    const breakStart = Date.parse(source.started_at);
    const breakEnd = Date.parse(source.ended_at);
    let problem: string | null = null;
    if (startMs == null || endMs == null) {
      problem = 'Enter when the real break started and ended.';
    } else if (endMs <= startMs) {
      problem = 'The real break must end after it starts.';
    } else if (startMs < breakStart || endMs > breakEnd) {
      problem = 'Keep the real break inside the recorded break.';
    } else if (inMs == null || outMs == null || startMs < inMs || endMs > outMs) {
      problem = 'Keep the real break inside the corrected shift.';
    } else if (wholeSeconds(startMs, endMs) < QUALIFYING_MEAL_SECONDS) {
      problem = 'A meal under 30 minutes stays paid, so it can’t be taken off.';
    } else if (draft.reliefBasis === 'worker_answer_at_kiosk' && !source.worker_said_relieved) {
      problem = 'The worker didn’t say they did no work. Confirm it with them.';
    } else if (accepted.some((row) => startMs < row.endMs && row.startMs < endMs)) {
      problem = 'Real breaks can’t overlap.';
    }
    problems[source.source_break_id] = problem;
    if (problem == null && startMs != null && endMs != null) {
      accepted.push({ id: source.source_break_id, startMs, endMs, seconds: wholeSeconds(startMs, endMs), reliefBasis: draft.reliefBasis });
    }
  }

  const enabledIds = sources.filter((source) => drafts[source.source_break_id]?.enabled).map((source) => source.source_break_id);
  const usingRealBreaks = enabledIds.length > 0;
  // Only a break the form shows can be switched off, so only then does saving send [].
  const clearing = !usingRealBreaks && sources.some((source) => priorReplaced.has(source.source_break_id));
  const valid = Object.values(problems).every((problem) => problem == null);
  const elapsed = inMs != null && outMs != null && outMs > inMs ? Math.round((outMs - inMs) / 1000) : 0;

  let paidSeconds: number;
  let unpaidSeconds: number;
  if (usingRealBreaks) {
    const recordedMeals = shift.breaks.filter((brk) => {
      if (brk.status !== 'completed' || !brk.qualifying_unpaid_meal || !brk.ended_at) return false;
      return inMs != null && outMs != null && Date.parse(brk.started_at) >= inMs && Date.parse(brk.ended_at) <= outMs;
    });
    unpaidSeconds = recordedMeals.reduce((sum, brk) => sum + (brk.duration_seconds ?? 0), 0)
      + accepted.reduce((sum, row) => sum + row.seconds, 0);
    const durationOf = (id: string) => shift.breaks.find((brk) => brk.id === id)?.duration_seconds ?? 0;
    const replaced = new Set(enabledIds);
    const newlyReplaced = [...replaced].filter((id) => !priorReplaced.has(id)).reduce((sum, id) => sum + durationOf(id), 0);
    const restored = [...priorReplaced].filter((id) => !replaced.has(id)).reduce((sum, id) => sum + durationOf(id), 0);
    paidSeconds = paidOverrideSeconds ?? Math.max(shift.effective.paid_break_seconds - newlyReplaced + restored, 0);
  } else if (clearing) {
    paidSeconds = paidOverrideSeconds ?? shift.original.paid_break_seconds;
    unpaidSeconds = unpaidOverrideSeconds ?? shift.original.unpaid_break_seconds;
  } else {
    paidSeconds = paidOverrideSeconds ?? shift.effective.paid_break_seconds;
    unpaidSeconds = unpaidOverrideSeconds ?? shift.effective.unpaid_break_seconds;
  }

  return {
    usingRealBreaks,
    clearing,
    problems,
    valid,
    paidSeconds,
    unpaidSeconds,
    workedSeconds: Math.max(elapsed - unpaidSeconds, 0),
    intervals: accepted.map((row) => ({
      started_at: isoFromGuamLocalInput(drafts[row.id].start),
      ended_at: isoFromGuamLocalInput(drafts[row.id].end),
      source_break_id: Number(row.id),
      relief_basis: row.reliefBasis,
    })),
  };
}

/** "4 h 35 min", "45 min", "0 min": durations in words, never decimals. */
export function formatDurationWords(seconds: number): string {
  const totalMinutes = Math.floor(Math.max(seconds, 0) / 60);
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (hours === 0) return `${minutes} min`;
  return minutes === 0 ? `${hours} h` : `${hours} h ${minutes} min`;
}
