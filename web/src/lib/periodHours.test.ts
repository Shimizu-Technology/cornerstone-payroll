import { expect, it } from 'vitest';
import { tooManyHoursMessage } from './periodHours';

it('refuses more hours than the period has, and names both numbers', () => {
  expect(tooManyHoursMessage(9080, '2026-12-14', '2026-12-27')).toBe('9,080 hours is more than this pay period has (336). Check the regular and overtime hours.');
});

it('allows everything up to the whole period', () => {
  expect(tooManyHoursMessage(90, '2026-12-14', '2026-12-27')).toBeNull();
  expect(tooManyHoursMessage(336, '2026-12-14', '2026-12-27')).toBeNull();
});

it('stays quiet when the dates are missing or wrong', () => {
  expect(tooManyHoursMessage(9080, undefined, undefined)).toBeNull();
  expect(tooManyHoursMessage(9080, '2026-12-27', '2026-12-14')).toBeNull();
});
