import { describe, expect, it } from 'vitest';
import type { KioskShiftSummary, KioskWorker } from '../kiosk-api';
import type { WorkerState } from './state';
import { activeShiftPaidSeconds, endedUnpaidBreakSeconds, shortShiftLength, sinceLine, tilesPerPage, workerHoursTotals } from './view';

describe('tilesPerPage (4.7)', () => {
  const base = { phone: false, shortPhone: false, leaving: false, notice: false };

  it('keeps 6 on tablets and 3 / 2 on phones upright', () => {
    expect(tilesPerPage(base)).toBe(6);
    expect(tilesPerPage({ ...base, phone: true })).toBe(3);
    expect(tilesPerPage({ ...base, phone: true, shortPhone: true })).toBe(2);
  });

  it('shows two rows of two on a phone turned sideways, one row under Safari\'s address bar', () => {
    expect(tilesPerPage({ ...base, compact: true })).toBe(4);
    expect(tilesPerPage({ ...base, compact: 'short' })).toBe(2);
  });

  it('gives a row to "I\'m going home now" sideways, never less than one full row', () => {
    expect(tilesPerPage({ ...base, compact: true, leaving: true })).toBe(2);
    // Two columns sideways: one row of two, never a lone tile beside an empty slot.
    expect(tilesPerPage({ ...base, compact: 'short', leaving: true })).toBe(2);
    expect(tilesPerPage({ ...base, leaving: true })).toBe(4);
    expect(tilesPerPage({ ...base, phone: true, shortPhone: true, leaving: true, notice: true })).toBe(1);
    // The notice sits in the other column sideways, so it takes no tiles.
    expect(tilesPerPage({ ...base, compact: true, notice: true })).toBe(4);
  });
});

// Dec 19 QA (P2): after an unpaid meal, Today / This week and the running time must match
// clock-out's "Paid time this shift", not the time since clock-in.
describe('workerHoursTotals and sinceLine leave out unpaid meals (Dec 19 QA)', () => {
  const shift = (extra: Partial<KioskShiftSummary> = {}): KioskShiftSummary => ({
    id: '301',
    status: 'working',
    timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-07T07:00:00+10:00',
    clocked_out_at: null,
    clock_in_work_date: '2026-12-07',
    clock_out_work_date: null,
    workweek_started_on: '2026-12-06',
    crosses_midnight: false,
    worked_seconds: null,
    ...extra,
  });
  const worker = (extra: Partial<KioskWorker>): KioskWorker => ({
    display_name: 'Employee 06',
    status: 'working',
    active_shift: shift(),
    allowed_work_categories: [],
    assignment_version: 1,
    hours_summary: {
      today_date: '2026-12-07',
      week_start_date: '2026-12-06',
      today_completed_seconds: 0,
      week_completed_seconds: 3_600,
    },
    ...extra,
  });
  // 07:00 clock-in, 08:00–08:31 meal, now 08:31: 1 h 31 min on the clock, 1 h 0 min paid.
  const now = Date.parse('2026-12-07T08:31:00+10:00');

  it('(a) counts all elapsed time with no breaks, and an older server without the field reads as 0', () => {
    const w = worker({});
    expect(endedUnpaidBreakSeconds(w)).toBe(0);
    expect(workerHoursTotals(w, now)).toEqual({ today: '1 h 31 min', week: '2 h 31 min' });
    expect(sinceLine(w.active_shift?.clocked_in_at, now, 'Pacific/Guam', endedUnpaidBreakSeconds(w))).toContain('1:31:00');
  });

  it('(b) leaves out a meal in progress, and a meal already ended before it', () => {
    const during = worker({
      status: 'on_break',
      active_shift: shift({ status: 'on_break' }),
      active_break: { id: '91', break_type: 'unpaid_meal', started_at: '2026-12-07T08:00:00+10:00' },
    });
    expect(workerHoursTotals(during, now)).toEqual({ today: '1 h 0 min', week: '2 h 0 min' });

    const secondMeal = worker({
      status: 'on_break',
      active_shift: shift({ status: 'on_break', ended_unpaid_break_seconds: 1_800 }),
      active_break: { id: '92', break_type: 'unpaid_meal', started_at: '2026-12-07T08:21:00+10:00' },
    });
    // 91 min on the clock − 30 min ended meal − 10 min meal so far.
    expect(workerHoursTotals(secondMeal, now)).toEqual({ today: '51 min', week: '1 h 51 min' });
  });

  it('(c) leaves out an ended 31-minute unpaid meal, matching clock-out paid time 1 h 0 min', () => {
    const after = worker({ active_shift: shift({ ended_unpaid_break_seconds: 31 * 60 }) });
    expect(workerHoursTotals(after, now)).toEqual({ today: '1 h 0 min', week: '2 h 0 min' });
    const since = sinceLine(after.active_shift?.clocked_in_at, now, 'Pacific/Guam', endedUnpaidBreakSeconds(after));
    expect(since).toContain('1:00:00');
    expect(since).not.toContain('1:31');
  });

  it('(d) keeps a paid rest break or a short paid meal in Today and This week', () => {
    // The server sends 0 for breaks that stay paid (rest, under the minimum, not relieved).
    const paid = worker({ active_shift: shift({ ended_unpaid_break_seconds: 0 }) });
    expect(workerHoursTotals(paid, now)).toEqual({ today: '1 h 31 min', week: '2 h 31 min' });
    // A paid rest break in progress still counts.
    const resting = worker({
      status: 'on_break',
      active_shift: shift({ status: 'on_break' }),
      active_break: { id: '93', break_type: 'paid_rest', started_at: '2026-12-07T08:21:00+10:00' },
    });
    expect(workerHoursTotals(resting, now)).toEqual({ today: '1 h 31 min', week: '2 h 31 min' });
  });

  it.each([
    ['36 min with a 31 min 40 sec meal', 36 * 60, 1_900, '4 min', '0:04:20'],
    ['70 min with a 35 min meal', 70 * 60, 35 * 60, '35 min', '0:35:00'],
    ['95 min with a 30 min meal', 95 * 60, 30 * 60, '1 h 5 min', '1:05:00'],
    ['more meal than shift never goes below zero', 60, 120, '0 min', '0:00:00'],
  ])('the short-shift length, Today and the running time agree: %s', (_name, elapsed, meal, length, live) => {
    const clockedInAt = new Date(now - elapsed * 1000).toISOString();
    const w = worker({ active_shift: shift({ clocked_in_at: clockedInAt, ended_unpaid_break_seconds: meal }) });
    const state = { session: { data: { worker: w } } } as unknown as WorkerState;
    expect(activeShiftPaidSeconds(w, now)).toBe(Math.max(0, elapsed - meal));
    expect(shortShiftLength(state, now)).toBe(length);
    expect(workerHoursTotals(w, now)?.today).toBe(length);
    expect(sinceLine(clockedInAt, now, 'Pacific/Guam', endedUnpaidBreakSeconds(w))).toContain(live);
  });

  it('reads 0 paid seconds with no server time, no shift, or clocked out', () => {
    expect(activeShiftPaidSeconds(worker({}), null)).toBe(0);
    expect(activeShiftPaidSeconds(worker({ active_shift: null }), now)).toBe(0);
    expect(activeShiftPaidSeconds(worker({ status: 'clocked_out' }), now)).toBe(0);
  });

  it('ignores the field once the worker is clocked out', () => {
    const out = worker({ status: 'clocked_out', active_shift: null });
    expect(endedUnpaidBreakSeconds(out)).toBe(0);
    expect(workerHoursTotals(out, now)).toEqual({ today: '0 min', week: '1 h 0 min' });
    const finished = { ...out, hours_summary: { ...out.hours_summary!, today_completed_seconds: 28_799, week_completed_seconds: 28_799 } };
    expect(workerHoursTotals(finished, now)).toEqual({ today: '8 h 0 min', week: '8 h 0 min' });
  });
});
