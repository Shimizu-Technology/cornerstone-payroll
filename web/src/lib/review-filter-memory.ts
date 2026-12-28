/**
 * Review shifts remembers its filters and scroll place for this browser tab, so a reviewer who opens
 * another page and comes back finds the same list where they left it. Kept per signed-in person,
 * audience and company, in sessionStorage only: closing the tab or signing out forgets it, nobody
 * else signed in later in the same tab gets it, and nothing about a shift is stored.
 */

export type ReviewDateFilter = 'all' | 'this_week';

export interface SavedReviewFilters {
  group: string;
  status: string;
  exceptionsOnly: boolean;
  flag: string;
  sort: string;
  dates: ReviewDateFilter;
  search: string;
  scrollY: number;
}

const PREFIX = 'timekeeping-review-filters';

/** Null when nobody is signed in: then nothing is remembered. */
export function reviewFilterStorageKey(audience: string, companyId: number | null, userId: number | null | undefined): string | null {
  if (userId === null || userId === undefined) return null;
  return `${PREFIX}:${userId}:${audience}:${companyId ?? 'none'}`;
}

/** Forget every remembered Review shifts list in this tab (sign-out, forced sign-out). */
export function clearReviewFilters(): void {
  const store = storage();
  if (!store) return;
  try {
    const keys: string[] = [];
    for (let index = 0; index < store.length; index += 1) {
      const key = store.key(index);
      if (key?.startsWith(`${PREFIX}:`)) keys.push(key);
    }
    keys.forEach((key) => store.removeItem(key));
  } catch {
    // A blocked store holds nothing to clear.
  }
}

function storage(): Storage | null {
  try {
    return typeof window !== 'undefined' ? window.sessionStorage : null;
  } catch {
    return null;
  }
}

export function readReviewFilters(key: string | null): Partial<SavedReviewFilters> | null {
  if (!key) return null;
  const raw = storage()?.getItem(key);
  if (!raw) return null;
  try {
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
    const row = value as Record<string, unknown>;
    const text = (field: string) => (typeof row[field] === 'string' ? (row[field] as string) : undefined);
    return {
      group: text('group'),
      status: text('status'),
      exceptionsOnly: row.exceptionsOnly === true,
      flag: text('flag'),
      sort: text('sort'),
      dates: row.dates === 'this_week' ? 'this_week' : 'all',
      search: text('search'),
      scrollY: typeof row.scrollY === 'number' && Number.isFinite(row.scrollY) && row.scrollY > 0 ? row.scrollY : 0,
    };
  } catch {
    return null;
  }
}

export function writeReviewFilters(key: string | null, value: Partial<SavedReviewFilters>): void {
  const store = storage();
  if (!store || !key) return;
  try {
    const current = readReviewFilters(key) ?? {};
    store.setItem(key, JSON.stringify({ ...current, ...value }));
  } catch {
    // A full or blocked store only means the list won't be remembered.
  }
}

/**
 * Update a list that is still remembered, and only then: the scroll place saved on the way out
 * must not bring back filters that sign-out (here or in another tab) has already cleared.
 */
export function updateStoredReviewFilters(key: string | null, value: Partial<SavedReviewFilters>): void {
  if (!key || !storage()?.getItem(key)) return;
  writeReviewFilters(key, value);
}

function addDays(date: string, days: number): string {
  const value = new Date(`${date}T00:00:00Z`);
  value.setUTCDate(value.getUTCDate() + days);
  return value.toISOString().slice(0, 10);
}

/** The company's current workweek up to today (Guam dates), from the weekday it starts on (0 = Sunday). */
export function thisWorkweek(today: string, startsOnWeekday: number): { from: string; to: string } {
  const weekday = new Date(`${today}T00:00:00Z`).getUTCDay();
  const start = ((weekday - (Number.isInteger(startsOnWeekday) ? startsOnWeekday : 0)) % 7 + 7) % 7;
  return { from: addDays(today, -start), to: today };
}
