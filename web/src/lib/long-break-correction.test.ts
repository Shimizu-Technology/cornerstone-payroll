import { describe, expect, it } from 'vitest';
import {
  formatDurationWords,
  guamLocalInputFromIso,
  initialRealBreakDrafts,
  isoFromGuamLocalInput,
  previewLongBreakCorrection,
  type RealBreakDraft,
} from '@/lib/long-break-correction';
import type { TimekeepingShiftReviewItem } from '@/services/timekeeping-reviews';

// Spec 8.13 worked example: Mon 9:30 PM to Tue 6:00 AM, a 15-minute rest and a meal recorded
// 11:30 PM to 4:05 AM that the long-break rule saved as paid.
function overnightShift(overrides: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem {
  const totals = {
    clocked_in_at: '2026-12-07T21:30:00+10:00',
    clocked_out_at: '2026-12-08T06:00:00+10:00',
    clock_in_work_date: '2026-12-07',
    clock_out_work_date: '2026-12-08',
    workweek_started_on: '2026-12-06',
    timezone: 'Pacific/Guam',
    worked_seconds: 30600,
    paid_break_seconds: 17400,
    unpaid_break_seconds: 0,
  };
  return {
    original: totals,
    effective: { ...totals, corrected: false, unpaid_meal_intervals: [] },
    breaks: [
      {
        id: '1', break_type: 'paid_rest', status: 'completed', paid: true, qualifying_unpaid_meal: false,
        started_at: '2026-12-07T22:30:00+10:00', ended_at: '2026-12-07T22:45:00+10:00', duration_seconds: 900, notes: null,
      },
      {
        id: '2', break_type: 'unpaid_meal', status: 'completed', paid: true, qualifying_unpaid_meal: false,
        started_at: '2026-12-07T23:30:00+10:00', ended_at: '2026-12-08T04:05:00+10:00', duration_seconds: 16500, notes: null,
      },
    ],
    long_break_corrections: [
      {
        source_break_id: '2', exception_ids: ['9'], break_type: 'unpaid_meal',
        started_at: '2026-12-07T23:30:00+10:00', ended_at: '2026-12-08T04:05:00+10:00',
        duration_seconds: 16500, worker_said_relieved: false,
      },
    ],
    ...overrides,
  } as TimekeepingShiftReviewItem;
}

const clock = { clockIn: '2026-12-07T21:30:00', clockOut: '2026-12-08T06:00:00', paidOverrideSeconds: null, unpaidOverrideSeconds: null };

describe('long-break correction preview', () => {
  it('converts between UTC and Guam datetime-local values, keeping milliseconds', () => {
    expect(guamLocalInputFromIso('2026-12-07T13:30:00Z')).toBe('2026-12-07T23:30:00');
    expect(guamLocalInputFromIso('2026-12-07T13:30:00.250000Z')).toBe('2026-12-07T23:30:00.250');
    expect(guamLocalInputFromIso('2026-12-08T04:05:00+10:00')).toBe('2026-12-08T04:05:00');
    expect(isoFromGuamLocalInput('2026-12-07T23:30')).toBe('2026-12-07T23:30:00+10:00');
    expect(isoFromGuamLocalInput('2026-12-07T23:30:00.250')).toBe('2026-12-07T23:30:00.250+10:00');
  });

  it('prefills each long break off, with the recorded times', () => {
    expect(initialRealBreakDrafts(overnightShift())).toEqual({
      2: { enabled: false, start: '2026-12-07T23:30:00', end: '2026-12-08T04:05:00', reliefBasis: 'confirmed_with_worker' },
    });
  });

  it('gives the worked example totals: the replaced break leaves the paid total', () => {
    const drafts = { 2: { enabled: true, start: '2026-12-07T23:30:00', end: '2026-12-08T00:15:00', reliefBasis: 'confirmed_with_worker' as const } };
    const preview = previewLongBreakCorrection({ shift: overnightShift(), drafts, ...clock });
    expect(preview).toMatchObject({ usingRealBreaks: true, clearing: false, valid: true, paidSeconds: 900, unpaidSeconds: 2700, workedSeconds: 27900 });
    expect(preview.intervals).toEqual([{
      started_at: '2026-12-07T23:30:00+10:00', ended_at: '2026-12-08T00:15:00+10:00', source_break_id: 2, relief_basis: 'confirmed_with_worker',
    }]);
  });

  it('flags what the server refuses, including 29:59 and an unrecorded kiosk answer', () => {
    const base: RealBreakDraft = { enabled: true, start: '2026-12-07T23:30:00', end: '2026-12-08T00:15:00', reliefBasis: 'confirmed_with_worker' };
    const problem = (draft: Partial<RealBreakDraft>, clockOverrides = {}) =>
      previewLongBreakCorrection({ shift: overnightShift(), drafts: { 2: { ...base, ...draft } }, ...clock, ...clockOverrides }).problems['2'];
    expect(problem({ end: '2026-12-07T23:59:59' })).toMatch(/under 30 minutes/);
    expect(problem({ start: '2026-12-07T23:00:00' })).toMatch(/inside the recorded break/);
    expect(problem({}, { clockOut: '2026-12-08T00:10:00' })).toMatch(/inside the corrected shift/);
    expect(problem({ reliefBasis: 'worker_answer_at_kiosk' })).toMatch(/didn’t say they did no work/);
    expect(problem({ end: '' })).toMatch(/started and ended/);
    expect(problem({})).toBeNull();
  });

  it('keeps the paid total on a carried-forward revision and falls back to recorded totals when cleared', () => {
    const corrected = overnightShift({
      effective: {
        ...overnightShift().effective,
        corrected: true,
        paid_break_seconds: 900,
        unpaid_break_seconds: 2700,
        unpaid_meal_intervals: [{
          started_at: '2026-12-07T13:30:00Z', ended_at: '2026-12-07T14:15:00Z', duration_seconds: 2700,
          source_break_id: 2, relief_basis: 'confirmed_with_worker',
        }],
      },
    });
    const drafts = initialRealBreakDrafts(corrected);
    expect(drafts['2']).toMatchObject({ enabled: true, start: '2026-12-07T23:30:00', end: '2026-12-08T00:15:00' });
    expect(previewLongBreakCorrection({ shift: corrected, drafts, ...clock })).toMatchObject({ paidSeconds: 900, unpaidSeconds: 2700 });

    const cleared = previewLongBreakCorrection({ shift: corrected, drafts: { 2: { ...drafts['2'], enabled: false } }, ...clock });
    expect(cleared).toMatchObject({ usingRealBreaks: false, clearing: true, paidSeconds: 17400, unpaidSeconds: 0, intervals: [] });
  });

  it('writes durations in words', () => {
    expect(formatDurationWords(16500)).toBe('4 h 35 min');
    expect(formatDurationWords(2700)).toBe('45 min');
    expect(formatDurationWords(3600)).toBe('1 h');
  });
});
