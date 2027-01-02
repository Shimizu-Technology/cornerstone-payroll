import { expect, it } from 'vitest';
import { startOfLastQuarter } from './combinedPaymentChoices';

it.each([
  ['2027-01-02', '2026-10-01'], ['2027-03-31', '2026-10-01'], ['2027-04-01', '2027-01-01'],
  ['2026-08-15', '2026-04-01'], ['2026-12-31', '2026-07-01'],
])('on %s, last quarter started %s', (day, start) => {
  expect(startOfLastQuarter(day)).toBe(start);
});
