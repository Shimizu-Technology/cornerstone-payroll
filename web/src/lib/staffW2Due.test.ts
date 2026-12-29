import { expect, it } from 'vitest';
import { staffW2Year, w2DueOn } from './staffW2Due';

it('moves January 31 to the next weekday, as the year-end checklist does', () => {
  expect(w2DueOn(2026)).toBe('2027-02-01'); // Jan 31, 2027 is a Sunday
  expect(w2DueOn(2027)).toBe('2028-01-31'); // a Monday
  expect(w2DueOn(2021)).toBe('2022-01-31');
  expect(w2DueOn(2025)).toBe('2026-02-02'); // Jan 31, 2026 is a Saturday
});

it("talks about last year's forms until their date, then until June, then this year's", () => {
  expect(staffW2Year('2026-12-29')).toEqual({ year: 2026, past: false });
  expect(staffW2Year('2027-01-15')).toEqual({ year: 2026, past: false });
  expect(staffW2Year('2027-02-01')).toEqual({ year: 2026, past: false });
  expect(staffW2Year('2027-02-02')).toEqual({ year: 2026, past: true });
  expect(staffW2Year('2027-06-30')).toEqual({ year: 2026, past: true });
  expect(staffW2Year('2027-07-01')).toEqual({ year: 2027, past: false });
});
