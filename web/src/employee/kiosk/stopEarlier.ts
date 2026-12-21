// "I stopped earlier" (AP-2b): the time picker's arithmetic. Pure, so it is
// tested without React. Every time is whole minutes in server ms; the bounds
// come from the server (stop_earlier) and the server clock, never the tablet's.

import type { KioskWorker } from '../kiosk-api';

export const MINUTE_MS = 60_000;

export function ceilMinute(ms: number): number {
  return Math.ceil(ms / MINUTE_MS) * MINUTE_MS;
}

export function floorMinute(ms: number): number {
  return Math.floor(ms / MINUTE_MS) * MINUTE_MS;
}

function isoMs(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : null;
}

/**
 * A lower bound as whole minutes, rounded up. Date.parse keeps milliseconds only, so
 * 08:00:00.000001 would read as 08:00 and offer a minute the server refuses: any fraction
 * past the milliseconds counts as a moment later, which rounds up to 08:01.
 */
export function ceilIsoMinute(iso: string | null | undefined): number | null {
  const ms = isoMs(iso);
  if (ms === null || !iso) return null;
  const beyondMs = /\.\d{3}(\d+)/.exec(iso)?.[1] ?? '';
  return ceilMinute(/[1-9]/.test(beyondMs) ? ms + 1 : ms);
}

export interface StopEarlierBounds {
  /** The earliest whole minute the stop takes: clock-in, the last job change, the last break end or the open break start. */
  stopMin: number;
  /** The earliest whole minute the open break's end takes, when on a break. */
  breakMin: number | null;
  /** Now, to the minute. Nothing later is offered. */
  max: number;
}

/** Null when there's no open shift or no server time yet. */
export function stopEarlierBounds(worker: KioskWorker, serverNow: number | null): StopEarlierBounds | null {
  const shift = worker.active_shift;
  if (!shift || worker.status === 'clocked_out' || serverNow === null) return null;
  const stopMin = ceilIsoMinute(worker.stop_earlier?.earliest_stop_at)
    ?? ceilIsoMinute(worker.active_break?.started_at) ?? ceilIsoMinute(shift.clocked_in_at);
  if (stopMin === null) return null;
  const onBreak = worker.status === 'on_break' && Boolean(worker.active_break);
  const breakMin = onBreak
    ? ceilIsoMinute(worker.stop_earlier?.earliest_break_end_at) ?? ceilIsoMinute(worker.active_break?.started_at)
    : null;
  return {
    stopMin,
    breakMin,
    max: floorMinute(serverNow),
  };
}

/** Whether at least one minute before now could be picked: right after a clock-in or a job change none can. */
export function canStopEarlier(worker: KioskWorker, serverNow: number | null): boolean {
  const bounds = stopEarlierBounds(worker, serverNow);
  return bounds !== null && (bounds.breakMin ?? bounds.stopMin) < bounds.max;
}

/** One tap: moves by the step, stopping at the bound rather than refusing. */
export function stepTime(value: number, deltaMinutes: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value + deltaMinutes * MINUTE_MS));
}

export function clampTime(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value));
}

/**
 * The lunch question, as a live break end asks it (4.9): an unpaid meal whose stated length
 * reached the minimum, only where the company asks it (W-B1 meal_relief_question, off by
 * default; then the answer is left out and the company's policy applies). The server asks
 * again (meal_relief_required) if this ever disagrees.
 */
export function needsMealQuestion(worker: KioskWorker, breakEnd: number | null): boolean {
  if (worker.meal_relief_question !== true) return false;
  const brk = worker.active_break;
  if (!brk || brk.break_type !== 'unpaid_meal' || breakEnd === null) return false;
  const start = isoMs(brk.started_at);
  if (start === null) return false;
  const minimum = brk.minimum_unpaid_meal_seconds ?? (worker.minimum_unpaid_meal_minutes ?? 30) * 60;
  return (breakEnd - start) / 1000 >= minimum;
}

/** The first break end shown: the break's usual length after it started, inside the bounds. */
export function initialBreakEnd(worker: KioskWorker, bounds: StopEarlierBounds): number | null {
  if (bounds.breakMin === null) return null;
  const brk = worker.active_break;
  const usualMinutes = brk?.break_type === 'paid_rest' ? worker.rest_break_minutes ?? 15 : worker.minimum_unpaid_meal_minutes ?? 30;
  return clampTime(bounds.breakMin + usualMinutes * MINUTE_MS, bounds.breakMin, bounds.max);
}

/** The ISO time sent for a picked minute. */
export function toIso(ms: number): string {
  return new Date(ms).toISOString();
}
