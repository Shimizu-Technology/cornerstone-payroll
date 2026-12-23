// Pure helpers the worker screens share: what each screen says, computed from the
// session, the pending action and the server's clock (never the tablet's). Kept out of
// the .tsx files so those export only components.

import { useEffect, useRef, useState, type RefObject } from 'react';
import type { KioskBreakLengths, KioskBreakOption, KioskBreakSummary, KioskBreakType, KioskWorker } from '../kiosk-api';
import { durationLive, durationShort, durationWords, formatClock, formatWeekday, secondsWords, siteDateKey, t } from './i18n';
import { canStopEarlier } from './stopEarlier';
import { PAGE_TILES, type ActionResult, type PendingAction, type Session, type WorkerState } from './state';

function isoMs(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : null;
}

/**
 * Whether this screen offers "I stopped earlier". Answered once as the screen opens for this shift
 * and job, not on every tick, so the button never appears under a finger and moves the rest (UI-07).
 */
export function useStopEarlierOffered(worker: KioskWorker, serverNow: number | null): boolean {
  const key = [worker.status, worker.active_shift?.id, worker.active_break?.id, worker.stop_earlier?.earliest_stop_at, worker.stop_earlier?.earliest_break_end_at, serverNow === null].join('|');
  const [answer, setAnswer] = useState(() => ({ key, offered: canStopEarlier(worker, serverNow) }));
  if (answer.key === key) return answer.offered;
  const next = { key, offered: canStopEarlier(worker, serverNow) };
  setAnswer(next);
  return next.offered;
}

/**
 * Tiles per page (4.7): 6 / 3 / 2, and on a phone turned sideways 4 (two rows of two) or, under
 * Safari's address bar, 2; one row fewer with "I'm going home now", and on phones one fewer with a notice.
 * Always whole rows of the tile grid (one column on phones, two elsewhere), and at least one row.
 */
export function tilesPerPage(params: {
  phone: boolean;
  shortPhone: boolean;
  compact?: 'short' | boolean;
  leaving: boolean;
  notice: boolean;
}): number {
  const sideways = params.compact === 'short' ? PAGE_TILES.shortPhone : PAGE_TILES.compact;
  let size: number = params.phone
    ? (params.shortPhone ? PAGE_TILES.shortPhone : PAGE_TILES.phone)
    : params.compact ? sideways : PAGE_TILES.tablet;
  const columns = params.phone ? 1 : 2;
  if (params.leaving) size -= columns;
  if (params.notice && params.phone) size -= 1;
  return Math.max(columns, Math.floor(size / columns) * columns);
}

/**
 * "since 7:02 AM · 3:12:04", or "since Monday 10:00 PM · 4:00:00" when it started on an
 * earlier day (4.5). Seconds tick live while the worker screen is open. `excludeSeconds` takes out
 * unpaid meals already ended on the shift, so the running time is paid time, like Today.
 */
export function sinceLine(startIso: string | null | undefined, serverNow: number | null, timeZone: string, excludeSeconds = 0): string {
  const start = isoMs(startIso);
  if (start === null || serverNow === null) return '';
  const time = formatClock(start, timeZone);
  const dur = durationLive(Math.max(0, (serverNow - start) / 1000 - Math.max(0, excludeSeconds)));
  if (siteDateKey(start, timeZone) !== siteDateKey(serverNow, timeZone)) {
    return t('status.sinceDay', { day: formatWeekday(start, timeZone), time, dur });
  }
  return t('status.since', { time, dur });
}

/** Unpaid meals already ended on the open shift, by clock-out's rule (0 from an older server). */
export function endedUnpaidBreakSeconds(worker: KioskWorker): number {
  const value = worker.status !== 'clocked_out' ? worker.active_shift?.ended_unpaid_break_seconds : 0;
  return typeof value === 'number' && Number.isFinite(value) ? Math.max(0, value) : 0;
}

/**
 * Paid seconds so far on the open shift, by the server's clock: time since clock-in, less unpaid
 * meals already ended (the server's ended_unpaid_break_seconds, the same rule clock-out uses) and
 * an unpaid meal in progress. Paid rest breaks and meals that stay paid count. Every length the
 * kiosk shows for the open shift comes from here, so no two screens disagree.
 */
export function activeShiftPaidSeconds(worker: KioskWorker, serverNow: number | null): number {
  const start = worker.status !== 'clocked_out' ? isoMs(worker.active_shift?.clocked_in_at) : null;
  if (start === null || serverNow === null) return 0;
  const onUnpaidMeal = worker.status === 'on_break' && worker.active_break?.break_type === 'unpaid_meal';
  const mealStart = onUnpaidMeal ? isoMs(worker.active_break?.started_at) : null;
  const mealSec = mealStart !== null ? Math.max(0, (serverNow - mealStart) / 1000) : 0;
  return Math.max(0, (serverNow - start) / 1000 - mealSec - endedUnpaidBreakSeconds(worker));
}

/**
 * Today and this-week totals from the server's completed hours_summary plus any active shift's
 * live paid seconds (computed from the server clock offset, never the tablet's wall clock).
 */
export function workerHoursTotals(worker: KioskWorker, serverNow: number | null): { today: string; week: string } | null {
  const summary = worker.hours_summary;
  if (!summary) return null;
  const activeShift = worker.status !== 'clocked_out' ? worker.active_shift : null;
  const activeSec = activeShiftPaidSeconds(worker, serverNow);
  const activeCountsToday = !activeShift?.clock_in_work_date || activeShift.clock_in_work_date === summary.today_date;
  const activeCountsWeek = !activeShift?.workweek_started_on || activeShift.workweek_started_on === summary.week_start_date;
  return {
    today: durationShort(Math.max(0, summary.today_completed_seconds) + (activeCountsToday ? activeSec : 0)),
    week: durationShort(Math.max(0, summary.week_completed_seconds) + (activeCountsWeek ? activeSec : 0)),
  };
}

/** The check's fact, by the server's clock: "You clocked in on Sunday at 7:02 AM. That was 26 hours 3 minutes ago." */
export function checkFact(state: WorkerState, serverNow: number | null, timeZone: string): string {
  const worker = state.session.data.worker;
  const isBreak = state.view === 'breakCheck';
  const start = isoMs(isBreak ? worker.active_break?.started_at : worker.active_shift?.clocked_in_at);
  if (start === null || serverNow === null) return '';
  const time = formatClock(start, timeZone);
  const ago = durationWords((serverNow - start) / 1000);
  if (isBreak) {
    const type = worker.active_break?.break_type ?? 'unpaid_meal';
    return t('check.breakFact', { type: t(`typeLower.${type}`), time, ago });
  }
  if (siteDateKey(start, timeZone) !== siteDateKey(serverNow, timeZone)) {
    return t('check.shiftFactDay', { day: formatWeekday(start, timeZone), time, ago });
  }
  return t('check.shiftFact', { time, ago });
}

/** "This shift is only 12 min." (4.21), in paid time like the screen before it. */
export function shortShiftLength(state: WorkerState, serverNow: number | null): string {
  return durationShort(activeShiftPaidSeconds(state.session.data.worker, serverNow));
}

/** The meal question's eyebrow length, "34 min" or "1 h 15 min" past an hour, never "75 minutes" (4.9). */
export function mealLength(state: WorkerState, serverNow: number | null): string {
  const start = isoMs(state.session.data.worker.active_break?.started_at);
  if (start === null || serverNow === null) return durationShort(0);
  return durationShort((serverNow - start) / 1000);
}

/** The break tiles in the spec's order, rest then meal, whatever order the server sends (4.8). */
export const BREAK_TILE_ORDER = ['paid_rest', 'unpaid_meal', 'on_duty_meal'] as const satisfies readonly KioskBreakType[];
export function breakTiles(types: readonly KioskBreakType[]): (typeof BREAK_TILE_ORDER)[number][] {
  return BREAK_TILE_ORDER.filter((type) => types.includes(type));
}

export function breakPayLabel(type: KioskBreakType, lengths: KioskBreakLengths): string {
  if (type === 'paid_rest') return t('actions.restBreakSub', { minutes: lengths.rest_break_minutes ?? 15 });
  if (type === 'on_duty_meal') return t('actions.onDutySub');
  return t('actions.mealBreakSub', { minutes: lengths.minimum_unpaid_meal_minutes ?? 30 });
}

const BUILT_IN_NAME: Record<KioskBreakType, string> = { unpaid_meal: 'Lunch', paid_rest: 'Short break', on_duty_meal: 'On-duty meal' };

/** The built-in options for a list of kinds, in tile order, for a server that sends no break_options. */
export function builtInBreakOptions(types: readonly KioskBreakType[], lengths: KioskBreakLengths): KioskBreakOption[] {
  return breakTiles(types).map((kind) => ({
    id: `built_in:${kind}`,
    company_break_type_id: null,
    built_in_key: kind,
    name: BUILT_IN_NAME[kind],
    kind,
    paid: kind !== 'unpaid_meal',
    expected_minutes: kind === 'paid_rest' ? (lengths.rest_break_minutes ?? 15) : (lengths.minimum_unpaid_meal_minutes ?? 30),
    minimum_unpaid_minutes: kind === 'unpaid_meal' ? (lengths.minimum_unpaid_meal_minutes ?? 30) : null,
  }));
}

/**
 * The breaks this worker can start (W-B1): the session's break_options, else the built-ins for
 * its break_types (an explicit empty list stays empty). Unknown kinds are dropped.
 */
export function breakOptionsFor(worker: KioskWorker, types: readonly KioskBreakType[]): KioskBreakOption[] {
  if (!Array.isArray(worker.break_options)) return builtInBreakOptions(types, worker);
  return worker.break_options.filter((option) => BREAK_TILE_ORDER.includes(option.kind) && typeof option.name === 'string');
}

/** A built-in keeps the kiosk's own words; a company type shows the name the company gave it. */
export function breakOptionTitle(option: KioskBreakOption): string {
  const builtIn = !option.company_break_type_id || (option.built_in_key && option.name === BUILT_IN_NAME[option.built_in_key]);
  if (!builtIn) return option.name;
  if (option.kind === 'paid_rest') return t('actions.startRestBreak');
  if (option.kind === 'on_duty_meal') return t('actions.onDutyMeal');
  return t('actions.startMealBreak');
}

/** The pay line under a break button: "Unpaid · 30+ min", "15 min · Paid", "Paid · Staying on duty". */
export function breakOptionSub(option: KioskBreakOption, worker: KioskBreakLengths & { meal_relief_question?: boolean }): string {
  if (option.kind === 'on_duty_meal') return t('actions.onDutySub');
  if (option.kind === 'unpaid_meal') {
    const minutes = option.minimum_unpaid_minutes ?? worker.minimum_unpaid_meal_minutes ?? 30;
    return worker.meal_relief_question === true ? t('actions.mealBreakSub', { minutes }) : t('actions.lunchSub', { minutes });
  }
  const minutes = option.expected_minutes ?? (option.company_break_type_id ? null : worker.rest_break_minutes ?? 15);
  return minutes ? t('actions.customPaidSub', { minutes }) : t('actions.customPaidNoLengthSub');
}

/** What a saved break is called: the company's label when the server sent one. */
export function breakName(brk: { break_type: KioskBreakType; break_type_label?: string | null }): string {
  const label = brk.break_type_label?.trim();
  return label && label !== BUILT_IN_NAME[brk.break_type] ? label : t(`type.${brk.break_type}`);
}

/** How many break tiles one page of "Which break" holds: band Q keeps its height on every page (4.7, 4.22). */
export function breakTilesPerPage(phone: boolean, compact: boolean): number {
  return phone || compact ? 3 : 4;
}

/** A lunch ended this soon after it started was most likely a mis-tap (W-B v3 mistake check). */
export const SHORT_LUNCH_SECONDS = 120;

/** "What will be saved" (4.10): it only repeats what the worker chose. */
export function pendingDetail(pending: PendingAction, session: Session, serverNow: number | null, siteName: string, timeZone: string): string {
  const worker = session.data.worker;
  const name = worker.display_name;
  const { body } = pending;
  const since = (iso: string | null | undefined) => {
    const start = isoMs(iso);
    return start !== null && serverNow !== null ? durationShort((serverNow - start) / 1000) : durationShort(0);
  };
  switch (pending.kind) {
    case 'clock_in':
      return [name, pending.detail?.categoryName, siteName].filter(Boolean).join(' · ');
    case 'leaving': {
      const lost = isoMs(pending.detail?.lostAt);
      return `${name} · ${t('cd.leavingDetail', { time: lost !== null ? formatClock(lost, timeZone) : '' })}`;
    }
    case 'clock_out':
      if (body.shiftCheck === 'forgot_clock_out') return name;
      return `${name} · ${t('cd.shiftSoFar', { dur: since(worker.active_shift?.clocked_in_at) })}`;
    case 'break_start': {
      const option = body.companyBreakTypeId
        ? breakOptionsFor(worker, []).find((item) => item.company_break_type_id === body.companyBreakTypeId)
        : undefined;
      if (option) return `${breakOptionTitle(option)} · ${breakOptionSub(option, worker)}`;
      const kind = body.breakType ?? 'paid_rest';
      return `${t(`type.${kind}`)} · ${breakOptionSub(builtInBreakOptions([kind], worker)[0], worker)}`;
    }
    default: {
      // After "No, I forgot …" the end time is the report time, so no length is stated (4.12).
      if (body.breakCheck === 'forgot_break_end' || body.shiftCheck === 'forgot_clock_out') {
        return pending.kind === 'break_end_clock_out' ? `${name} · ${t('actions.endBreakOutSub')}` : name;
      }
      const type = t(`type.${worker.active_break?.break_type ?? 'unpaid_meal'}`);
      const dur = since(worker.active_break?.started_at);
      const answer = body.fullyRelieved === undefined ? '' : ` · ${t(body.fullyRelieved ? 'cd.breakAnswer.true' : 'cd.breakAnswer.false')}`;
      if (pending.kind === 'break_end') return `${type}: ${dur}${answer}`;
      return `${t('cd.mealThenOut', { type, dur })}${answer}`;
    }
  }
}

/** The manager-review note after a check answer (4.10). */
export function pendingNote(pending: PendingAction, session: Session): string | null {
  const { body } = pending;
  if (body.shiftCheck === 'forgot_clock_out') return t('cd.forgotOut');
  if (body.breakCheck === 'forgot_break_end') {
    return t('cd.forgotBreak', { type: t(`type.${session.data.worker.active_break?.break_type ?? 'unpaid_meal'}`) });
  }
  if (body.breakCheck === 'still_on_break') return t('cd.longBreak');
  return null;
}

/** "Your clock-in time: 7:00 AM", by the server's clock at the end of the count. */
export function actionTime(pending: PendingAction, timeZone: string): string {
  return pending.atServerMs != null ? formatClock(pending.atServerMs, timeZone) : '';
}

/** Screen readers hear 20, 10 and 5 seconds only, from a hidden status line (10). */
export function milestoneSeconds(left: number): number {
  return left > 10 ? 20 : left > 5 ? 10 : 5;
}

export interface SuccessContent {
  title: string;
  /** The server's time from the response, never the tablet's. */
  time: string;
  sub: string | null;
  detail: string;
  tone: ActionTone;
  /** Replaces the usual Undo hint: a lunch ended within two minutes says it may be a mis-tap. */
  undoHint?: string;
}

function isoTime(iso: string | null | undefined, timeZone: string): string {
  if (!iso) return '';
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? formatClock(ms, timeZone) : '';
}

function breakPay(brk: KioskBreakSummary): string {
  if (brk.break_type === 'on_duty_meal') return t('pay.onDuty');
  if (brk.break_type === 'unpaid_meal') {
    if (brk.qualifying_unpaid_meal) return t('pay.unpaid');
    return brk.fully_relieved === false ? t('pay.workedPaid') : t('pay.underMinimum', { minutes: (brk.minimum_unpaid_meal_seconds ?? 1800) / 60 });
  }
  return t('pay.paid');
}

function breakLine(result: Extract<ActionResult, { action: 'break_end' | 'break_end_clock_out' }>, pending: PendingAction | null): string {
  const brk = result.break;
  const type = breakName(brk);
  const dur = durationShort(brk.duration_seconds ?? 0);
  if (pending?.body.breakCheck === 'forgot_break_end') return t('success.forgotBreak', { type });
  const long = pending?.body.breakCheck === 'still_on_break'
    || (result.review_exceptions ?? []).some((e) => e.exception_type === 'long_break_review');
  if (long) return t('success.longBreak', { type, dur });
  return t('success.breakEnded', { type, dur, pay: breakPay(brk) });
}

/** What was saved, from the server's response (4.12). After "No, I forgot …" no length or total is stated. */
export function successContent(
  result: ActionResult,
  pending: PendingAction | null,
  name: string,
  siteName: string,
  timeZone: string,
  options: { mealReliefQuestion?: boolean } = {},
): SuccessContent {
  const tone = actionTone(result.action);
  switch (result.action) {
    case 'clock_in':
      return {
        title: t('success.clock_in'),
        time: isoTime(result.punch.occurred_at, timeZone),
        sub: null,
        detail: [name, pending?.detail?.categoryName, siteName].filter(Boolean).join(' · '),
        tone,
      };
    case 'clock_out': {
      const forgot = pending?.body.shiftCheck === 'forgot_clock_out';
      return {
        title: t('success.clock_out'),
        time: isoTime(result.punch.occurred_at, timeZone),
        sub: forgot ? t('success.forgotOut') : null,
        detail: forgot ? name : `${name} · ${t('success.shift', { dur: durationShort(result.shift.worked_seconds ?? 0) })}`,
        tone,
      };
    }
    case 'break_start': {
      const type = result.break.break_type;
      const minutes = (result.break.minimum_unpaid_meal_seconds ?? 1800) / 60;
      return {
        title: t(type === 'unpaid_meal' ? 'success.lunch_start' : 'success.break_start'),
        time: isoTime(result.break.started_at, timeZone),
        sub: null,
        detail: t('success.breakStarted', { type: breakName(result.break), pay: type === 'unpaid_meal'
          ? t(options.mealReliefQuestion === true ? 'pay.mealStart' : 'pay.lunchStart', { minutes })
          : t('pay.paid') }),
        tone,
      };
    }
    case 'break_end': {
      const brk = result.break;
      const shortLunch = brk.break_type === 'unpaid_meal' && (brk.duration_seconds ?? Infinity) <= SHORT_LUNCH_SECONDS;
      return {
        title: t(brk.break_type === 'unpaid_meal' ? 'success.lunch_end' : 'success.break_end'),
        time: isoTime(brk.ended_at, timeZone),
        sub: t('success.backOn'),
        detail: breakLine(result, pending),
        tone,
        ...(shortLunch ? { undoHint: t('success.shortLunch', { dur: (brk.duration_seconds ?? 0) < 60 ? secondsWords(brk.duration_seconds ?? 0) : durationWords(brk.duration_seconds ?? 0) }) } : {}),
      };
    }
    case 'break_end_clock_out': {
      const forgotOut = pending?.body.shiftCheck === 'forgot_clock_out';
      return {
        title: t('success.break_end_clock_out'),
        time: isoTime(result.shift.clocked_out_at ?? result.break.ended_at, timeZone),
        sub: forgotOut
          ? t('success.forgotOut')
          : pending?.body.breakCheck === 'forgot_break_end'
            ? name
            : `${name} · ${t('success.shift', { dur: durationShort(result.shift.worked_seconds ?? 0) })}`,
        detail: forgotOut ? name : breakLine(result, pending),
        tone,
      };
    }
    case 'leaving':
      return {
        title: t('success.leaving'),
        time: isoTime(result.reported_at, timeZone),
        sub: t('success.leavingSub'),
        detail: t('success.leavingDetail'),
        tone,
      };
    default:
      return { title: '', time: '', sub: null, detail: '', tone };
  }
}

/** Focus moves to the screen's <h1> on every screen change (10). */
export function useHeadingFocus<T extends HTMLElement = HTMLHeadingElement>(focusSeq: number): RefObject<T | null> {
  const ref = useRef<T>(null);
  useEffect(() => {
    ref.current?.focus({ preventScroll: true });
  }, [focusSeq]);
  return ref;
}

export type ActionTone = 'in' | 'out' | 'brk';

/** Green starts or returns to work, navy stops it, amber pauses it (4.6, D9). Never the tenant's brand color. */
export function actionTone(kind: string): ActionTone {
  if (kind === 'clock_in' || kind === 'break_end') return 'in';
  if (kind === 'break_start') return 'brk';
  return 'out';
}

/** Seconds until the server takes a switch, or 0 when it takes one now (AP-2, first-minute wait). */
export function switchWaitSeconds(worker: KioskWorker, serverNowMs: number | null): number {
  const ws = worker.work_switch;
  if (!ws || serverNowMs === null) return 0;
  const started = Date.parse(ws.segment_started_at);
  if (!Number.isFinite(started)) return 0;
  const left = started + ws.min_segment_seconds * 1000 - serverNowMs;
  return left > 0 ? Math.ceil(left / 1000) : 0;
}
