import { describe, expect, it } from 'vitest';
import {
  buildNthWeekdayPreviewText,
  buildNthWeekdayReadOnlySummary,
  describeNthWeekdayRule,
  describeNthWeekdayShort,
  isValidPaydayPair,
  nextTwoPaydayPeriods,
  periodContainingDate,
  secondPaydayChoicesFor,
} from './nthWeekdaySchedule';

describe('nthWeekdaySchedule', () => {
  it('filters invalid second-payday choices for each first-payday option', () => {
    expect(secondPaydayChoicesFor(1).map((choice) => choice.value)).toEqual([3, 4, -1]);
    expect(secondPaydayChoicesFor(2).map((choice) => choice.value)).toEqual([4, -1]);
    expect(isValidPaydayPair(2, 3)).toBe(false);
    expect(isValidPaydayPair(1, 2)).toBe(false);
    expect(isValidPaydayPair(2, 4)).toBe(true);
    expect(isValidPaydayPair(2, -1)).toBe(true);
  });

  it('handles 5-Wednesday months and 21-day cross-year periods for 2nd & 4th Wednesday', () => {
    const config = { weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0 };

    // April 2026 has 5 Wednesdays (Apr 29 is the 5th); Apr 29 falls in May's 21-day first period.
    expect(periodContainingDate(config, '2026-04-29')).toEqual({
      startDate: '2026-04-23',
      endDate: '2026-05-13',
      nominalPayDate: '2026-05-13',
    });

    // Dec 30, 2026 is the 5th Wednesday of December; jumps to Jan 13, 2027 (21-day period).
    expect(periodContainingDate(config, '2026-12-30')).toEqual({
      startDate: '2026-12-24',
      endDate: '2027-01-13',
      nominalPayDate: '2027-01-13',
    });

    // Normal 14-day period on Dec 9, 2026
    expect(nextTwoPaydayPeriods(config, '2026-12-09')).toEqual([
      { startDate: '2026-11-26', endDate: '2026-12-09', nominalPayDate: '2026-12-09' },
      { startDate: '2026-12-10', endDate: '2026-12-23', nominalPayDate: '2026-12-23' },
    ]);
  });

  it('supports non-zero days after period end across a year boundary', () => {
    const config = { weekday: 5, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 5 };
    // 2nd Friday of Jan 2027 is Jan 8 -> period end Jan 3 (Sunday), start Dec 21 (Monday)
    expect(periodContainingDate(config, '2026-12-28')).toEqual({
      startDate: '2026-12-21',
      endDate: '2027-01-03',
      nominalPayDate: '2027-01-08',
    });
  });

  it('builds plain preview and read-only summary copy without technical jargon', () => {
    const preview = buildNthWeekdayPreviewText(
      { weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0 },
      '2026-12-09',
    );
    expect(preview).toBe(
      'Paid on the 2nd and 4th Wednesday of each month (24 paydays/year). Periods run Thursday through Wednesday (14 or 21 days). Next two: Wed, Dec 9, 2026 (Nov 26 – Dec 9) and Wed, Dec 23, 2026 (Dec 10 – Dec 23).',
    );
    expect(describeNthWeekdayRule(2, 4, 3)).toBe('2nd and 4th Wednesday');
    expect(describeNthWeekdayShort(2, 4, 3)).toBe('2nd & 4th Wednesday');

    const readOnlyZero = buildNthWeekdayReadOnlySummary({
      weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0,
    });
    expect(readOnlyZero).toBe('Twice a month: 2nd and 4th Wednesday, paid on the last day of the period (24 paydays/year).');

    const readOnlyLag = buildNthWeekdayReadOnlySummary({
      weekday: 5, firstPayday: 1, secondPayday: -1, daysAfterPeriodEnd: 3,
    });
    expect(readOnlyLag).toBe('Twice a month: 1st and last Friday, paid 3 days after the period ends (24 paydays/year).');

    for (const copy of [preview!, readOnlyZero!, readOnlyLag!]) {
      expect(copy).not.toMatch(/\b(ordinal|cadence|anchor|offset)\b/i);
    }
  });
});
