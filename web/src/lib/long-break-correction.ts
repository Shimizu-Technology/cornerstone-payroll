import type {
  MealReliefBasis,
  TimekeepingLongBreakCorrectionSource,
  TimekeepingShiftReviewItem,
  TimekeepingUnpaidMealInterval,
  TimekeepingUnpaidMealIntervalInput,
} from '@/services/timekeeping-reviews';

// Mirrors Timekeeping::ShiftReview's long-break correction rule (spec 8.13) so the manager sees
// the paid and unpaid result before saving. The server stays the authority.
//
// Recorded times carry microseconds (23:30:00.412839+10:00). A datetime-local input with step=1
// only holds whole seconds, so the inputs show whole seconds while any time the reviewer hasn't
// typed in is used, and sent, as the exact recorded ISO string.

export const QUALIFYING_MEAL_SECONDS = 30 * 60;
const GUAM_OFFSET_MS = 10 * 60 * 60 * 1000; // Pacific/Guam has no daylight saving.

export interface RealBreakDraft {
  enabled: boolean;
  /** Whole-second Guam datetime-local values shown in the inputs. */
  start: string;
  end: string;
  /** False until the reviewer types in the field; the exact recorded time is used instead. */
  startEdited: boolean;
  endEdited: boolean;
  reliefBasis: MealReliefBasis;
  /** "Keep this break paid": the worker worked through it, or it was a paid break. Never with `enabled`. */
  keepPaid: boolean;
  /** True once the reviewer changes anything for this break. */
  touched: boolean;
}

export type RealBreakDrafts = Record<string, RealBreakDraft>;

export interface LongBreakPreview {
  /** True when at least one real break is switched on. */
  usingRealBreaks: boolean;
  /** Saved real breaks nobody touched: leave unpaid_meal_intervals out so the server carries them forward. */
  carryForward: boolean;
  /** The latest correction had real breaks and the reviewer switched every one off: send []. */
  clearing: boolean;
  problems: Record<string, string | null>;
  valid: boolean;
  paidSeconds: number;
  unpaidSeconds: number;
  workedSeconds: number;
  intervals: TimekeepingUnpaidMealIntervalInput[];
}

/** Microseconds since the epoch, keeping every fractional digit Date.parse would drop. */
export function microsFromIso(iso: string): number | null {
  const match = iso.match(/^(.*T\d{2}:\d{2}(?::\d{2})?)(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?$/);
  if (!match) return null;
  const ms = Date.parse(`${match[1]}${match[3] ?? ''}`);
  if (Number.isNaN(ms)) return null;
  const fraction = Number((match[2] ?? '').padEnd(6, '0').slice(0, 6));
  return ms * 1000 + fraction;
}

/** Any ISO 8601 instant as a whole-second Guam datetime-local value (seconds are floored). */
export function guamLocalInputFromIso(iso: string): string {
  const micros = microsFromIso(iso);
  if (micros == null) return '';
  const wholeMs = Math.floor(micros / 1_000_000) * 1000;
  return new Date(wholeMs + GUAM_OFFSET_MS).toISOString().slice(0, 19);
}

/** A Guam datetime-local value (minutes or seconds) as an ISO string with +10:00. */
export function isoFromGuamLocalInput(local: string): string {
  if (!local) return '';
  return /T\d{2}:\d{2}$/.test(local) ? `${local}:00+10:00` : `${local}+10:00`;
}

/** Same datetime-local second; browsers may write 18:00:00 as "18:00" or "18:00:00.000". */
export function sameLocalSecond(a: string, b: string): boolean {
  const normalize = (local: string) => (/T\d{2}:\d{2}$/.test(local) ? `${local}:00` : local.replace(/\.0+$/, ''));
  return normalize(a) === normalize(b);
}

function wholeSecond(micros: number): number {
  return Math.floor(micros / 1_000_000);
}

function savedIntervalsFor(shift: TimekeepingShiftReviewItem, sourceBreakId: string): TimekeepingUnpaidMealInterval[] {
  return (shift.effective.unpaid_meal_intervals ?? []).filter((row) => String(row.source_break_id) === sourceBreakId);
}

export function initialRealBreakDrafts(shift: TimekeepingShiftReviewItem): RealBreakDrafts {
  return Object.fromEntries((shift.long_break_corrections ?? []).map((source) => {
    const saved = savedIntervalsFor(shift, source.source_break_id)[0];
    return [source.source_break_id, {
      enabled: Boolean(saved),
      start: guamLocalInputFromIso(saved?.started_at ?? source.started_at),
      end: guamLocalInputFromIso(saved?.ended_at ?? source.ended_at),
      startEdited: false,
      endEdited: false,
      reliefBasis: saved?.relief_basis ?? 'confirmed_with_worker',
      keepPaid: !saved && longBreakKeptPaid(shift, source.source_break_id),
      touched: false,
    }];
  }));
}

/** Whether any "Keep this break paid" answer now differs from the one that still stands. */
export function keptPaidDraftsChanged(shift: TimekeepingShiftReviewItem, drafts: RealBreakDrafts): boolean {
  const initial = initialRealBreakDrafts(shift);
  return Object.entries(drafts).some(([id, draft]) => initial[id] !== undefined && draft.keepPaid !== initial[id].keepPaid);
}

/** The breaks to send as kept paid (kept_paid_break_ids). */
export function keptPaidBreakIds(drafts: RealBreakDrafts): number[] {
  return Object.entries(drafts).filter(([, draft]) => draft.keepPaid).map(([id]) => Number(id)).sort((a, b) => a - b);
}

/** Whether any real-break row now differs from what is saved; switching one on and off again does not count. */
export function realBreakDraftsChanged(shift: TimekeepingShiftReviewItem, drafts: RealBreakDrafts): boolean {
  const initial = initialRealBreakDrafts(shift);
  return Object.entries(drafts).some(([id, draft]) => {
    const start = initial[id];
    if (!draft.touched || !start) return false;
    if (draft.enabled !== start.enabled) return true;
    return draft.enabled && (
      !sameLocalSecond(draft.start, start.start)
      || !sameLocalSecond(draft.end, start.end)
      || draft.reliefBasis !== start.reliefBasis
    );
  });
}

type ReviewShift = Pick<TimekeepingShiftReviewItem, 'long_break_corrections' | 'corrections' | 'exceptions' | 'effective'>;

/**
 * The "Keep this break paid" answers that stand, as break id to when each was given (ms). The same
 * function as Timekeeping::ShiftReview.standing_kept_paid_answers; the drawer, the list, bulk approve
 * and the server all read it (docs/contracts/fixtures/unsettled_long_break.v1.json).
 *
 * An answer stands when it was given at or after its break's latest flag, so a newer flag asks again.
 * Only the latest correction's answers count. When that correction was saved before answers were
 * recorded (its kept_paid_breaks is missing or null), the old rule stands in for the shift's only
 * flagged break: an old correction saved since the flag that marks no new lunch paid keeps it paid,
 * dated when that correction was saved. It never does for a break that has a real lunch time or is
 * marked worked: that was the answer instead, and clearing it must ask again.
 */
export function standingKeptPaidAnswers(shift: ReviewShift): Map<string, number> {
  const standing = new Map<string, number>();
  const sources = shift.long_break_corrections ?? [];
  const corrections = [...(shift.corrections ?? [])].sort((a, b) => a.revision_number - b.revision_number);
  const latest = corrections.at(-1);
  if (sources.length === 0 || !latest) return standing;

  const latestFlag = (source: TimekeepingLongBreakCorrectionSource): number | undefined => {
    const flaggedAt = (shift.exceptions ?? []).filter((exc) => source.exception_ids.map(String).includes(String(exc.id)))
      .map((exc) => Date.parse(exc.recorded_at)).filter(Number.isFinite);
    return flaggedAt.length > 0 ? Math.max(...flaggedAt) : undefined;
  };

  if (latest.kept_paid_breaks != null) {
    for (const row of latest.kept_paid_breaks) {
      const id = String(row.break_id);
      const source = sources.find((item) => String(item.source_break_id) === id);
      const flaggedAt = source ? latestFlag(source) : undefined;
      const answeredAt = row.answered_at ? Date.parse(row.answered_at) : Number.NaN;
      if (flaggedAt !== undefined && Number.isFinite(answeredAt) && answeredAt >= flaggedAt) standing.set(id, answeredAt);
    }
    return standing;
  }

  if (sources.length !== 1) return standing;
  const soleId = String(sources[0].source_break_id);
  const otherAnswers = [
    ...(shift.effective.unpaid_meal_intervals ?? []).map((row) => String(row.source_break_id)),
    ...(latest.worked_meal_break_ids ?? []).map(String),
  ];
  if (otherAnswers.includes(soleId)) return standing;
  const flaggedAt = latestFlag(sources[0]);
  if (flaggedAt === undefined) return standing;
  const markedPaid = (index: number) => corrections[index]?.worked_meal_break_ids ?? [];
  const oldAnswers = corrections
    .filter((row, index) => row.kept_paid_breaks == null && markedPaid(index).length <= markedPaid(index - 1).length)
    .map((row) => Date.parse(row.recorded_at))
    .filter((at) => Number.isFinite(at) && at >= flaggedAt);
  if (oldAnswers.length > 0) standing.set(soleId, Math.max(...oldAnswers));
  return standing;
}

/** Whether this flagged break's "Keep this break paid" answer stands (standingKeptPaidAnswers). */
export function longBreakKeptPaid(shift: ReviewShift, sourceBreakId: string): boolean {
  return standingKeptPaidAnswers(shift).has(String(sourceBreakId));
}

interface CandidateRow {
  sourceBreakId: string;
  startIso: string;
  endIso: string;
  reliefBasis: MealReliefBasis;
}

/** The rows a draft stands for: saved rows verbatim while untouched, otherwise one row. */
function candidateRows(shift: TimekeepingShiftReviewItem, source: TimekeepingLongBreakCorrectionSource, draft: RealBreakDraft): CandidateRow[] {
  const saved = savedIntervalsFor(shift, source.source_break_id);
  if (!draft.touched && saved.length > 0) {
    return saved.map((row) => ({
      sourceBreakId: source.source_break_id, startIso: row.started_at, endIso: row.ended_at, reliefBasis: row.relief_basis,
    }));
  }
  // A typed time put back to the second the form started with means the exact recorded time again.
  const exactUnlessChanged = (edited: boolean, typed: string, recordedIso: string) =>
    (edited && !sameLocalSecond(typed, guamLocalInputFromIso(recordedIso)) ? isoFromGuamLocalInput(typed) : recordedIso);
  let startIso = exactUnlessChanged(draft.startEdited, draft.start, saved[0]?.started_at ?? source.started_at);
  const endIso = exactUnlessChanged(draft.endEdited, draft.end, saved[0]?.ended_at ?? source.ended_at);
  // A typed start in the same second the break began means the break's start: the input can't hold
  // the recorded microseconds, and the whole second alone would fall just before the break.
  const typedStart = draft.startEdited ? microsFromIso(startIso) : null;
  const breakStart = microsFromIso(source.started_at);
  if (typedStart != null && breakStart != null && typedStart < breakStart && wholeSecond(typedStart) === wholeSecond(breakStart)) {
    startIso = source.started_at;
  }
  return [{ sourceBreakId: source.source_break_id, startIso, endIso, reliefBasis: draft.reliefBasis }];
}

/** Paid break seconds before replaced breaks come out, as the server stores it (paid_break_base_seconds). */
function paidBreakBase(shift: TimekeepingShiftReviewItem, durationOf: (id: string) => number): number {
  const latest = [...shift.corrections].sort((a, b) => a.revision_number - b.revision_number).at(-1);
  if (!latest) return shift.original.paid_break_seconds;
  const stored = latest.metadata?.paid_break_base_seconds;
  if (typeof stored === 'number') return stored;
  const priorReplaced = new Set((latest.unpaid_meal_intervals ?? []).map((row) => String(row.source_break_id)));
  return latest.corrected_paid_break_seconds + [...priorReplaced].reduce((sum, id) => sum + durationOf(id), 0);
}

export function previewLongBreakCorrection({
  shift,
  drafts,
  clockInIso,
  clockOutIso,
  paidOverrideSeconds,
  unpaidOverrideSeconds,
}: {
  shift: TimekeepingShiftReviewItem;
  drafts: RealBreakDrafts;
  /** Exact corrected clock times: the recorded ISO string when the reviewer hasn't edited the field. */
  clockInIso: string;
  clockOutIso: string;
  /** The reviewer's own totals; ignored while real breaks set both totals. */
  paidOverrideSeconds: number | null;
  unpaidOverrideSeconds: number | null;
}): LongBreakPreview {
  const sources = shift.long_break_corrections ?? [];
  const savedIntervals = shift.effective.unpaid_meal_intervals ?? [];
  const priorReplaced = new Set(savedIntervals.map((row) => String(row.source_break_id)));
  const inMicros = microsFromIso(clockInIso);
  const outMicros = microsFromIso(clockOutIso);
  const problems: Record<string, string | null> = {};
  const accepted: (CandidateRow & { startMicros: number; endMicros: number; seconds: number })[] = [];

  for (const source of sources) {
    const draft = drafts[source.source_break_id];
    problems[source.source_break_id] = null;
    if (!draft?.enabled) continue;

    const recorded = shift.breaks.find((brk) => brk.id === source.source_break_id);
    const minimum = recorded?.minimum_unpaid_meal_seconds ?? QUALIFYING_MEAL_SECONDS;
    const breakStart = microsFromIso(source.started_at);
    const breakEnd = microsFromIso(source.ended_at);
    for (const row of candidateRows(shift, source, draft)) {
      const startMicros = row.startIso ? microsFromIso(row.startIso) : null;
      const endMicros = row.endIso ? microsFromIso(row.endIso) : null;
      let problem: string | null = null;
      if (startMicros == null || endMicros == null) {
        problem = 'Enter when the real break started and ended.';
      } else if (endMicros <= startMicros) {
        problem = 'The real break must end after it starts.';
      } else if (breakStart == null || breakEnd == null || startMicros < breakStart || endMicros > breakEnd) {
        problem = 'Keep the real break inside the recorded break.';
      } else if (inMicros == null || outMicros == null || startMicros < inMicros || endMicros > outMicros) {
        problem = 'Keep the real break inside the corrected shift.';
      } else if (Math.floor((endMicros - startMicros) / 1_000_000) < minimum) {
        problem = `A meal under ${minimum / 60} minutes stays paid, so it can’t be taken off.`;
      } else if (row.reliefBasis === 'worker_answer_at_kiosk' && !source.worker_said_relieved) {
        problem = 'The worker didn’t say they did no work. Confirm it with them.';
      } else if (accepted.some((other) => startMicros < other.endMicros && other.startMicros < endMicros)) {
        problem = 'Real breaks can’t overlap.';
      }
      if (problem != null) {
        problems[source.source_break_id] = problem;
        break;
      }
      accepted.push({
        ...row, startMicros: startMicros!, endMicros: endMicros!, seconds: Math.floor((endMicros! - startMicros!) / 1_000_000),
      });
    }
  }

  const enabledIds = sources.filter((source) => drafts[source.source_break_id]?.enabled).map((source) => source.source_break_id);
  const touched = sources.some((source) => drafts[source.source_break_id]?.touched);
  const usingRealBreaks = enabledIds.length > 0;
  const carryForward = !touched && savedIntervals.length > 0;
  // Only a break the form shows can be switched off, so only then does saving send [].
  const clearing = touched && !usingRealBreaks && sources.some((source) => priorReplaced.has(source.source_break_id));
  const valid = Object.values(problems).every((problem) => problem == null);
  const elapsed = inMicros != null && outMicros != null && outMicros > inMicros ? Math.round((outMicros - inMicros) / 1_000_000) : 0;
  const durationOf = (id: string) => shift.breaks.find((brk) => brk.id === id)?.duration_seconds ?? 0;

  let paidSeconds: number;
  let unpaidSeconds: number;
  if (usingRealBreaks) {
    const recordedMeals = shift.breaks.filter((brk) => {
      if (brk.status !== 'completed' || !brk.qualifying_unpaid_meal || !brk.ended_at) return false;
      const start = microsFromIso(brk.started_at);
      const end = microsFromIso(brk.ended_at);
      return start != null && end != null && inMicros != null && outMicros != null && start >= inMicros && end <= outMicros;
    });
    unpaidSeconds = recordedMeals.reduce((sum, brk) => sum + (brk.duration_seconds ?? 0), 0)
      + accepted.reduce((sum, row) => sum + row.seconds, 0);
    const replacedSeconds = enabledIds.reduce((sum, id) => sum + durationOf(id), 0);
    paidSeconds = Math.max(paidBreakBase(shift, durationOf) - replacedSeconds, 0);
  } else if (clearing) {
    paidSeconds = paidOverrideSeconds ?? shift.original.paid_break_seconds;
    unpaidSeconds = unpaidOverrideSeconds ?? shift.original.unpaid_break_seconds;
  } else {
    paidSeconds = paidOverrideSeconds ?? shift.effective.paid_break_seconds;
    unpaidSeconds = unpaidOverrideSeconds ?? shift.effective.unpaid_break_seconds;
  }

  return {
    usingRealBreaks,
    carryForward,
    clearing,
    problems,
    valid,
    paidSeconds,
    unpaidSeconds,
    workedSeconds: Math.max(elapsed - unpaidSeconds, 0),
    intervals: accepted.map((row) => ({
      started_at: row.startIso,
      ended_at: row.endIso,
      source_break_id: Number(row.sourceBreakId),
      relief_basis: row.reliefBasis,
    })),
  };
}

/** "4 h 35 min", "45 min", "0 min": durations in words, never decimals. */
export function formatDurationWords(seconds: number): string {
  if (seconds > 0 && seconds < 60) return '< 1 min';
  const totalMinutes = Math.floor(Math.max(seconds, 0) / 60);
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (hours === 0) return `${minutes} min`;
  return minutes === 0 ? `${hours} h` : `${hours} h ${minutes} min`;
}
