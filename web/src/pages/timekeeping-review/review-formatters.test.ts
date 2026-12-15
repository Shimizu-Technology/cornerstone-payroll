import { describe, expect, it } from 'vitest';
import type { TimekeepingShiftReviewItem } from '@/services/timekeeping-reviews';
import { formatBreakLabel, formatShiftBreakSummary } from './review-formatters';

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
