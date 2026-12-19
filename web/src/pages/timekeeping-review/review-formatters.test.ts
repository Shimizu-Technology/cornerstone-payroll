import { describe, expect, it } from 'vitest';
import type { TimekeepingShiftReviewItem } from '@/services/timekeeping-reviews';
import {
  formatBreakLabel,
  formatBreakMinutesInput,
  formatShiftBreakSummary,
  formatShiftLabel,
  isBreakInputChanged,
  isBulkApproveEligible,
  isBulkReviewEligible,
  stillClockedInNames,
  workerAvatarTone,
  workerInitials,
} from './review-formatters';

describe('recorded meal minimum', () => {
  const lunch = { break_type: 'unpaid_meal', paid: true, duration_seconds: 2699, qualifying_unpaid_meal: false, minimum_unpaid_meal_seconds: 2700 };

  it('uses the original minimum and keeps the exact short duration in the summary', () => {
    expect(formatBreakLabel(lunch)).toBe('Meal break · Paid (under 45 min)');
    const shift = {
      effective: { corrected: false },
      breaks: [{ ...lunch, status: 'completed', ended_at: '2026-12-13T08:44:59Z' }],
    } as TimekeepingShiftReviewItem;
    expect(formatShiftBreakSummary(shift)).toBe('Meal break · Paid (under 45 min, 44m 59s)');
    expect(formatBreakLabel({ ...lunch, duration_seconds: 2700 })).toBe('Meal break · Paid');
    expect(formatBreakLabel({ ...lunch, minimum_unpaid_meal_seconds: undefined, duration_seconds: 1799 })).toBe('Meal break · Paid (under 30 min)');
  });
});

describe('isBreakInputChanged', () => {
  it('compares at the whole seconds a correction submits', () => {
    expect(isBreakInputChanged('30', 1800)).toBe(false);
    expect(isBreakInputChanged('30.001', 1800)).toBe(false);
    expect(isBreakInputChanged('31', 1800)).toBe(true);
    // 1845 s shows as 31: neither the shown minutes nor the exact recorded time is a change.
    expect(isBreakInputChanged('31', 1845)).toBe(false);
    expect(isBreakInputChanged('30.75', 1845)).toBe(false);
    expect(isBreakInputChanged('30', 1845)).toBe(true);
    expect(isBreakInputChanged('', 0)).toBe(false);
    expect(isBreakInputChanged('-5', 0)).toBe(true);
  });
});

describe('formatBreakMinutesInput', () => {
  it('rounds fractional seconds to clean whole minutes instead of raw decimals', () => {
    expect(formatBreakMinutesInput(2123)).toBe('35'); // 35.3833 min
    expect(formatBreakMinutesInput(23)).toBe('0'); // 0.3833 min
    expect(formatBreakMinutesInput(1800)).toBe('30');
    expect(formatBreakMinutesInput(1830)).toBe('31');
    expect(formatBreakMinutesInput(0)).toBe('0');
    expect(formatBreakMinutesInput(-10)).toBe('0');
    expect(formatBreakMinutesInput(Number.NaN)).toBe('0');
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
