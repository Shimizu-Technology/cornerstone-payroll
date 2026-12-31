import { expect, it } from 'vitest';
import { lastPaidText } from './last-paid';

it('says when someone was last paid, that they were not yet, or nothing without an answer', () => {
  expect(lastPaidText({ last_paid_on: '2026-12-31' })).toBe('Last paid Dec 31, 2026');
  expect(lastPaidText({ last_paid_on: null })).toBe('Not paid yet');
  expect(lastPaidText({})).toBeNull();
});
