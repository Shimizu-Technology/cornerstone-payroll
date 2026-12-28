import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import type { TimekeepingShiftReviewItem } from '@/services/timekeeping-reviews';
import { standingKeptPaidAnswers } from '@/lib/long-break-correction';
import {
  breakName,
  formatBreakLabel,
  formatBreakMinutesInput,
  formatShiftBreakSummary,
  formatShiftLabel,
  isBreakInputChanged,
  hasUnsettledLongBreak,
  isBulkApproveEligible,
  isBulkReviewEligible,
  policyAttentionReasons,
  shiftExceptionBadgeLabels,
  stillClockedInNames,
  waitingLunchReportCount,
  wholeBreakMinutes,
  workerAvatarTone,
  workerInitials,
} from './review-formatters';

describe('recorded meal minimum', () => {
  const lunch = { break_type: 'unpaid_meal', paid: true, duration_seconds: 2699, qualifying_unpaid_meal: false, minimum_unpaid_meal_seconds: 2700 };

  it('uses the original minimum and never rounds a short meal up to it in the summary', () => {
    expect(formatBreakLabel(lunch)).toBe('Lunch · Paid (under 45 min)');
    const shift = {
      effective: { corrected: false },
      breaks: [{ ...lunch, status: 'completed', ended_at: '2026-12-13T08:44:59Z' }],
    } as TimekeepingShiftReviewItem;
    expect(formatShiftBreakSummary(shift)).toBe('Lunch · Paid (under 45 min, 44m)');
    expect(formatBreakLabel({ ...lunch, duration_seconds: 2700 })).toBe('Lunch · Paid');
    // A lunch recorded from Dec 26, 2026 has minimum 0: a paid one was paid for another reason, never for its length.
    expect(formatBreakLabel({ ...lunch, minimum_unpaid_meal_seconds: 0, duration_seconds: 1799 })).toBe('Lunch · Paid');
    expect(formatBreakLabel({ ...lunch, minimum_unpaid_meal_seconds: 1800, duration_seconds: 1799 })).toBe('Lunch · Paid (under 30 min)');
  });
});

describe('isBreakInputChanged', () => {
  it('compares at the whole seconds a correction submits', () => {
    expect(isBreakInputChanged('30', 1800)).toBe(false);
    expect(isBreakInputChanged('30.001', 1800)).toBe(false);
    expect(isBreakInputChanged('31', 1800)).toBe(true);
    // 1845 s shows as 30: neither the shown minutes nor the exact recorded time is a change.
    expect(isBreakInputChanged('30', 1845)).toBe(false);
    expect(isBreakInputChanged('30.75', 1845)).toBe(false);
    expect(isBreakInputChanged('31', 1845)).toBe(true);
    expect(isBreakInputChanged('', 0)).toBe(false);
    expect(isBreakInputChanged('-5', 0)).toBe(true);
  });
});

describe('formatBreakMinutesInput', () => {
  it('shows whole completed minutes, the same as the card, instead of raw decimals', () => {
    expect(formatBreakMinutesInput(2123)).toBe('35'); // 35.3833 min
    expect(formatBreakMinutesInput(23)).toBe('0'); // 0.3833 min
    expect(formatBreakMinutesInput(1800)).toBe('30');
    expect(formatBreakMinutesInput(1830)).toBe('30');
    expect(formatBreakMinutesInput(1900)).toBe('31');
    expect(formatBreakMinutesInput(0)).toBe('0');
    expect(formatBreakMinutesInput(-10)).toBe('0');
    expect(formatBreakMinutesInput(Number.NaN)).toBe('0');
  });
});

describe('break minutes match the phone and the time clock', () => {
  const lunch = (seconds: number) => ({
    effective: { corrected: false },
    breaks: [{
      break_type: 'unpaid_meal', status: 'completed', ended_at: '2026-12-07T12:31:40Z', paid: false, qualifying_unpaid_meal: true,
      duration_seconds: seconds,
    }],
  }) as TimekeepingShiftReviewItem;
  const corrected = (unpaid: number, paid: number) => ({
    effective: { corrected: true, unpaid_break_seconds: unpaid, paid_break_seconds: paid }, breaks: [],
  }) as unknown as TimekeepingShiftReviewItem;

  it('shows 31 min 40 sec as 31m, recorded or corrected', () => {
    expect(wholeBreakMinutes(1900)).toBe('31');
    expect(formatShiftBreakSummary(lunch(1900))).toBe('Lunch · Unpaid · Full lunch break (31m)');
    expect(formatShiftBreakSummary(corrected(1900, 0))).toBe('31m unpaid lunch');
    expect(formatShiftBreakSummary(corrected(1900, 1199))).toBe('31m unpaid lunch · 19m paid breaks');
  });

  it('shows a break under a minute as < 1m instead of 0m or nothing', () => {
    expect(formatShiftBreakSummary(lunch(40))).toBe('Lunch · Unpaid (< 1m)');
    expect(formatShiftBreakSummary(corrected(40, 0))).toBe('< 1m unpaid lunch');
    expect(formatShiftBreakSummary(corrected(0, 40))).toBe('< 1m paid breaks');
    const short = lunch(40);
    short.breaks[0].paid = true;
    short.breaks[0].minimum_unpaid_meal_seconds = 1800; // a lunch recorded before Dec 26, 2026
    expect(formatShiftBreakSummary(short)).toBe('Lunch · Paid (under 30 min, < 1m)');
    expect(wholeBreakMinutes(59.9)).toBe('< 1');
    expect(wholeBreakMinutes(60)).toBe('1');
    expect(wholeBreakMinutes(0)).toBe('0');
    expect(formatShiftBreakSummary(corrected(0, 0))).toBe('No breaks recorded');
  });
});

describe('bulk eligibility helpers', () => {
  const baseShift = {
    id: '101',
    clock_subject_id: '55',
    employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
    status: 'completed',
    self_review_blocked: false,
    current_review_status: 'pending',
    period_lock: null,
    auto_closure: null,
    effective: { corrected: false, clock_in_work_date: '2026-12-18' },
  } as unknown as TimekeepingShiftReviewItem;

  it('excludes already-approved and non-pending shifts from bulk Approve while keeping bulk send-back eligible', () => {
    expect(isBulkReviewEligible(baseShift)).toBe(true);
    expect(isBulkApproveEligible(baseShift)).toBe(true);

    const approved = { ...baseShift, current_review_status: 'approved' as const };
    expect(isBulkReviewEligible(approved)).toBe(true);
    expect(isBulkApproveEligible(approved)).toBe(false);

    const needsFix = { ...baseShift, current_review_status: 'needs_correction' as const };
    expect(isBulkApproveEligible(needsFix)).toBe(false);

    const denied = { ...baseShift, current_review_status: 'denied' as const };
    expect(isBulkApproveEligible(denied)).toBe(false);

    const working = { ...baseShift, status: 'working' as const };
    expect(isBulkReviewEligible(working)).toBe(false);
    expect(isBulkApproveEligible(working)).toBe(false);
  });

  it('leaves a shift with a long break nobody has settled out of bulk Approve, and lets it back in once settled', () => {
    const flagged = {
      ...baseShift,
      exceptions: [{ id: 'e1', exception_type: 'long_break_review', recorded_at: '2026-12-18T14:00:00+10:00' }],
      corrections: [],
      long_break_corrections: [{ source_break_id: '55', exception_ids: ['e1'], break_type: 'unpaid_meal', started_at: '', ended_at: '', duration_seconds: 7200, worker_said_relieved: false }],
      effective: { ...baseShift.effective, unpaid_meal_intervals: [] },
    } as unknown as TimekeepingShiftReviewItem;
    expect(hasUnsettledLongBreak(flagged)).toBe(true);
    expect(isBulkApproveEligible(flagged)).toBe(false);
    // Still eligible for a bulk send-back: only Approve needs the break settled.
    expect(isBulkReviewEligible(flagged)).toBe(true);

    // The reviewer entered the real lunch inside it.
    const withLunch = { ...flagged, effective: { ...flagged.effective, unpaid_meal_intervals: [{ source_break_id: 55 }] } } as unknown as TimekeepingShiftReviewItem;
    expect(isBulkApproveEligible(withLunch)).toBe(true);
    // Or saved a correction after it was flagged, keeping the break paid.
    const kept = { ...flagged, corrections: [{ revision_number: 1, recorded_at: '2026-12-18T15:00:00+10:00' }] } as unknown as TimekeepingShiftReviewItem;
    expect(isBulkApproveEligible(kept)).toBe(true);
    // A correction from before the flag settles nothing.
    const earlier = { ...flagged, corrections: [{ revision_number: 1, recorded_at: '2026-12-18T13:00:00+10:00' }] } as unknown as TimekeepingShiftReviewItem;
    expect(isBulkApproveEligible(earlier)).toBe(false);

    const later = (revision_number: number, more: object) => ({ revision_number, recorded_at: `2026-12-18T1${4 + revision_number}:00:00+10:00`, ...more });
    const withCorrections = (...corrections: object[]) => ({ ...flagged, corrections }) as unknown as TimekeepingShiftReviewItem;
    // "Mark lunch paid" on another lunch settles nothing here; on this one it does.
    expect(isBulkApproveEligible(withCorrections(later(1, { worked_meal_break_ids: ['54'] })))).toBe(false);
    expect(isBulkApproveEligible(withCorrections(later(1, { worked_meal_break_ids: ['55'] })))).toBe(true);
    // A real correction after it, which carries the other paid lunch along, does.
    expect(isBulkApproveEligible(withCorrections(later(2, { worked_meal_break_ids: ['54'] }), later(1, { worked_meal_break_ids: ['54'] })))).toBe(true);
    // A flag that isn't on the shift can't be compared with, so a person looks.
    expect(isBulkApproveEligible({ ...withCorrections(later(1, {})), exceptions: [] } as unknown as TimekeepingShiftReviewItem)).toBe(false);
    // Two flagged breaks: a lunch entered for one leaves the other to settle.
    const two = { ...withCorrections(later(1, {})), long_break_corrections: [...flagged.long_break_corrections!, { ...flagged.long_break_corrections![0], source_break_id: '56' }] };
    const lunches = (...ids: number[]) => ({ ...two, effective: { ...flagged.effective, unpaid_meal_intervals: ids.map((source_break_id) => ({ source_break_id })) } }) as unknown as TimekeepingShiftReviewItem;
    expect(isBulkApproveEligible(lunches(55))).toBe(false);
    expect(isBulkApproveEligible(lunches(55, 56))).toBe(true);
  });

  it('formats shift labels with worker name and Guam date', () => {
    expect(formatShiftLabel(baseShift)).toBe('Ana Cruz · Fri, Dec 18');
  });
});

describe('worker avatars (row 48)', () => {
  it('keeps a trailing number, so numbered workers never all read "E0"', () => {
    expect(workerInitials('Employee 01')).toBe('E1');
    expect(workerInitials('Employee 02')).toBe('E2');
    expect(workerInitials('Employee 12')).toBe('E12');
    expect(workerInitials('Employee 105')).toBe('105');
    expect(workerInitials('Ana Cruz')).toBe('AC');
    expect(workerInitials('Ana')).toBe('AN');
    // A long digit run stays digits (never "1e+21"), and all zeros reads "0".
    expect(workerInitials('Employee 0000001234567890123456789')).toBe('789');
    expect(workerInitials('Employee 00')).toBe('E0');
    // Astral characters stay whole instead of splitting into half a surrogate pair.
    expect(workerInitials('𝒜na Cruz')).toBe('𝒜C');
    expect(workerInitials('😀 Cruz')).toBe('😀C');
  });

  it('gives each worker the same color every time, and not one color for everyone', () => {
    expect(workerAvatarTone('41')).toBe(workerAvatarTone('41'));
    const tones = new Set(['1', '2', '3', '4', '5', '6', '7', '8'].map(workerAvatarTone));
    expect(tones.size).toBeGreaterThan(3);
  });
});

describe('still clocked in names (row 19)', () => {
  it('names everyone up to three, then counts the rest', () => {
    expect(stillClockedInNames(['Ana Cruz', 'Ben Santos'], 2)).toBe('Ana Cruz and Ben Santos');
    expect(stillClockedInNames(['Ana Cruz', 'Ben Santos', 'Cal Reyes'], 3)).toBe('Ana Cruz, Ben Santos and Cal Reyes');
    expect(stillClockedInNames(['Ana Cruz', 'Ben Santos', 'Cal Reyes', 'Dee Lim'], 4)).toBe('Ana Cruz, Ben Santos, Cal Reyes and 1 other');
    // The server's open count can include people on other pages.
    expect(stillClockedInNames(['Ana Cruz'], 3)).toBe('Ana Cruz and 2 others');
  });
});

describe('policyAttentionReasons', () => {
  const shift = (policy: Record<string, unknown>) => ({ policy_summary: policy }) as Pick<TimekeepingShiftReviewItem, 'policy_summary'>;

  it("says a minor's break is needed after 4 continuous hours, even with a meal waiver", () => {
    expect(policyAttentionReasons(shift({ minor_break_missing: true, meal_waiver_effective: true }))).toEqual([
      { key: 'minor_break', label: 'Minor break needed', detail: 'Minor break needed (over 4 continuous hours without a 30-min break)' },
    ]);
  });

  it('flags a missed meal for nonexempt staff and stays quiet for confirmed exempt staff', () => {
    expect(policyAttentionReasons(shift({ meal_required: true })).map((r) => r.label)).toEqual(['Missed lunch']);
    expect(policyAttentionReasons(shift({ meal_required: false, meal_rule_exempt: true }))).toEqual([]);
    // meal_required alone decides: a shift that is only partly exempt (into an 18th birthday) still shows it.
    expect(policyAttentionReasons(shift({ meal_required: true, meal_rule_exempt: true })).map((r) => r.label))
      .toEqual(['Missed lunch']);
    expect(policyAttentionReasons(shift({ meal_required: true, qualifying_unpaid_meal_taken: true }))).toEqual([]);
    expect(policyAttentionReasons(shift({ meal_required: true, meal_waiver_effective: true }))).toEqual([]);
    expect(policyAttentionReasons(shift({}))).toEqual([]);
  });

  it('lists both when a minor also passes 5 hours without a meal', () => {
    expect(policyAttentionReasons(shift({ minor_break_missing: true, meal_required: true })).map((r) => r.key))
      .toEqual(['minor_break', 'missed_meal']);
  });
});

describe('break names match the worker\'s Phone and Kiosk (WG-Fix-2)', () => {
  it('says Lunch and Short break, never Meal break or Rest break', () => {
    expect(breakName({ break_type: 'unpaid_meal' })).toBe('Lunch');
    expect(breakName({ break_type: 'paid_rest' })).toBe('Short break');
    expect(breakName({ break_type: 'on_duty_meal' })).toBe('On-duty meal');
    const rest = { break_type: 'paid_rest', paid: true, duration_seconds: 600, qualifying_unpaid_meal: false };
    expect(formatBreakLabel(rest)).toBe('Short break · Paid');
    const lunch = { ...rest, break_type: 'unpaid_meal', paid: false, qualifying_unpaid_meal: true };
    expect(formatBreakLabel({ ...lunch, duration_seconds: 1800 })).toBe('Lunch · Unpaid · Full lunch break');
    // Unpaid at any length, but under 30 minutes isn't the full meal, so it never reads "Full" beside a missed-lunch flag.
    expect(formatBreakLabel({ ...lunch, duration_seconds: 1799 })).toBe('Lunch · Unpaid');
  });

  it("uses the company's own name for the break when it has one", () => {
    expect(breakName({ break_type: 'unpaid_meal', break_type_label: 'Dinner' })).toBe('Dinner');
    expect(breakName({ break_type: 'paid_rest', break_type_label: '  ' })).toBe('Short break');
    expect(formatBreakLabel({ break_type: 'unpaid_meal', break_type_label: 'Dinner', paid: false, duration_seconds: 2700, qualifying_unpaid_meal: true }))
      .toBe('Dinner · Unpaid · Full meal break');
    expect(formatBreakLabel({ break_type: 'unpaid_meal', break_type_label: 'Lunch', paid: false, duration_seconds: 2700, qualifying_unpaid_meal: true }))
      .toBe('Lunch · Unpaid · Full lunch break');
  });
});

describe('"Worked during lunch" badge (WG-Fix-2)', () => {
  const report = (id: string) => ({ id, exception_type: 'meal_interruption_report' as const });
  const source = (breakId: string, reportId: string, markedPaid: boolean) => ({
    break_id: breakId,
    label: 'Lunch',
    started_at: '2026-12-05T12:00:00+10:00',
    ended_at: '2026-12-05T12:30:00+10:00',
    duration_seconds: 1800,
    marked_paid: markedPaid,
    worker_report: { id: reportId, recorded_at: '2026-12-05T17:00:00+10:00', capture_channel: 'phone', status: markedPaid ? 'resolved_paid' as const : 'waiting' as const },
  });
  const shiftWith = (paid: [boolean, boolean], extra: { id: string; exception_type: string }[] = []) => ({
    exceptions: [report('e1'), report('e2'), ...extra],
    lunch_paid_sources: [source('b1', 'e1', paid[0]), source('b2', 'e2', paid[1])],
    breaks: [],
    effective: {},
  }) as unknown as TimekeepingShiftReviewItem;

  it('shows one badge with the count for two waiting reports, never two pills', () => {
    const shift = shiftWith([false, false], [{ id: 'e3', exception_type: 'long_break_review' }, { id: 'e4', exception_type: 'long_break_review' }]);
    expect(waitingLunchReportCount(shift)).toBe(2);
    expect(shiftExceptionBadgeLabels(shift)).toEqual(['Worked during lunch (2)', 'Long break']);
  });

  it('counts down as lunches are marked paid and clears once all are paid', () => {
    expect(shiftExceptionBadgeLabels(shiftWith([true, false]))).toEqual(['Worked during lunch']);
    expect(waitingLunchReportCount(shiftWith([true, true]))).toBe(0);
    expect(shiftExceptionBadgeLabels(shiftWith([true, true]))).toEqual([]);
  });

  it('clears an older payload once every finished unpaid lunch is marked worked', () => {
    const legacy = (worked: string[]) => ({
      exceptions: [report('e1'), report('e2')],
      breaks: [{ id: 'b1', break_type: 'unpaid_meal', status: 'completed', paid: false }],
      effective: { worked_meal_break_ids: worked },
    }) as unknown as TimekeepingShiftReviewItem;
    expect(shiftExceptionBadgeLabels(legacy([]))).toEqual(['Worked during lunch (2)']);
    expect(shiftExceptionBadgeLabels(legacy(['b1']))).toEqual([]);
  });
});

// The server refuses to approve the same shifts (Timekeeping::ShiftReview.unsettled_long_break_ids).
describe('unsettled long breaks match the server (docs/contracts/fixtures/unsettled_long_break.v1.json)', () => {
  const contract = JSON.parse(readFileSync(path.resolve(__dirname, '../../../../docs/contracts/fixtures/unsettled_long_break.v1.json'), 'utf8')) as {
    cases: { name: string; shift: unknown; unsettled_break_ids: string[]; kept_paid_break_ids: string[] }[];
  };

  it.each(contract.cases.map((row) => [row.name, row] as const))('%s', (_name, row) => {
    expect(hasUnsettledLongBreak(row.shift as TimekeepingShiftReviewItem)).toBe(row.unsettled_break_ids.length > 0);
    // What the drawer shows ticked: the same answers on both sides.
    expect([...standingKeptPaidAnswers(row.shift as TimekeepingShiftReviewItem).keys()].sort((a, b) => Number(a) - Number(b)))
      .toEqual(row.kept_paid_break_ids);
  });
});
