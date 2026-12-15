import { describe, expect, it } from 'vitest';
import {
  buildNthWeekdayPreviewText,
  buildNthWeekdayReadOnlySummary,
  describeNthWeekdayRule,
  describeNthWeekdayShort,
  formatNthWeekdayExampleDate,
  isValidPaydayPair,
  nextNthWeekdayPeriodStart,
  nextTwoPaydayPeriods,
  periodContainingDate,
  secondPaydayChoicesFor,
  validateNthWeekdayEffectiveOn,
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
      'Scheduled paydays are the 2nd and 4th Wednesday of each month (24 paydays/year). Periods run Thursday through Wednesday (14 or 21 days). Next two scheduled paydays (before weekend or holiday moves): Wed, Dec 9, 2026 (Nov 26 – Dec 9) and Wed, Dec 23, 2026 (Dec 10 – Dec 23).',
    );
    const previewLag = buildNthWeekdayPreviewText(
      { weekday: 6, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 2 },
      '2026-12-09',
    );
    expect(previewLag).toContain('Scheduled paydays are the 2nd and 4th Saturday of each month (24 paydays/year).');
    expect(previewLag).toContain('scheduled 2 days after the period ends.');
    expect(previewLag).toContain('Next two scheduled paydays (before weekend or holiday moves):');
    expect(describeNthWeekdayRule(2, 4, 3)).toBe('2nd and 4th Wednesday');
    expect(describeNthWeekdayShort(2, 4, 3)).toBe('2nd & 4th Wednesday');

    const readOnlyZero = buildNthWeekdayReadOnlySummary({
      weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0,
    });
    expect(readOnlyZero).toBe('Twice a month: scheduled paydays on the 2nd and 4th Wednesday, on the last day of the period (24 paydays/year, before weekend or holiday moves).');

    const readOnlyLag = buildNthWeekdayReadOnlySummary({
      weekday: 5, firstPayday: 1, secondPayday: -1, daysAfterPeriodEnd: 3,
    });
    expect(readOnlyLag).toBe('Twice a month: scheduled paydays on the 1st and last Friday, 3 days after the period ends (24 paydays/year, before weekend or holiday moves).');

    for (const copy of [preview!, previewLag!, readOnlyZero!, readOnlyLag!]) {
      expect(copy).not.toMatch(/\b(ordinal|cadence|anchor|offset)\b/i);
    }
  });

  it('computes the next on-grid period start and matches server off-grid effective_on validation verbatim', () => {
    const config = { weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0 };

    expect(formatNthWeekdayExampleDate('2026-12-24')).toBe('Thu Dec 24, 2026');
    // Dec 9 is the last day of Nov 26 – Dec 9, so next start on or after Dec 9 is Dec 10.
    expect(nextNthWeekdayPeriodStart(config, '2026-12-09')).toBe('2026-12-10');
    // Dec 10 is already a period start.
    expect(nextNthWeekdayPeriodStart(config, '2026-12-10')).toBe('2026-12-10');
    // Dec 11 falls inside Dec 10 – Dec 23, so next start is Dec 24.
    expect(nextNthWeekdayPeriodStart(config, '2026-12-11')).toBe('2026-12-24');

    // On-grid passes
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-10', '2026-01-01')).toEqual({
      valid: true,
      message: null,
      suggestedDate: null,
      exampleDates: [],
    });

    // Off-grid with earlier current schedule names both period start and next start
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-15', '2026-01-01')).toEqual({
      valid: false,
      message: 'Start this schedule on the first day of a pay period (for example Thu Dec 10, 2026 or Thu Dec 24, 2026).',
      suggestedDate: '2026-12-24',
      exampleDates: ['2026-12-10', '2026-12-24'],
    });

    // Off-grid when current schedule already starts Dec 10 names only Thu Dec 24, 2026
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-15', '2026-12-10')).toEqual({
      valid: false,
      message: 'Start this schedule on the first day of a pay period (for example Thu Dec 24, 2026).',
      suggestedDate: '2026-12-24',
      exampleDates: ['2026-12-24'],
    });
  });

  it('matches server validate_effective_date! first for dates on or before latestEffectiveOn', () => {
    const config = { weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0 };

    // Off-grid date before latest (11/20 when latest is 12/01)
    expect(validateNthWeekdayEffectiveOn(config, '2026-11-20', '2026-12-01')).toEqual({
      valid: false,
      message: "Effective date must be after the current configuration's effective date (2026-12-01)",
      suggestedDate: '2026-12-10',
      exampleDates: ['2026-12-10'],
    });

    // On-grid period start before latest (11/26 when latest is 12/01)
    expect(validateNthWeekdayEffectiveOn(config, '2026-11-26', '2026-12-01')).toEqual({
      valid: false,
      message: "Effective date must be after the current configuration's effective date (2026-12-01)",
      suggestedDate: '2026-12-10',
      exampleDates: ['2026-12-10'],
    });

    // Equal to latest (12/01 when latest is 12/01)
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-01', '2026-12-01')).toEqual({
      valid: false,
      message: "Effective date must be after the current configuration's effective date (2026-12-01)",
      suggestedDate: '2026-12-10',
      exampleDates: ['2026-12-10'],
    });

    // Equal to latest when latest + 1 day is itself a period start (12/09 -> suggests 12/10)
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-09', '2026-12-09')).toEqual({
      valid: false,
      message: "Effective date must be after the current configuration's effective date (2026-12-09)",
      suggestedDate: '2026-12-10',
      exampleDates: ['2026-12-10'],
    });

    // Post-409 case: latest moved to 12/10, kept draft on 12/10 -> suggests Thu Dec 24, 2026
    expect(validateNthWeekdayEffectiveOn(config, '2026-12-10', '2026-12-10')).toEqual({
      valid: false,
      message: "Effective date must be after the current configuration's effective date (2026-12-10)",
      suggestedDate: '2026-12-24',
      exampleDates: ['2026-12-24'],
    });
  });

  it('rejects a cleared or invalid effective date', () => {
    const config = { weekday: 3, firstPayday: 2, secondPayday: 4, daysAfterPeriodEnd: 0 };

    expect(validateNthWeekdayEffectiveOn(config, '', '2026-12-01')).toEqual({
      valid: false,
      message: 'Enter an effective date.',
      suggestedDate: null,
      exampleDates: [],
    });
    expect(validateNthWeekdayEffectiveOn(config, '   ', '2026-12-01')).toEqual({
      valid: false,
      message: 'Enter an effective date.',
      suggestedDate: null,
      exampleDates: [],
    });
    expect(validateNthWeekdayEffectiveOn(config, '2026-02-30', '2026-12-01')).toEqual({
      valid: false,
      message: 'Enter a valid effective date.',
      suggestedDate: null,
      exampleDates: [],
    });
  });
});
