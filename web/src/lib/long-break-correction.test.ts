import { describe, expect, it } from 'vitest';
import {
  formatDurationWords,
  guamLocalInputFromIso,
  initialRealBreakDrafts,
  isoFromGuamLocalInput,
  microsFromIso,
  previewLongBreakCorrection,
  type RealBreakDraft,
  realBreakDraftsChanged,
} from '@/lib/long-break-correction';
import type { TimekeepingShiftReviewItem } from '@/services/timekeeping-reviews';

const MEAL_START = '2026-12-07T23:30:00.412839+10:00';
const MEAL_END = '2026-12-08T04:05:00.118204+10:00';
const CLOCK_OUT = '2026-12-08T06:00:00.731455+10:00';

// Spec 8.13 worked example with recorded microseconds: Mon 9:30 PM to Tue 6:00 AM, a 15-minute rest
// and a meal recorded 11:30 PM to 4:05 AM that the long-break rule saved as paid.
function overnightShift(overrides: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem {
  const totals = {
    clocked_in_at: '2026-12-07T21:30:00.250000+10:00',
    clocked_out_at: CLOCK_OUT,
    clock_in_work_date: '2026-12-07',
    clock_out_work_date: '2026-12-08',
    workweek_started_on: '2026-12-06',
    timezone: 'Pacific/Guam',
    worked_seconds: 30600,
    paid_break_seconds: 17399,
    unpaid_break_seconds: 0,
  };
  return {
    original: totals,
    effective: { ...totals, corrected: false, unpaid_meal_intervals: [] },
    corrections: [],
    breaks: [
      {
        id: '1', break_type: 'paid_rest', status: 'completed', paid: true, qualifying_unpaid_meal: false,
        started_at: '2026-12-07T22:30:00+10:00', ended_at: '2026-12-07T22:45:00+10:00', duration_seconds: 900, notes: null,
      },
      {
        id: '2', break_type: 'unpaid_meal', status: 'completed', paid: true, qualifying_unpaid_meal: false,
        started_at: MEAL_START, ended_at: MEAL_END, duration_seconds: 16499, notes: null,
      },
    ],
    long_break_corrections: [
      {
        source_break_id: '2', exception_ids: ['9'], break_type: 'unpaid_meal',
        started_at: MEAL_START, ended_at: MEAL_END, duration_seconds: 16499, worker_said_relieved: false,
      },
    ],
    ...overrides,
  } as TimekeepingShiftReviewItem;
}

const recordedClock = { clockInIso: '2026-12-07T21:30:00.250000+10:00', clockOutIso: CLOCK_OUT, paidOverrideSeconds: null, unpaidOverrideSeconds: null };

function draft(change: Partial<RealBreakDraft> = {}): RealBreakDraft {
  return {
    enabled: true, start: '2026-12-07T23:30:00', end: '2026-12-08T04:05:00',
    startEdited: false, endEdited: false, reliefBasis: 'confirmed_with_worker', keepPaid: false, touched: true, ...change,
  };
}

describe('realBreakDraftsChanged', () => {
  it('counts a real difference, not a switch turned on and off again', () => {
    const shift = overnightShift();
    const initial = initialRealBreakDrafts(shift);
    const [id] = Object.keys(initial);
    const change = (over: Partial<RealBreakDraft>) => ({ ...initial, [id]: { ...initial[id], touched: true, ...over } });
    expect(realBreakDraftsChanged(shift, initial)).toBe(false);
    expect(realBreakDraftsChanged(shift, change({ enabled: false, end: '2026-12-08T00:15:00' }))).toBe(initial[id].enabled);
    expect(realBreakDraftsChanged(shift, change({}))).toBe(false);
    expect(realBreakDraftsChanged(shift, change({ enabled: !initial[id].enabled }))).toBe(true);
  });
});

describe('long-break correction preview', () => {
  it('keeps the exact saved times of a row put back to its original seconds while another row changes', () => {
    const base = overnightShift();
    const saved = {
      started_at: '2026-12-07T23:30:00.412839+10:00', ended_at: '2026-12-08T00:15:00.654321+10:00',
      duration_seconds: 2700, source_break_id: 2, relief_basis: 'confirmed_with_worker' as const,
    };
    const other = { started_at: '2026-12-08T04:30:00.100000+10:00', ended_at: '2026-12-08T05:30:00.200000+10:00', duration_seconds: 3600 };
    const shift = overnightShift({
      effective: { ...base.effective, corrected: true, unpaid_meal_intervals: [saved] },
      breaks: [...base.breaks, { ...base.breaks[1], id: '3', ...other }],
      long_break_corrections: [...base.long_break_corrections!, { ...base.long_break_corrections![0], source_break_id: '3', ...other }],
    });
    const initial = initialRealBreakDrafts(shift);
    const preview = previewLongBreakCorrection({
      ...recordedClock, shift,
      drafts: {
        // WebKit and jsdom may hand back the same second as "23:30" or with ".000".
        2: { ...initial['2'], touched: true, startEdited: true, start: '2026-12-07T23:30', endEdited: true, end: '2026-12-08T00:15:00.000' },
        3: { ...initial['3'], touched: true, enabled: true, endEdited: true, end: '2026-12-08T05:05:00' },
      },
    });
    expect(preview.valid).toBe(true);
    expect(preview.intervals).toEqual([
      { started_at: saved.started_at, ended_at: saved.ended_at, source_break_id: 2, relief_basis: 'confirmed_with_worker' },
      { started_at: other.started_at, ended_at: '2026-12-08T05:05:00+10:00', source_break_id: 3, relief_basis: 'confirmed_with_worker' },
    ]);
  });

  it('reads every microsecond and shows whole seconds in the inputs', () => {
    expect(microsFromIso(MEAL_START)! - microsFromIso('2026-12-07T23:30:00+10:00')!).toBe(412_839);
    expect(microsFromIso('2026-12-07T13:30:00Z')).toBe(Date.parse('2026-12-07T13:30:00Z') * 1000);
    expect(guamLocalInputFromIso(MEAL_START)).toBe('2026-12-07T23:30:00');
    expect(guamLocalInputFromIso('2026-12-07T13:30:00.250000Z')).toBe('2026-12-07T23:30:00');
    expect(isoFromGuamLocalInput('2026-12-07T23:30')).toBe('2026-12-07T23:30:00+10:00');
    expect(isoFromGuamLocalInput('2026-12-08T00:15:00')).toBe('2026-12-08T00:15:00+10:00');
  });

  it('prefills each long break off, with whole-second recorded times and nothing edited', () => {
    expect(initialRealBreakDrafts(overnightShift())).toEqual({
      2: draft({ enabled: false, touched: false }),
    });
  });

  it('checks the source break’s 45-minute minimum before previewing any deduction', () => {
    const shift = overnightShift();
    shift.breaks[1].minimum_unpaid_meal_seconds = 2700;
    const preview = (end: string) => previewLongBreakCorrection({
      shift, drafts: { 2: draft({ end, endEdited: true }) }, ...recordedClock,
    });
    expect(preview('2026-12-08T00:05:00').problems['2']).toMatch(/under 45 minutes/);
    expect(preview('2026-12-08T00:15:00').valid).toBe(false);
    expect(preview('2026-12-08T00:15:01')).toMatchObject({ valid: true, unpaidSeconds: 2700 });
  });

  it('keeps an untouched start exact when only the end is edited', () => {
    const preview = previewLongBreakCorrection({
      shift: overnightShift(), drafts: { 2: draft({ end: '2026-12-08T00:15:00', endEdited: true }) }, ...recordedClock,
    });
    expect(preview.problems['2']).toBeNull();
    expect(preview.intervals).toEqual([{
      started_at: MEAL_START, ended_at: '2026-12-08T00:15:00+10:00', source_break_id: 2, relief_basis: 'confirmed_with_worker',
    }]);
    // 2 699.587 s floors to 2 699; replaced break 16 499 leaves the rest break.
    expect(preview).toMatchObject({ paidSeconds: 900, unpaidSeconds: 2699, valid: true });
  });

  it('treats a typed start in the break’s first second as the recorded start', () => {
    const preview = previewLongBreakCorrection({
      shift: overnightShift(),
      drafts: { 2: draft({ start: '2026-12-07T23:30:00', startEdited: true, end: '2026-12-08T00:15:00', endEdited: true }) },
      ...recordedClock,
    });
    expect(preview.problems['2']).toBeNull();
    expect(preview.intervals[0].started_at).toBe(MEAL_START);

    const early = previewLongBreakCorrection({
      shift: overnightShift(),
      drafts: { 2: draft({ start: '2026-12-07T23:29:59', startEdited: true, end: '2026-12-08T00:15:00', endEdited: true }) },
      ...recordedClock,
    });
    expect(early.problems['2']).toMatch(/inside the recorded break/);
  });

  it('accepts a Go home break that ends exactly at the microsecond clock-out', () => {
    const goHome = overnightShift({
      breaks: [{
        id: '2', break_type: 'unpaid_meal', status: 'completed', paid: true, qualifying_unpaid_meal: false,
        started_at: MEAL_START, ended_at: CLOCK_OUT, duration_seconds: 23400, notes: null,
      }],
      long_break_corrections: [{
        source_break_id: '2', exception_ids: ['9'], break_type: 'unpaid_meal',
        started_at: MEAL_START, ended_at: CLOCK_OUT, duration_seconds: 23400, worker_said_relieved: false,
      }],
    });
    const preview = previewLongBreakCorrection({ shift: goHome, drafts: { 2: draft() }, ...recordedClock });
    expect(preview.problems['2']).toBeNull();
    expect(preview.intervals[0]).toMatchObject({ started_at: MEAL_START, ended_at: CLOCK_OUT });
  });

  it('flags what the server refuses, including 29:59 and an unrecorded kiosk answer', () => {
    const problem = (change: Partial<RealBreakDraft>, clock = {}) =>
      previewLongBreakCorrection({ shift: overnightShift(), drafts: { 2: draft(change) }, ...recordedClock, ...clock }).problems['2'];
    expect(problem({ end: '2026-12-08T00:00:00', endEdited: true })).toMatch(/under 30 minutes/);
    expect(problem({ end: '2026-12-08T04:30:00', endEdited: true })).toMatch(/inside the recorded break/);
    expect(problem({ end: '2026-12-08T01:00:00', endEdited: true }, { clockOutIso: '2026-12-08T00:10:00+10:00' }))
      .toMatch(/inside the corrected shift/);
    expect(problem({ reliefBasis: 'worker_answer_at_kiosk' })).toMatch(/didn’t say they did no work/);
    expect(problem({ end: '', endEdited: true })).toMatch(/started and ended/);
    expect(problem({})).toBeNull();
  });

  it('carries untouched saved breaks forward, and clears to recorded totals when switched off', () => {
    const saved = {
      started_at: '2026-12-07T13:30:00.412839Z', ended_at: '2026-12-07T14:15:00Z', duration_seconds: 2699,
      source_break_id: 2, relief_basis: 'confirmed_with_worker' as const,
    };
    const corrected = overnightShift({
      effective: { ...overnightShift().effective, corrected: true, paid_break_seconds: 900, unpaid_break_seconds: 2699, unpaid_meal_intervals: [saved] },
      corrections: [{ revision_number: 1, corrected_paid_break_seconds: 900, unpaid_meal_intervals: [saved], metadata: { paid_break_base_seconds: 17399 } }],
    } as unknown as Partial<TimekeepingShiftReviewItem>);
    const drafts = initialRealBreakDrafts(corrected);
    expect(drafts['2']).toMatchObject({ enabled: true, touched: false, start: '2026-12-07T23:30:00', end: '2026-12-08T00:15:00' });

    // Revision 2 that only moves the clock-out: nothing touched, so the saved row carries forward.
    const revision2 = previewLongBreakCorrection({
      shift: corrected, drafts, ...recordedClock, clockOutIso: '2026-12-08T05:30:00+10:00',
    });
    expect(revision2).toMatchObject({ carryForward: true, usingRealBreaks: true, paidSeconds: 900, unpaidSeconds: 2699, valid: true });
    expect(revision2.intervals).toEqual([{
      started_at: saved.started_at, ended_at: saved.ended_at, source_break_id: 2, relief_basis: 'confirmed_with_worker',
    }]);

    const cleared = previewLongBreakCorrection({
      shift: corrected, drafts: { 2: { ...drafts['2'], enabled: false, touched: true } }, ...recordedClock,
    });
    expect(cleared).toMatchObject({ carryForward: false, clearing: true, paidSeconds: 17399, unpaidSeconds: 0, intervals: [] });
  });

  it('writes durations in words', () => {
    expect(formatDurationWords(16500)).toBe('4 h 35 min');
    expect(formatDurationWords(2700)).toBe('45 min');
    expect(formatDurationWords(3600)).toBe('1 h');
    expect(formatDurationWords(1900)).toBe('31 min');
    expect(formatDurationWords(40)).toBe('< 1 min');
    expect(formatDurationWords(0)).toBe('0 min');
  });
});
