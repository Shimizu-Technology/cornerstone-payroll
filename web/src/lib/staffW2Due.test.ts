import { expect, it } from 'vitest';
import { comingW2Year, w2DueOn } from './staffW2Due';

it('moves January 31 to the next weekday, as the year-end checklist does', () => {
  expect(w2DueOn(2026)).toBe('2027-02-01'); // Jan 31, 2027 is a Sunday
  expect(w2DueOn(2027)).toBe('2028-01-31'); // a Monday
  expect(w2DueOn(2021)).toBe('2022-01-31');
  expect(w2DueOn(2025)).toBe('2026-02-02'); // Jan 31, 2026 is a Saturday
});

it("keeps last year's forms as the coming ones until their date passes", () => {
  expect(comingW2Year('2026-12-29')).toBe(2026);
  expect(comingW2Year('2027-01-15')).toBe(2026);
  expect(comingW2Year('2027-02-01')).toBe(2026);
  expect(comingW2Year('2027-02-02')).toBe(2027);
});
