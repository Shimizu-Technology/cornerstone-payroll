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
  const stopFloor = isoMs(worker.stop_earlier?.earliest_stop_at) ?? isoMs(worker.active_break?.started_at) ?? isoMs(shift.clocked_in_at);
  if (stopFloor === null) return null;
  const onBreak = worker.status === 'on_break' && Boolean(worker.active_break);
  const breakFloor = onBreak
    ? isoMs(worker.stop_earlier?.earliest_break_end_at) ?? isoMs(worker.active_break?.started_at)
    : null;
  return {
    stopMin: ceilMinute(stopFloor),
    breakMin: breakFloor === null ? null : ceilMinute(breakFloor),
    max: floorMinute(serverNow),
  };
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
 * reached the minimum. The server asks again (meal_relief_required) if this ever disagrees.
 */
export function needsMealQuestion(worker: KioskWorker, breakEnd: number | null): boolean {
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
