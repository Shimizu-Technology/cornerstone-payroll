import { ApiError } from '@/services/api';
import { formatDateRange } from '@/lib/display-date';

/** Shared helpers for the hours exports and activity history pages (#883). */

export function apiErrorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

export function apiErrorMessage(error: unknown, fallback: string): string {
  if (error instanceof ApiError && error.data && typeof error.data === 'object') {
    const raw = (error.data as { error?: unknown }).error;
    if (typeof raw === 'string' && raw) return raw;
  }
  return fallback;
}

/** Codes that mean "you can't see this", not "try again". */
export const ACCESS_ERROR_CODES = new Set(['review_unauthorized', 'reviewer_scope_required', 'review_group_unauthorized', 'time_supervisor_required']);

function shift(date: string, days: number): string {
  const value = new Date(`${date}T00:00:00Z`);
  value.setUTCDate(value.getUTCDate() + days);
  return value.toISOString().slice(0, 10);
}

function weekday(date: string): number {
  return new Date(`${date}T00:00:00Z`).getUTCDay();
}

export interface DateRange {
  from: string;
  to: string;
}

export interface QuickRange {
  key: string;
  label: string;
  /** The dates, shown under the label when the name alone doesn't say them (pay periods). */
  dates?: string;
  range: DateRange;
}

/**
 * Quick ranges from Guam today: this and last pay period first when the company has them, then
 * weeks (Sunday to Saturday here; overtime still follows the company workweek) and 14 days.
 */
export function quickRanges(
  today: string,
  payPeriods?: { current?: { start_date: string; end_date: string }; last?: { start_date: string; end_date: string } },
): QuickRange[] {
  const sunday = shift(today, -weekday(today));
  const periods: QuickRange[] = [];
  if (payPeriods?.current) {
    periods.push({
      key: 'this_pay_period', label: 'This pay period', dates: formatDateRange(payPeriods.current.start_date, payPeriods.current.end_date),
      // Hours exist only up to today; the rest of the period is still ahead.
      range: { from: payPeriods.current.start_date, to: payPeriods.current.end_date < today ? payPeriods.current.end_date : today },
    });
  }
  if (payPeriods?.last) {
    periods.push({
      key: 'last_pay_period', label: 'Last pay period', dates: formatDateRange(payPeriods.last.start_date, payPeriods.last.end_date),
      range: { from: payPeriods.last.start_date, to: payPeriods.last.end_date },
    });
  }
  return [
    ...periods,
    { key: 'this_week', label: 'This week', range: { from: sunday, to: today } },
    { key: 'last_week', label: 'Last week', range: { from: shift(sunday, -7), to: shift(sunday, -1) } },
    { key: 'last_14', label: 'Last 14 days', range: { from: shift(today, -13), to: today } },
  ];
}

export function daysBetween(range: DateRange): number {
  return Math.round((Date.parse(`${range.to}T00:00:00Z`) - Date.parse(`${range.from}T00:00:00Z`)) / 86_400_000) + 1;
}

export function rangeError(range: DateRange, maxDays: number): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(range.from) || !/^\d{4}-\d{2}-\d{2}$/.test(range.to)) return 'Choose a start and end date.';
  if (range.to < range.from) return 'The end date must be on or after the start date.';
  if (daysBetween(range) > maxDays) return `Choose ${maxDays} days or fewer.`;
  return null;
}

export function shiftDate(date: string, days: number): string {
  return shift(date, days);
}
