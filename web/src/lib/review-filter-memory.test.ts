// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import {
  clearReviewFilters, readReviewFilters, reviewFilterStorageKey, thisWorkweek, updateStoredReviewFilters, writeReviewFilters,
} from './review-filter-memory';
import { quickRanges } from './timekeeping-workforce';
import { formatSecondsAsHours } from '@/services/timekeeping-reviews';

describe('review filter memory', () => {
  afterEach(() => window.sessionStorage.clear());

  it('keeps filters and place per person, audience and company, and ignores anything it did not write', () => {
    const key = reviewFilterStorageKey('supervisor', 14, 7);
    writeReviewFilters(key, { status: 'needs_review', dates: 'this_week', search: 'ri' });
    writeReviewFilters(key, { scrollY: 640 });
    expect(readReviewFilters(key)).toMatchObject({ status: 'needs_review', dates: 'this_week', search: 'ri', scrollY: 640 });
    expect(readReviewFilters(reviewFilterStorageKey('supervisor', 15, 7))).toBeNull();
    expect(readReviewFilters(reviewFilterStorageKey('staff', 14, 7))).toBeNull();
    // Someone else signed in later in the same tab starts fresh.
    expect(readReviewFilters(reviewFilterStorageKey('supervisor', 14, 8))).toBeNull();

    window.sessionStorage.setItem(key!, '{not json');
    expect(readReviewFilters(key)).toBeNull();
    window.sessionStorage.setItem(key!, JSON.stringify({ dates: 'last_year', scrollY: -4, status: 7 }));
    expect(readReviewFilters(key)).toMatchObject({ dates: 'all', scrollY: 0, status: undefined });
  });

  it('remembers nothing with nobody signed in, and forgets everything on sign-out', () => {
    expect(reviewFilterStorageKey('supervisor', 14, null)).toBeNull();
    writeReviewFilters(null, { status: 'pending' });
    expect(window.sessionStorage.length).toBe(0);

    writeReviewFilters(reviewFilterStorageKey('supervisor', 14, 7), { status: 'pending' });
    writeReviewFilters(reviewFilterStorageKey('staff', 3, 7), { status: 'approved' });
    window.sessionStorage.setItem('unrelated', 'kept');
    clearReviewFilters();
    expect(readReviewFilters(reviewFilterStorageKey('supervisor', 14, 7))).toBeNull();
    expect(readReviewFilters(reviewFilterStorageKey('staff', 3, 7))).toBeNull();
    expect(window.sessionStorage.getItem('unrelated')).toBe('kept');
  });

  it('saves the scroll place only while the list is still remembered', () => {
    const key = reviewFilterStorageKey('supervisor', 14, 7);
    updateStoredReviewFilters(key, { scrollY: 300 });
    expect(window.sessionStorage.length).toBe(0);
    writeReviewFilters(key, { status: 'pending' });
    updateStoredReviewFilters(key, { scrollY: 300 });
    expect(readReviewFilters(key)).toMatchObject({ status: 'pending', scrollY: 300 });
    clearReviewFilters();
    updateStoredReviewFilters(key, { scrollY: 500 });
    expect(window.sessionStorage.length).toBe(0);
  });

  it("starts this week on the company's workweek day", () => {
    // Dec 30, 2026 is a Wednesday.
    expect(thisWorkweek('2026-12-30', 0)).toEqual({ from: '2026-12-27', to: '2026-12-30' });
    expect(thisWorkweek('2026-12-30', 1)).toEqual({ from: '2026-12-28', to: '2026-12-30' });
    expect(thisWorkweek('2026-12-30', 3)).toEqual({ from: '2026-12-30', to: '2026-12-30' });
    expect(thisWorkweek('2026-12-30', 4)).toEqual({ from: '2026-12-24', to: '2026-12-30' });
  });
});

describe('hours quick ranges', () => {
  it('puts this and last pay period first, with their dates, and stops this one at today', () => {
    const ranges = quickRanges('2026-12-30', {
      current: { start_date: '2026-12-27', end_date: '2027-01-09' },
      last: { start_date: '2026-12-13', end_date: '2026-12-26' },
    });
    expect(ranges.map((range) => range.key)).toEqual(['this_pay_period', 'last_pay_period', 'this_week', 'last_week', 'last_14']);
    expect(ranges[0]).toMatchObject({ label: 'This pay period', dates: 'Dec 27, 2026 – Jan 9, 2027', range: { from: '2026-12-27', to: '2026-12-30' } });
    expect(ranges[1]).toMatchObject({ label: 'Last pay period', dates: 'Dec 13 – 26, 2026', range: { from: '2026-12-13', to: '2026-12-26' } });
  });

  it('offers only weeks and 14 days without pay periods', () => {
    expect(quickRanges('2026-12-30').map((range) => range.key)).toEqual(['this_week', 'last_week', 'last_14']);
  });
});

describe('hours rounding', () => {
  it('rounds halves up from whole seconds, as the hours exports do', () => {
    // 18 seconds is exactly 0.005 h: the server rounds it to 0.01, and so does the screen now.
    expect(formatSecondsAsHours(18)).toBe('0.01 h');
    expect(formatSecondsAsHours(36 * 100 + 18)).toBe('1.01 h');
    expect(formatSecondsAsHours(541_062)).toBe('150.30 h');
    expect(formatSecondsAsHours(541_043)).toBe('150.29 h');
    expect(formatSecondsAsHours(null)).toBe('0.00 h');
  });
});
