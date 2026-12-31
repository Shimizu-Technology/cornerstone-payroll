import { afterEach, expect, it, vi } from 'vitest';
import { lastPaidText } from './last-paid';

afterEach(() => { vi.useRealTimers(); });

it('calls a day that has not come yet in Guam a payday, not the last paid day', () => {
  vi.useFakeTimers();
  // 11:59 PM on Dec 30 in Guam, then midnight.
  vi.setSystemTime(new Date('2026-12-30T13:59:00Z'));
  expect(lastPaidText({ last_paid_on: '2026-12-31' })).toBe('Payday Dec 31, 2026');
  expect(lastPaidText({ last_paid_on: '2026-12-30' })).toBe('Last paid Dec 30, 2026');
  vi.setSystemTime(new Date('2026-12-30T14:00:00Z'));
  expect(lastPaidText({ last_paid_on: '2026-12-31' })).toBe('Last paid Dec 31, 2026');
});

it('says when someone was last paid, that they were not yet, or nothing without an answer', () => {
  expect(lastPaidText({ last_paid_on: '2026-12-31' })).toBe('Last paid Dec 31, 2026');
  expect(lastPaidText({ last_paid_on: null })).toBe('Not paid yet');
  expect(lastPaidText({})).toBeNull();
});
